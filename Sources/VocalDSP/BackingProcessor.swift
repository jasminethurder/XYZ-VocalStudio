import Foundation

// 【A2 负责】伴奏通道：inputTrim + 推子 + 高架，以及按人声活动度在 Mid 声道上做两段动态让位（155–460 Hz、1.05–4.45 kHz）
// 和整体让位。让位量 = 活动度 × 最大让位 dB，平滑过渡。原地处理立体声。
//
// 流程：L/R × (inputTrim × volume)（平滑）
//   → M/S：mid = (L+R)/2，side = (L−R)/2
//   → mid 上两段动态“挖低”：mid ← mid − (1−g)·BP(mid)（g = 1 时完全透明，侧声道不动）
//        低中频段：中心 √(155·460) ≈ 267 Hz，Q = 267/(460−155)
//        临场感段：中心 √(1050·4450) ≈ 2.16 kHz，Q = 2160/(4450−1050)
//   → L = mid + side，R = mid − side，再整体 × g_broadband
//   → 6.2 kHz 高架（highShelfDb，增益在 32 样本网格上平滑）
// 让位增益：每 32 样本按当时的活动度算目标（dbToGain(−活动度 × 最大让位 dB)），逐样本一阶平滑：
// 增益下降（让位）约 30 ms、回升约 250 ms。duckingEnabled = false 时目标恒为 1（平滑回到不让位）。

public final class BackingProcessor {
    private static let tick = 32
    private static let lowMidHz = (155.0 * 460.0).squareRoot()
    private static let lowMidQ = (155.0 * 460.0).squareRoot() / (460.0 - 155.0)
    private static let presenceHz = (1050.0 * 4450.0).squareRoot()
    private static let presenceQ = (1050.0 * 4450.0).squareRoot() / (4450.0 - 1050.0)
    private static let shelfHz = 6200.0

    private let fs: Double
    private let maxBlockSize: Int

    private let bpLow = BiquadFilter()
    private let bpPresence = BiquadFilter()
    private let shelfL = BiquadFilter()
    private let shelfR = BiquadFilter()
    private let mid: UnsafeMutablePointer<Float>
    private let band: UnsafeMutablePointer<Float>

    private var gain: A2Smooth                 // inputTrim × volume
    private var duckEnabled = true
    private var duckLowDb = 1.0, duckPresenceDb = 1.5, duckBroadDb = 0.0
    // 让位增益（逐样本平滑，目标每 32 样本更新）
    private var gLow = 1.0, gPres = 1.0, gBroad = 1.0
    private var tLow = 1.0, tPres = 1.0, tBroad = 1.0
    private let kAttack: Double
    private let kRelease: Double
    private var bandsRunning = false

    private var shelfDbTarget = 0.0
    private var shelfDbCur = 0.0
    private var shelfDbApplied = 0.0
    private var shelfRunning = false
    private let kShelf: Double

    private var gridPos = 0
    private var needsSnap = true

    private var peakDb: Float = -120
    private let peakFall: Float

    public init(sampleRate: Double, maxBlockSize: Int) {
        let fs = (sampleRate.isFinite && sampleRate > 1000) ? sampleRate : 44100
        self.fs = fs
        self.maxBlockSize = max(1, maxBlockSize)
        mid = .allocate(capacity: self.maxBlockSize)
        mid.initialize(repeating: 0, count: self.maxBlockSize)
        band = .allocate(capacity: self.maxBlockSize)
        band.initialize(repeating: 0, count: self.maxBlockSize)
        gain = A2Smooth(1, coeff: A2Smooth.coefficient(seconds: 0.02, sampleRate: fs))
        kAttack = A2Smooth.coefficient(seconds: 0.03, sampleRate: fs)
        kRelease = A2Smooth.coefficient(seconds: 0.25, sampleRate: fs)
        kShelf = A2Smooth.coefficient(seconds: 0.03, sampleRate: fs, step: BackingProcessor.tick)
        peakFall = Float(20.0 / fs)
        bpLow.setCoefficients(.bandPass(frequency: BackingProcessor.lowMidHz, q: BackingProcessor.lowMidQ, sampleRate: fs))
        bpPresence.setCoefficients(.bandPass(frequency: BackingProcessor.presenceHz, q: BackingProcessor.presenceQ, sampleRate: fs))
        update(BackingSettings())
    }

    deinit {
        mid.deallocate()
        band.deallocate()
    }

    public func update(_ s: BackingSettings) {
        let trim = a2Clamp(s.inputTrimDb, -60, 40, 0)
        let vol = a2Clamp(s.volumeDb, -120, 24, 0)
        gain.target = dbToGain(trim + vol)
        duckEnabled = s.duckingEnabled
        duckLowDb = a2Clamp(s.duckLowMidDb, 0, 24, 1)
        duckPresenceDb = a2Clamp(s.duckPresenceDb, 0, 24, 1.5)
        duckBroadDb = a2Clamp(s.duckBroadbandDb, 0, 24, 0)
        shelfDbTarget = a2Clamp(s.highShelfDb, -18, 18, 0)
        if needsSnap {
            gain.snap()
            shelfDbCur = shelfDbTarget
        }
    }

    public func reset() {
        bpLow.reset(); bpPresence.reset(); shelfL.reset(); shelfR.reset()
        gLow = 1; gPres = 1; gBroad = 1
        tLow = 1; tPres = 1; tBroad = 1
        bandsRunning = false
        gain.snap()
        shelfDbCur = shelfDbTarget
        gridPos = 0
        peakDb = -120
        needsSnap = true
    }

    /// activity: 与本块等长的人声活动度（0...1）
    public func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, activity: UnsafePointer<Float>, frameCount: Int) {
        var done = 0
        while done < frameCount {
            let n = min(maxBlockSize, frameCount - done)
            processBlock(left + done, right + done, activity + done, n)
            done += n
        }
    }

    private func processBlock(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ activity: UnsafePointer<Float>, _ n: Int) {
        guard n > 0 else { return }
        needsSnap = false
        let tick = BackingProcessor.tick

        // 1. 音量
        var g = gain
        for i in 0..<n {
            let k = Float(g.next())
            left[i] *= k
            right[i] *= k
        }
        gain = g

        // 是否需要动态让位处理：开启，或者增益还没回到 1
        let needBands = duckEnabled || gLow != 1 || gPres != 1 || gBroad != 1
        if needBands && !bandsRunning {
            bpLow.reset(); bpPresence.reset()
        }
        bandsRunning = needBands
        let needShelf = shelfDbTarget != 0 || shelfDbCur != 0
        if needShelf && !shelfRunning {
            shelfL.reset(); shelfR.reset()
        }
        shelfRunning = needShelf

        var off = 0
        while off < n {
            if gridPos == 0 { controlTick(activity[off]) }
            let m = min(n - off, tick - gridPos)
            let l = left + off, r = right + off
            if needBands { duckSegment(l, r, m) }
            if needShelf {
                shelfL.process(l, frameCount: m)
                shelfR.process(r, frameCount: m)
            }
            gridPos = (gridPos + m) & (tick - 1)
            off += m
        }

        var pk: Float = 0
        for i in 0..<n {
            if !left[i].isFinite { left[i] = 0 }
            if !right[i].isFinite { right[i] = 0 }
            pk = max(pk, max(abs(left[i]), abs(right[i])))
        }
        let blockDb = pk > 1e-6 ? 20 * log10f(pk) : -120
        peakDb = max(blockDb, max(-120, peakDb - peakFall * Float(n)))
    }

    /// 每 32 样本：按当前活动度更新让位目标；平滑高架增益
    private func controlTick(_ act: Float) {
        if duckEnabled {
            let a = Double(min(max(act.isFinite ? act : 0, 0), 1))
            tLow = dbToGain(-a * duckLowDb)
            tPres = dbToGain(-a * duckPresenceDb)
            tBroad = dbToGain(-a * duckBroadDb)
        } else {
            tLow = 1; tPres = 1; tBroad = 1
        }
        let d = shelfDbTarget - shelfDbCur
        shelfDbCur = abs(d) < 1e-3 ? shelfDbTarget : shelfDbCur + d * kShelf
        if shelfDbCur != shelfDbApplied {
            let c = BiquadCoefficients.highShelf(frequency: BackingProcessor.shelfHz, q: 0.7071, gainDb: shelfDbCur, sampleRate: fs)
            shelfL.setCoefficients(c)
            shelfR.setCoefficients(c)
            shelfDbApplied = shelfDbCur
        }
    }

    @inline(__always) private static func smoothStep(_ v: inout Double, _ t: Double, _ ka: Double, _ kr: Double) {
        let d = t - v
        if abs(d) < 1e-7 { v = t; return }
        v += d * (d < 0 ? ka : kr)     // 增益下降 = 让位（快），回升（慢）
    }

    private func duckSegment(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ m: Int) {
        let mid = self.mid, band = self.band
        // mid / side
        for i in 0..<m { mid[i] = (l[i] + r[i]) * 0.5 }
        var gl = gLow, gp = gPres, gb = gBroad
        let ka = kAttack, kr = kRelease
        let tl = tLow, tp = tPres, tb = tBroad
        // 低中频段
        bpLow.process(input: UnsafePointer(mid), output: band, frameCount: m)
        var glv = gl
        for i in 0..<m {
            BackingProcessor.smoothStep(&glv, tl, ka, kr)
            mid[i] -= Float(1 - glv) * band[i]
        }
        gl = glv
        // 临场感段（串联，作用在已处理的 mid 上）
        bpPresence.process(input: UnsafePointer(mid), output: band, frameCount: m)
        var gpv = gp
        for i in 0..<m {
            BackingProcessor.smoothStep(&gpv, tp, ka, kr)
            mid[i] -= Float(1 - gpv) * band[i]
        }
        gp = gpv
        // 重建 L/R 并整体让位
        for i in 0..<m {
            BackingProcessor.smoothStep(&gb, tb, ka, kr)
            let side = (l[i] - r[i]) * 0.5
            let k = Float(gb)
            l[i] = (mid[i] + side) * k
            r[i] = (mid[i] - side) * k
        }
        gLow = gl; gPres = gp; gBroad = gb
    }

    public func readMeters(into m: inout MixMeters) {
        m.backingPeakDb = peakDb
    }
}
