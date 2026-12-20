import Foundation

// 【A2 负责】人声通道：单声道输入 → 立体声输出（干声按 pan 摆位 + 近场房间 + 主混响 + 延迟）。
// 顺序见 VocalChainSettings 的注释。活动度（activity，0...1）由 inputTrim 之后的信号计算，
// 给混响/延迟避让和伴奏让位用，process 后可通过 activity 指针读取本块每个样本的值。
//
// 具体流程：
//   inputTrim（平滑）→ 活动度检测（用 trim 后的信号）
//   → 低切（24 dB/oct = 两级巴特沃斯 BiquadFilter，频率在 32 样本网格上平滑变化；开/关时 20 ms 交叉淡化）
//   → 底噪压低（向下扩展器，P1；关闭时完全旁路）→ 轻声提升 → 压缩 → 齿音 → 刺耳 → EQ → 颗粒 → 干声 dry（频谱抽头在这里取）
//   → 近场房间 / 主混响 / 延迟 都从 dry 取：湿声 × dbToGain(levelDb) × 0.7071 × (1 − 活动度·(1 − dbToGain(−duckingDb)))，
//     （0.7071 与干声居中时的 −3 dB 对应，levelDb = 输出里湿声比干声低多少 dB）
//     增益逐样本平滑；关闭的效果先淡出，淡出完成后不再处理（省 CPU），重新打开时从干净状态淡入。
//   → 输出 L/R = dry × volume × 等功率声像（中间 = −3 dB） + 湿声 × volume
// 所有平滑都是逐样本或在全局固定网格上进行，结果与调用块大小无关。

public final class VocalChainProcessor {
    public let sampleRate: Double
    public let maxBlockSize: Int

    public init(sampleRate: Double, maxBlockSize: Int) {
        let fs = (sampleRate.isFinite && sampleRate > 1000) ? sampleRate : 44100
        self.sampleRate = fs
        self.maxBlockSize = max(1, maxBlockSize)
        let mb = self.maxBlockSize
        activityBuffer = UnsafeMutablePointer<Float>.allocate(capacity: mb)
        activityBuffer.initialize(repeating: 0, count: mb)
        func buffer() -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: mb)
            p.initialize(repeating: 0, count: mb)
            return p
        }
        dry = buffer(); hpTmp = buffer(); wetL = buffer(); wetR = buffer(); tmpL = buffer(); tmpR = buffer()

        activityDetector = ActivityDetector(sampleRate: fs)
        noiseGate = NoiseGate(sampleRate: fs)
        leveler = Leveler(sampleRate: fs)
        compressor = Compressor(sampleRate: fs)
        deEsser = DeEsser(sampleRate: fs)
        harshness = HarshnessControl(sampleRate: fs)
        eq = ParametricEQ(sampleRate: fs)
        saturator = Saturator(sampleRate: fs, maxBlockSize: mb)
        room = Reverb(sampleRate: fs, maxBlockSize: mb)
        reverb = Reverb(sampleRate: fs, maxBlockSize: mb)
        delay = StereoDelay(sampleRate: fs, maxBlockSize: mb)

        let k20 = A2Smooth.coefficient(seconds: 0.02, sampleRate: fs)
        trim = A2Smooth(1, coeff: k20)
        hpMix = A2Smooth(1, coeff: A2Smooth.coefficient(seconds: 0.01, sampleRate: fs))
        dryL = A2Smooth(0.70710678, coeff: k20)
        dryR = A2Smooth(0.70710678, coeff: k20)
        wetVol = A2Smooth(1, coeff: k20)
        let kSend = A2Smooth.coefficient(seconds: 0.025, sampleRate: fs)
        roomSend = Send(kSend); reverbSend = Send(kSend); delaySend = Send(kSend)
        kHpFreq = A2Smooth.coefficient(seconds: 0.03, sampleRate: fs, step: VocalChainProcessor.tick)
        peakFall = Float(20.0 / fs)   // 峰值表每秒回落 20 dB

        update(VocalChainSettings())
    }

    deinit {
        activityBuffer.deallocate()
        dry.deallocate(); hpTmp.deallocate(); wetL.deallocate(); wetR.deallocate(); tmpL.deallocate(); tmpR.deallocate()
    }

    private let activityBuffer: UnsafeMutablePointer<Float>
    /// 最近一次 process 的每样本活动度（长度 = 上次 frameCount）
    public var activity: UnsafePointer<Float> { UnsafePointer(activityBuffer) }

    // MARK: 内部组件

    private static let tick = 32

    private let activityDetector: ActivityDetector
    private let hp1 = BiquadFilter()
    private let hp2 = BiquadFilter()
    private let noiseGate: NoiseGate
    private let leveler: Leveler
    private let compressor: Compressor
    private let deEsser: DeEsser
    private let harshness: HarshnessControl
    private let eq: ParametricEQ
    private let saturator: Saturator
    private let room: Reverb
    private let reverb: Reverb
    private let delay: StereoDelay

    private let dry: UnsafeMutablePointer<Float>
    private let hpTmp: UnsafeMutablePointer<Float>
    private let wetL: UnsafeMutablePointer<Float>
    private let wetR: UnsafeMutablePointer<Float>
    private let tmpL: UnsafeMutablePointer<Float>
    private let tmpR: UnsafeMutablePointer<Float>

    /// 一路空间效果的发送状态
    private struct Send {
        var enabled = false
        var level = 0.0          // dbToGain(levelDb) × 0.7071（见 set 的说明）
        var duckDepth = 0.0      // 1 − dbToGain(−duckingDb)
        var gain: A2Smooth
        var running = false      // 是否正在处理（关闭后淡出完成才停）
        init(_ k: Double) { gain = A2Smooth(0, coeff: k) }

        mutating func set(enabled e: Bool, levelDb: Double, duckingDb: Double) {
            enabled = e
            // 混响/延迟输出每个声道的能量 ≈ 输入能量；干声在中间时每个声道是 −3 dB（等功率声像），
            // 所以湿声也乘 0.7071，这样 levelDb 就正好是输出里“湿声比干声低多少 dB”。
            level = dbToGain(a2Clamp(levelDb, -80, 12, -20)) * 0.7071067811865476
            duckDepth = 1 - dbToGain(-a2Clamp(duckingDb, 0, 40, 0))
        }
    }
    private var roomSend: Send
    private var reverbSend: Send
    private var delaySend: Send

    private var trim: A2Smooth
    private var hpMix: A2Smooth
    private var dryL: A2Smooth
    private var dryR: A2Smooth
    private var wetVol: A2Smooth

    private var hpEnabled = true
    private var hpRunning = false
    private var hpLogTarget = log(80.0)
    private var hpLogCur = log(80.0)
    private var hpLogApplied = -1.0
    private let kHpFreq: Double
    private var gridPos = 0
    private var needsSnap = true

    private var spectrumTap: SpectrumAnalyzer?

    // 表头
    private var peakDb: Float = -120
    private let peakFall: Float
    private var lastActivity: Float = 0

    /// 设置干声频谱抽头（由 MixEngine 在音频线程块开始时调用；nil = 不取）
    public func setSpectrumTap(_ analyzer: SpectrumAnalyzer?) {
        spectrumTap = analyzer
    }

    /// 实时安全：只更新目标值和各处理器的系数
    public func update(_ s: VocalChainSettings) {
        trim.target = dbToGain(a2Clamp(s.inputTrimDb, -60, 40, 0))
        hpEnabled = s.highPassEnabled
        hpMix.target = s.highPassEnabled ? 1 : 0
        hpLogTarget = log(a2Clamp(s.highPassHz, 20, 300, 80))
        if needsSnap {
            // 还没开始处理：让 A1 的处理器把这次设置当作“第一次 update”直接到位（它们在 reset 之后的第一次 update 不平滑）
            noiseGate.reset(); leveler.reset(); compressor.reset(); deEsser.reset(); harshness.reset(); eq.reset(); saturator.reset()
        }
        noiseGate.update(s.noiseGate)
        leveler.update(s.leveler)
        compressor.update(s.compressor)
        deEsser.update(s.deEsser)
        harshness.update(s.harshness)
        eq.update(s.eq)
        saturator.update(s.saturation)
        room.update(s.room)
        reverb.update(s.reverb)
        delay.update(s.delay)
        roomSend.set(enabled: s.room.enabled, levelDb: s.room.levelDb, duckingDb: s.room.duckingDb)
        reverbSend.set(enabled: s.reverb.enabled, levelDb: s.reverb.levelDb, duckingDb: s.reverb.duckingDb)
        delaySend.set(enabled: s.delay.enabled, levelDb: s.delay.levelDb, duckingDb: s.delay.duckingDb)
        let vol = dbToGain(a2Clamp(s.volumeDb, -120, 24, 0))
        let theta = (a2Clamp(s.pan, -1, 1, 0) + 1) * Double.pi / 4
        dryL.target = vol * cos(theta)
        dryR.target = vol * sin(theta)
        wetVol.target = vol
        if needsSnap { snapAll() }
    }

    /// 清空声音状态（参数保留，平滑值直接到位）
    public func reset() {
        activityDetector.reset()
        hp1.reset(); hp2.reset()
        noiseGate.reset(); leveler.reset(); compressor.reset(); deEsser.reset(); harshness.reset(); eq.reset(); saturator.reset()
        room.reset(); reverb.reset(); delay.reset()
        roomSend.running = false; reverbSend.running = false; delaySend.running = false
        activityBuffer.update(repeating: 0, count: maxBlockSize)
        gridPos = 0
        peakDb = -120
        lastActivity = 0
        snapAll()
        needsSnap = true
    }

    private func snapAll() {
        trim.snap(); hpMix.snap(); dryL.snap(); dryR.snap(); wetVol.snap()
        hpLogCur = hpLogTarget
        for i in 0..<3 {
            withSend(i) { s in
                s.gain.target = s.enabled ? s.level : 0
                s.gain.snap()
            }
        }
        hpRunning = hpEnabled
    }

    @inline(__always) private func withSend(_ i: Int, _ body: (inout Send) -> Void) {
        switch i {
        case 0: body(&roomSend)
        case 1: body(&reverbSend)
        default: body(&delaySend)
        }
    }

    /// frameCount ≤ maxBlockSize（超出部分会被分段处理）
    public func process(input: UnsafePointer<Float>, outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>, frameCount: Int) {
        var done = 0
        while done < frameCount {
            let n = min(maxBlockSize, frameCount - done)
            processBlock(input + done, outL + done, outR + done, n)
            done += n
        }
    }

    private func processBlock(_ input: UnsafePointer<Float>, _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>, _ n: Int) {
        guard n > 0 else { return }
        needsSnap = false
        let dry = self.dry

        // 1. inputTrim
        var t = trim
        for i in 0..<n { dry[i] = input[i] * Float(t.next()) }
        trim = t

        // 2. 活动度（trim 之后、低切之前）
        activityDetector.process(input: dry, output: activityBuffer, frameCount: n)
        lastActivity = activityBuffer[n - 1]

        // 3. 低切（按 32 样本网格平滑频率）
        processHighPass(n)

        // 4. 底噪压低 → 动态 → EQ → 颗粒
        noiseGate.process(dry, frameCount: n)
        leveler.process(dry, frameCount: n)
        compressor.process(dry, frameCount: n)
        deEsser.process(dry, frameCount: n)
        harshness.process(dry, frameCount: n)
        eq.process(dry, frameCount: n)
        saturator.process(dry, frameCount: n)

        // 安全：非有限值清零（避免一处异常拖垮整条链）
        for i in 0..<n where !dry[i].isFinite { dry[i] = 0 }

        if let tap = spectrumTap { tap.push(UnsafePointer(dry), count: n) }

        // 5. 空间效果（湿声）
        wetL.update(repeating: 0, count: n)
        wetR.update(repeating: 0, count: n)
        runSend(&roomSend, room: room, n)
        runSend(&reverbSend, room: reverb, n)
        runDelaySend(n)

        // 6. 音量 / 声像
        var gl = dryL, gr = dryR, wv = wetVol
        let wl = wetL, wr = wetR
        var pk: Float = 0
        for i in 0..<n {
            let d = dry[i]
            let v = Float(wv.next())
            let l = d * Float(gl.next()) + wl[i] * v
            let r = d * Float(gr.next()) + wr[i] * v
            outL[i] = l
            outR[i] = r
            pk = max(pk, max(abs(l), abs(r)))
        }
        dryL = gl; dryR = gr; wetVol = wv

        let blockDb = pk > 1e-6 ? 20 * log10f(pk) : -120
        peakDb = max(blockDb, max(-120, peakDb - peakFall * Float(n)))
    }

    private func processHighPass(_ n: Int) {
        // 完全关闭且淡出完成：直通
        if !hpEnabled && hpMix.value == 0 && hpMix.target == 0 {
            if hpRunning {
                hpRunning = false
                hp1.reset(); hp2.reset()
            }
            // 网格仍然前进，保证与块大小无关
            gridPos = (gridPos + n) & (VocalChainProcessor.tick - 1)
            hpLogCur = hpLogTarget
            return
        }
        hpRunning = true
        let tick = VocalChainProcessor.tick
        var off = 0
        while off < n {
            if gridPos == 0 { hpControlTick() }
            let m = min(n - off, tick - gridPos)
            let seg = dry + off
            if hpMix.value == 1 && hpMix.target == 1 {
                hp1.process(seg, frameCount: m)
                hp2.process(seg, frameCount: m)
            } else {
                let tmp = hpTmp
                hp1.process(input: UnsafePointer(seg), output: tmp, frameCount: m)
                hp2.process(tmp, frameCount: m)
                var mix = hpMix
                for i in 0..<m {
                    let g = Float(mix.next())
                    seg[i] += (tmp[i] - seg[i]) * g
                }
                hpMix = mix
            }
            gridPos = (gridPos + m) & (tick - 1)
            off += m
        }
    }

    private func hpControlTick() {
        let d = hpLogTarget - hpLogCur
        hpLogCur = abs(d) < 1e-4 ? hpLogTarget : hpLogCur + d * kHpFreq
        if hpLogCur != hpLogApplied {
            let f = exp(hpLogCur)
            // 24 dB/oct 巴特沃斯：两级 Q = 0.5412、1.3066
            hp1.setCoefficients(.highPass(frequency: f, q: 0.541196100146197, sampleRate: sampleRate))
            hp2.setCoefficients(.highPass(frequency: f, q: 1.3065629648763766, sampleRate: sampleRate))
            hpLogApplied = hpLogCur
        }
    }

    /// 混响类发送：从 dry 取，湿声 × 平滑增益 累加到 wetL/wetR
    private func runSend(_ s: inout Send, room fx: Reverb, _ n: Int) {
        if !s.enabled && s.gain.value == 0 {
            if s.running {
                s.running = false
                fx.reset()
            }
            return
        }
        s.running = true
        fx.process(input: dry, outL: tmpL, outR: tmpR, frameCount: n)
        accumulate(&s, n)
    }

    private func runDelaySend(_ n: Int) {
        if !delaySend.enabled && delaySend.gain.value == 0 {
            if delaySend.running {
                delaySend.running = false
                delay.reset()
            }
            return
        }
        delaySend.running = true
        delay.process(input: dry, outL: tmpL, outR: tmpR, frameCount: n)
        accumulate(&delaySend, n)
    }

    @inline(__always) private func accumulate(_ s: inout Send, _ n: Int) {
        var g = s.gain
        let act = activityBuffer
        let level = s.enabled ? s.level : 0
        let depth = s.duckDepth
        let tl = tmpL, tr = tmpR, wl = wetL, wr = wetR
        for i in 0..<n {
            g.target = level * (1 - Double(act[i]) * depth)
            let k = Float(g.next())
            wl[i] += tl[i] * k
            wr[i] += tr[i] * k
        }
        s.gain = g
    }

    /// 表头（只填 vocalPeakDb、noiseGateGRDb、levelerBoostDb、compressorGRDb、deEsserGRDb、harshnessGRDb、vocalActivity）
    public func readMeters(into m: inout MixMeters) {
        m.vocalPeakDb = peakDb
        m.noiseGateGRDb = noiseGate.gainReductionDb
        m.levelerBoostDb = leveler.currentBoostDb
        m.compressorGRDb = compressor.gainReductionDb
        m.deEsserGRDb = deEsser.gainReductionDb
        m.harshnessGRDb = harshness.gainReductionDb
        m.vocalActivity = lastActivity
    }
}
