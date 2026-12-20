import Foundation
import Accelerate

// 【A1 负责】动态处理器。全部单声道、原地处理、实时安全（process 内不分配内存、不加锁）。
// 每个处理器在 update() 里只算系数，状态（包络）跨 update 保留，避免参数变化时爆音。
// 第一次 update（或 reset 之后）参数直接到位；之后的参数变化都平滑过渡。
// 关闭（enabled = false）时先平滑回到 0 dB，再完全旁路（输出与输入逐样本相同）。

private let kDbPerLog2: Float = 6.020599913279624     // 20·log10(2)
private let kLog2PerDb: Float = 0.16609640474436813   // log2(10)/20

@inline(__always) private func a1Clamp(_ v: Double, _ lo: Double, _ hi: Double, _ fallback: Double) -> Double {
    guard v.isFinite else { return fallback }
    return min(max(v, lo), hi)
}

/// 一阶平滑的“保留比例” α = exp(−1/(τ·fs))
@inline(__always) private func a1Retain(ms: Double, sampleRate: Double, steps: Double = 1) -> Float {
    Float(1 - a1SmoothCoef(ms: ms, sampleRate: sampleRate, steps: steps))
}

// MARK: - 底噪压低

/// 底噪压低（温和的向下扩展器，P1）：人声停顿处的分离残留、底噪、口水声低于阈值时往下压，唱的地方一点不动。
///
/// - 检测：低切之后信号的 5 ms RMS 包络（逐样本）。
/// - 静态曲线：电平低于阈值 x dB 时衰减 min((ratio − 1)·x, rangeDb)，高于阈值不衰减。
/// - 回差 3 dB + 保持：电平升到阈值以上就“打开”（不衰减）；之后要掉到阈值以下 3 dB、并且持续 holdMs，
///   才重新开始往下压（衰减从阈值算起）。电平在阈值附近来回时增益不会一开一关，字尾、颤音尾巴也有时间自然收掉。
/// - 衰减量在 dB 域逐样本一阶平滑：变小（打开）按 attackMs，变大（压下去）按 releaseMs，没有拉链声。
/// - 全部逐样本计算，结果与调用的块大小无关；process 里不分配内存。
/// - 关闭（enabled = false）时按 attack 速度回到 0 dB，然后完全旁路（输出与输入逐样本相同）；从来没开过时一个样本都不碰。
public final class NoiseGate {
    /// 回差（dB）：打开之后，电平要比阈值低这么多才开始倒计时保持时间
    public static let hysteresisDb: Double = 3
    /// 检测包络的 RMS 时间常数（ms）
    public static let detectorMs: Double = 5

    private let fs: Double
    private let detK: Float
    private var enabled = false
    private var active = false
    private var thresholdDb: Float = -50
    private var openPow: Float = 1e-5        // 阈值（均方）
    private var closePow: Float = 5e-6       // 阈值 − 回差（均方）
    private var slope: Float = 1             // ratio − 1
    private var range: Float = 10
    private var attackK: Float = 0.01
    private var releaseK: Float = 0.0001
    private var holdSamples = 0

    private var env: Float = 0               // 均方包络
    private var gr: Float = 0                // 当前衰减（dB，≥ 0）
    private var isOpen = false
    private var holdLeft = 0

    /// 本块最大衰减（dB，≥ 0），表头用
    public private(set) var gainReductionDb: Float = 0

    public init(sampleRate: Double) {
        fs = BiquadCoefficients.safeRate(sampleRate)
        detK = Float(a1SmoothCoef(ms: NoiseGate.detectorMs, sampleRate: fs))
        update(NoiseGateSettings())
    }

    /// 实时安全：只换算参数（状态保留，参数变化经衰减量的平滑过渡）
    public func update(_ s: NoiseGateSettings) {
        enabled = s.enabled
        let thr = a1Clamp(s.thresholdDb, -120, 0, -50)
        thresholdDb = Float(thr)
        openPow = Float(dbToGain(2 * thr))
        closePow = Float(dbToGain(2 * (thr - NoiseGate.hysteresisDb)))
        slope = Float(a1Clamp(s.ratio, 1, 100, 2) - 1)
        range = Float(a1Clamp(s.rangeDb, 0, 60, 10))
        attackK = Float(a1SmoothCoef(ms: a1Clamp(s.attackMs, 0.05, 1000, 2), sampleRate: fs))
        releaseK = Float(a1SmoothCoef(ms: a1Clamp(s.releaseMs, 1, 10000, 200), sampleRate: fs))
        holdSamples = Int((a1Clamp(s.holdMs, 0, 5000, 80) * 0.001 * fs).rounded())
        if enabled && !active {
            // 从完全旁路恢复：检测从头开始，衰减从 0 开始（不会一打开就把声音压掉）
            active = true
            env = 0; gr = 0; isOpen = false; holdLeft = 0
        }
    }

    /// 清空状态（参数保留）。衰减从 0 dB 开始。
    public func reset() {
        env = 0; gr = 0; isOpen = false; holdLeft = 0
        gainReductionDb = 0
        active = enabled
    }

    public func process(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        guard active else { gainReductionDb = 0; return }
        let en = enabled
        let dk = detK, atk = attackK, rel = releaseK
        let oP = openPow, cP = closePow
        let thr = thresholdDb, sl = slope, rg = range
        let hold = holdSamples
        var e = env, g = gr, open = isOpen, hl = holdLeft
        var maxGR: Float = 0
        for i in 0..<frameCount {
            let x = buffer[i]
            let x2 = x * x
            e += ((x2 < Float.greatestFiniteMagnitude ? x2 : 0) - e) * dk   // NaN/Inf 不进包络
            var target: Float = 0
            if en {
                if e >= (open ? cP : oP) {
                    open = true
                    hl = hold
                } else if open && hl > 0 {
                    hl -= 1
                } else {
                    open = false
                    // 电平（dB）= 10·log10(均方) = 3.0103·log2(均方)
                    let level = 3.010299956639812 * log2f(max(e, 1e-30))
                    target = min(sl * (thr - level), rg)
                    if !(target > 0) { target = 0 }
                }
            }
            if target < g {
                g += (target - g) * atk
                if g < 1e-5 { g = 0 }
            } else if target > g {
                g += (target - g) * rel
            }
            if g > 0 {
                buffer[i] = x * exp2f(-g * kLog2PerDb)
                if g > maxGR { maxGR = g }
            }
        }
        if !(e < 1e30) || e < 1e-30 { e = 0 }
        if !g.isFinite { g = 0 }
        env = e; gr = g; isOpen = open; holdLeft = hl
        gainReductionDb = maxGR
        if !en && g == 0 {
            // 已经回到 0 dB：完全旁路
            env = 0; isOpen = false; holdLeft = 0
            active = false
        }
    }
}

// MARK: - 轻声提升

/// 轻声提升（慢速向上压缩）
/// 约 40 ms 的 RMS 包络（并用 5 ms RMS 和瞬时峰值包络兜住突然变响的字头）；包络在 gateDb 与 thresholdDb 之间时
/// 抬升 min(maxBoost, (threshold − 包络)×0.5) dB（门限以上 4 dB 内渐入），抬升增大慢（~150 ms）、减小快（~30 ms；
/// 电平超过阈值 3 dB 以上时 ~3 ms，避免把响的字头抬爆）。
public final class Leveler {
    private let fs: Double
    private let sub = 16
    private var enabled = false
    private var threshold: Float = -26
    private var maxBoost: Float = 2
    private var gate: Float = -50
    private let c40: Double
    private let c5: Double
    private let riseK: Float
    private let fallK: Float
    private let peakRelease: Float
    private let fastFallK: Float
    private var ms40 = 0.0
    private var ms5 = 0.0
    private var peakEnv: Float = 0
    private var boost: Float = 0
    private var gain: Float = 1
    private var active = false

    /// 当前抬升量（dB，≥0），表头用
    public private(set) var currentBoostDb: Float = 0

    public init(sampleRate: Double) {
        fs = BiquadCoefficients.safeRate(sampleRate)
        c40 = a1SmoothCoef(ms: 40, sampleRate: fs)
        c5 = a1SmoothCoef(ms: 5, sampleRate: fs)
        riseK = Float(a1SmoothCoef(ms: 150, sampleRate: fs, steps: 16))
        fallK = Float(a1SmoothCoef(ms: 30, sampleRate: fs, steps: 16))
        fastFallK = Float(a1SmoothCoef(ms: 3, sampleRate: fs, steps: 16))
        peakRelease = Float(1 - a1SmoothCoef(ms: 40, sampleRate: fs))
    }

    public func update(_ s: LevelerSettings) {
        enabled = s.enabled
        threshold = Float(a1Clamp(s.thresholdDb, -80, 0, -26))
        maxBoost = Float(a1Clamp(s.maxBoostDb, 0, 24, 2))
        gate = Float(a1Clamp(s.gateDb, -120, 0, -50))
        if enabled && !active {
            active = true
            ms40 = 0; ms5 = 0; peakEnv = 0
        }
    }

    public func reset() {
        ms40 = 0; ms5 = 0; peakEnv = 0
        boost = 0; gain = 1
        currentBoostDb = 0
        active = enabled
    }

    public func process(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        guard active else { currentBoostDb = 0; return }
        let thr = threshold, mb = maxBoost, gt = gate, en = enabled
        var e40 = ms40, e5 = ms5
        var pe = peakEnv
        let pr = peakRelease
        var b = boost, g = gain
        var offset = 0
        while offset < frameCount {
            let n = min(sub, frameCount - offset)
            let p = buffer + offset
            for i in 0..<n {
                let xf = p[i]
                let x = Double(xf)
                let x2 = x * x
                e40 += (x2 - e40) * c40
                e5 += (x2 - e5) * c5
                let a = abs(xf)
                pe = a > pe ? a : pe * pr
            }
            var target: Float = 0
            var level: Float = -200
            if en {
                // 40 ms RMS 为主；5 ms RMS（−1.5 dB）和瞬时峰值包络（−12 dB）兜住突然变响的字头
                let ms = max(e40, e5 * 0.7079457843841379, Double(pe) * Double(pe) * 0.0630957344480193, 1e-20)
                level = Float(10 * log10(ms))
                if level > gt && level < thr {
                    let fade = min(1, (level - gt) / 4)
                    target = min(mb, (thr - level) * 0.5) * fade
                }
            }
            if target > b {
                b += (target - b) * riseK
            } else {
                b += (target - b) * (level > thr + 3 ? fastFallK : fallK)
            }
            let g1 = exp2f(b * kLog2PerDb)
            let step = (g1 - g) / Float(n)
            for i in 0..<n {
                p[i] *= g + step * Float(i + 1)
            }
            g = g1
            offset += n
        }
        if e40 < 1e-30 || !e40.isFinite { e40 = 0 }
        if e5 < 1e-30 || !e5.isFinite { e5 = 0 }
        if pe < 1e-20 || !pe.isFinite { pe = 0 }
        if !b.isFinite { b = 0; g = 1 }
        ms40 = e40; ms5 = e5; peakEnv = pe
        boost = b; gain = g
        currentBoostDb = b
        if !en && b < 1e-4 {
            boost = 0; gain = 1; currentBoostDb = 0
            active = false
        }
    }
}

// MARK: - 压缩器

/// 压缩器：前馈，dB 域软拐点增益计算，峰值检波（瞬时 |x|），增益衰减先做“峰值保持 + 释放”，再做攻击平滑（对数域），最后 makeup。
public final class Compressor {
    private let fs: Double
    private let chunk = 256
    private let levelBuf: UnsafeMutablePointer<Float>
    private let gainBuf: UnsafeMutablePointer<Float>

    private var enabled = false
    private var threshold: Float = -20
    private var slope: Float = 0.6          // 1 − 1/ratio
    private var knee: Float = 6
    private var attackCoef: Float = 0.99
    private var releaseCoef: Float = 0.999
    private let bypassCoef: Float
    private let makeupK: Float
    private var makeupTarget: Float = 0
    private var needsSnap = true

    private var peakGR: Float = 0
    private var smoothGR: Float = 0
    private var makeup: Float = 0
    private var active = false

    /// 当前增益衰减（dB，≥0）
    public private(set) var gainReductionDb: Float = 0

    public init(sampleRate: Double) {
        fs = BiquadCoefficients.safeRate(sampleRate)
        levelBuf = .allocate(capacity: chunk)
        levelBuf.initialize(repeating: 0, count: chunk)
        gainBuf = .allocate(capacity: chunk)
        gainBuf.initialize(repeating: 0, count: chunk)
        bypassCoef = a1Retain(ms: 20, sampleRate: fs)
        makeupK = Float(a1SmoothCoef(ms: 15, sampleRate: fs))
    }

    deinit {
        levelBuf.deallocate()
        gainBuf.deallocate()
    }

    public func update(_ s: CompressorSettings) {
        enabled = s.enabled
        threshold = Float(a1Clamp(s.thresholdDb, -80, 6, -20))
        let ratio = a1Clamp(s.ratio, 1, 1000, 2.5)
        slope = Float(1 - 1 / ratio)
        knee = Float(a1Clamp(s.kneeDb, 0, 24, 6))
        attackCoef = a1Retain(ms: a1Clamp(s.attackMs, 0.01, 2000, 8), sampleRate: fs)
        releaseCoef = a1Retain(ms: a1Clamp(s.releaseMs, 1, 10000, 120), sampleRate: fs)
        makeupTarget = enabled ? Float(a1Clamp(s.makeupDb, -24, 36, 0)) : 0
        if needsSnap {
            makeup = makeupTarget
            needsSnap = false
        }
        if enabled { active = true }
    }

    public func reset() {
        peakGR = 0; smoothGR = 0
        makeup = makeupTarget
        gainReductionDb = 0
        active = enabled
        needsSnap = true
    }

    public func process(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        guard active else { gainReductionDb = 0; return }
        let en = enabled
        let thr = threshold, sl = slope, kn = knee
        let half = kn * 0.5
        let invTwoKnee: Float = kn > 0 ? 1 / (2 * kn) : 0
        let aC = en ? attackCoef : bypassCoef
        let rC = en ? releaseCoef : bypassCoef
        let mkT = makeupTarget, mkK = makeupK
        var pk = peakGR, sm = smoothGR, mk = makeup
        var maxGR: Float = 0
        var tiny: Float = 1e-20
        var offset = 0
        while offset < frameCount {
            let n = min(chunk, frameCount - offset)
            let x = buffer + offset
            var cnt = Int32(n)
            // 电平（log2|x|）
            vDSP_vabs(x, 1, levelBuf, 1, vDSP_Length(n))
            vDSP_vsadd(levelBuf, 1, &tiny, levelBuf, 1, vDSP_Length(n))
            vvlog2f(levelBuf, levelBuf, &cnt)
            for i in 0..<n {
                var gr: Float = 0
                if en {
                    let over = levelBuf[i] * kDbPerLog2 - thr
                    if over >= half {
                        gr = sl * over
                    } else if over > -half {
                        let t = over + half
                        gr = sl * t * t * invTwoKnee
                    }
                }
                // 峰值保持 + 释放
                let rel = rC * pk + (1 - rC) * gr
                pk = gr > rel ? gr : rel
                // 攻击平滑
                sm = aC * sm + (1 - aC) * pk
                mk += (mkT - mk) * mkK
                if sm > maxGR { maxGR = sm }
                gainBuf[i] = (mk - sm) * kLog2PerDb
            }
            vvexp2f(gainBuf, gainBuf, &cnt)
            vDSP_vmul(x, 1, gainBuf, 1, x, 1, vDSP_Length(n))
            offset += n
        }
        if !pk.isFinite || !sm.isFinite || !mk.isFinite { pk = 0; sm = 0; mk = mkT }
        if pk < 1e-9 { pk = 0 }
        if sm < 1e-9 { sm = 0 }
        peakGR = pk; smoothGR = sm; makeup = mk
        gainReductionDb = maxGR
        if !en && pk < 1e-4 && sm < 1e-4 && abs(mk) < 1e-4 {
            peakGR = 0; smoothGR = 0; makeup = 0
            gainReductionDb = 0
            active = false
        }
    }
}

// MARK: - 分频动态衰减（齿音 / 刺耳共用）

/// out = x − amount·(1−g)·B(x)；g 由侧链 S(x) 的包络决定：衰减 dB = clamp((包络 − 阈值)×0.75, 0, 最大衰减)。g = 1 时完全透明。
/// - 刺耳：S = B = 0 dB 带通（中心处与 x 同相，1 − (1−g)·BP 就是深度正好为 g 的钟形衰减）。
/// - 齿音：S = 二阶高通；B = x − LP(x)（与同频率低通互补的高频段）。真正的二阶高通在分频点以上一个倍频程内
///   仍有 30°~60° 的相移，直接用它做 x − (1−g)·HP(x) 只能衰减设定值的一小部分；互补高频段在高频与 x 同相，
///   out = LP(x) + g·(x − LP(x))，高频处衰减正好为 g，g = 1 时逐样本还原。
final class A1BandDucker {
    private let fs: Double
    private var filter = A1RampBiquad()          // 侧链（也是刺耳的作用频段）
    private var applyLP = A1RampBiquad()         // 齿音：互补低通
    private var complementary = false
    private let rampSteps: Int
    private var needsSnap = true
    private var enabled = false
    private let attackK: Float
    private let releaseK: Float
    private let paramK: Float
    private var env: Float = 0
    private var thrLinTarget: Float = 0.04
    private var thrLin: Float = 0.04
    private var gMinTarget: Float = 0.5
    private var gMin: Float = 0.5
    private var amountTarget: Float = 0
    private var amount: Float = 0
    private var active = false
    private(set) var gainReductionDb: Float = 0

    init(sampleRate: Double, attackMs: Double, releaseMs: Double) {
        fs = BiquadCoefficients.safeRate(sampleRate)
        rampSteps = A1Ramp.steps(sampleRate: fs)
        attackK = Float(a1SmoothCoef(ms: attackMs, sampleRate: fs))
        releaseK = Float(a1SmoothCoef(ms: releaseMs, sampleRate: fs))
        paramK = Float(a1SmoothCoef(ms: 20, sampleRate: fs))
    }

    /// complementLowPass 不为 nil 时，作用频段 = x − LP(x)；否则作用频段 = 侧链滤波器输出
    func configure(filter c: BiquadCoefficients, complementLowPass lpc: BiquadCoefficients? = nil,
                   enabled en: Bool, thresholdDb: Double, maxReductionDb: Double) {
        complementary = lpc != nil
        enabled = en
        thrLinTarget = Float(dbToGain(a1Clamp(thresholdDb, -90, 12, -28)))
        gMinTarget = Float(dbToGain(-a1Clamp(maxReductionDb, 0, 60, 6)))
        amountTarget = en ? 1 : 0
        let wasActive = active
        if en && !active {
            // 从完全旁路恢复：状态清零，amount 从 0 渐入
            active = true
            env = 0
            filter.clearState()
            applyLP.clearState()
        }
        let lpTarget = lpc ?? .identity
        if needsSnap {
            needsSnap = false
            filter.setTarget(c, rampSteps: rampSteps, snap: true)
            filter.clearState()
            applyLP.setTarget(lpTarget, rampSteps: rampSteps, snap: true)
            applyLP.clearState()
            thrLin = thrLinTarget
            gMin = gMinTarget
            amount = amountTarget
        } else {
            filter.setTarget(c, rampSteps: rampSteps, snap: !wasActive)
            applyLP.setTarget(lpTarget, rampSteps: rampSteps, snap: !wasActive)
            if !wasActive {
                thrLin = thrLinTarget
                gMin = gMinTarget
            }
        }
    }

    func reset() {
        filter.snapToTarget()
        filter.clearState()
        applyLP.snapToTarget()
        applyLP.clearState()
        env = 0
        thrLin = thrLinTarget
        gMin = gMinTarget
        amount = amountTarget
        gainReductionDb = 0
        active = enabled
        needsSnap = true
    }

    func process(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        guard active else { gainReductionDb = 0; return }
        let atk = attackK, rel = releaseK, pK = paramK
        let thrT = thrLinTarget, gmT = gMinTarget, amT = amountTarget
        var e = env, th = thrLin, gm = gMin, am = amount
        var minEff: Float = 1
        let comp = complementary
        let sub = A1Ramp.subBlock
        var offset = 0
        while offset < frameCount {
            let n = min(sub, frameCount - offset)
            filter.advance()
            if comp { applyLP.advance() }
            let p = buffer + offset
            for i in 0..<n {
                let x = p[i]
                let xd = Double(x)
                let sc = Float(filter.tick(xd))
                let h = comp ? Float(xd - applyLP.tick(xd)) : sc
                let a = abs(sc)
                e += (a - e) * (a > e ? atk : rel)
                th += (thrT - th) * pK
                gm += (gmT - gm) * pK
                am += (amT - am) * pK
                var g: Float = 1
                if e > th {
                    g = exp2f(-0.75 * log2f(e / th))
                    if g < gm { g = gm }
                }
                let w = am * (1 - g)
                p[i] = x - w * h
                let eff = 1 - w
                if eff < minEff { minEff = eff }
            }
            offset += n
        }
        filter.flushDenormals()
        applyLP.flushDenormals()
        if !e.isFinite || e < 1e-20 { e = 0 }
        env = e; thrLin = th; gMin = gm; amount = am
        gainReductionDb = -gainToDbF(max(minEff, 1e-6))
        if amT == 0 && am < 1e-5 {
            amount = 0
            gainReductionDb = 0
            active = false
        }
    }
}

// MARK: - 齿音控制

/// 齿音控制（分频：out = x − (1−g)·HP(x)，g=1 时完全透明）
/// 侧链 = 二阶高通（frequency）输出的包络（攻击 ~1 ms、释放 ~60 ms）；作用的高频段为 x − LP(x)（见 A1BandDucker 说明）。
public final class DeEsser {
    private let fs: Double
    private let core: A1BandDucker

    public init(sampleRate: Double) {
        fs = BiquadCoefficients.safeRate(sampleRate)
        core = A1BandDucker(sampleRate: fs, attackMs: 1, releaseMs: 60)
    }

    public func update(_ s: DeEsserSettings) {
        let f = a1Clamp(s.frequency, 500, 0.45 * fs, 5500)
        let c = BiquadCoefficients.highPass(frequency: f, q: 0.7071067811865476, sampleRate: fs)
        let lp = BiquadCoefficients.lowPass(frequency: f, q: 0.7071067811865476, sampleRate: fs)
        core.configure(filter: c, complementLowPass: lp, enabled: s.enabled,
                       thresholdDb: s.thresholdDb, maxReductionDb: s.maxReductionDb)
    }

    public func reset() { core.reset() }

    public func process(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        core.process(buffer, frameCount: frameCount)
        gainReductionDb = core.gainReductionDb
    }

    public private(set) var gainReductionDb: Float = 0
}

// MARK: - 刺耳控制

/// 刺耳控制（动态带通衰减：out = x − (1−g)·BP(x)）
/// 带通中心 sqrt(lo·hi)、Q = 中心/(hi−lo)，检测攻击 ~3 ms、释放 ~80 ms。
public final class HarshnessControl {
    private let fs: Double
    private let core: A1BandDucker

    public init(sampleRate: Double) {
        fs = BiquadCoefficients.safeRate(sampleRate)
        core = A1BandDucker(sampleRate: fs, attackMs: 3, releaseMs: 80)
    }

    public func update(_ s: HarshnessSettings) {
        let lo = a1Clamp(s.lowHz, 20, 0.4 * fs, 2000)
        var hi = a1Clamp(s.highHz, 20, 0.45 * fs, 4500)
        if hi < lo * 1.05 { hi = lo * 1.05 }
        let center = (lo * hi).squareRoot()
        let q = min(max(center / (hi - lo), 0.2), 20)
        let c = BiquadCoefficients.bandPass(frequency: center, q: q, sampleRate: fs)
        core.configure(filter: c, enabled: s.enabled, thresholdDb: s.thresholdDb, maxReductionDb: s.maxReductionDb)
    }

    public func reset() { core.reset() }

    public func process(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        core.process(buffer, frameCount: frameCount)
        gainReductionDb = core.gainReductionDb
    }

    public private(set) var gainReductionDb: Float = 0
}

// MARK: - 活动度

/// 包络跟随器：输出 0...1 的“正在唱”程度，给伴奏让位、混响/延迟避让用
public final class ActivityDetector {
    private let lowDb: Float
    private let highDb: Float
    private let attackK: Float
    private let releaseK: Float
    private var env: Float = 0

    /// lowDb 以下为 0，highDb 以上为 1；attack/release 平滑
    public init(sampleRate: Double, lowDb: Float = -42, highDb: Float = -26, attackMs: Float = 15, releaseMs: Float = 250) {
        let fs = BiquadCoefficients.safeRate(sampleRate)
        self.lowDb = lowDb.isFinite ? lowDb : -42
        self.highDb = highDb.isFinite ? highDb : -26
        attackK = Float(a1SmoothCoef(ms: Double(attackMs.isFinite ? attackMs : 15), sampleRate: fs))
        releaseK = Float(a1SmoothCoef(ms: Double(releaseMs.isFinite ? releaseMs : 250), sampleRate: fs))
    }

    public func reset() { env = 0 }

    /// input: 单声道信号；output: 每个样本的活动度 0...1（input 与 output 可以是同一块内存）
    public func process(input: UnsafePointer<Float>, output: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        let atk = attackK, rel = releaseK
        var e = env
        for i in 0..<frameCount {
            let a0 = abs(input[i])
            let a = a0 < Float.greatestFiniteMagnitude ? a0 : 0   // NaN/Inf 当作静音，活动度永远是有限值
            e += (a - e) * (a > e ? atk : rel)
            output[i] = e
        }
        if !e.isFinite || e < 1e-20 { e = 0 }
        env = e
        // 包络 dB 线性映射到 0...1
        let n = vDSP_Length(frameCount)
        var tiny: Float = 1e-12
        vDSP_vsadd(output, 1, &tiny, output, 1, n)
        var cnt = Int32(frameCount)
        vvlog2f(output, output, &cnt)
        let span = max(highDb - lowDb, 0.1)
        var scale = kDbPerLog2 / span
        var offset = -lowDb / span
        vDSP_vsmsa(output, 1, &scale, &offset, output, 1, n)
        var lo: Float = 0
        var hi: Float = 1
        vDSP_vclip(output, 1, &lo, &hi, output, 1, n)
    }
}
