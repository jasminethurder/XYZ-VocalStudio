import Foundation

// 【A2 负责】高质量算法混响（人声用：柔和、不金属、不颗粒）。
//
// 信号流程（单声道输入 → 立体声 100% 湿声）：
//   输入低切/高切（各二阶巴特沃斯，截止频率平滑变化）
//   → 预延迟（最大 250 ms，读位置平滑滑动，三次拉格朗日插值）
//   → 早期反射（从预延迟后的信号取左右各 6 个抽头，时间按 size 缩放，再经过一级短全通“抹平”）
//   → 4 级串联全通扩散（长度几 ms、互为质数，系数随 diffusion）
//   → 16 路 FDN（16×16 Hadamard 正交反馈矩阵；延迟线长度为互不相同的质数，按 size 在约 12–120 ms 缩放，
//               衰减很长时自动加长以保证模态密度；每路读位置加 0.3–1 Hz、3–7 个样本深的慢调制（音高偏移 < 2 音分）
//               并用三次拉格朗日插值读取，打散金属振铃；size/decay 变化时延迟线以 ≤2% 的速度平滑滑动，不爆音）
//   → 每路一阶高架衰减滤波（低中频 RT60 = decaySeconds，高频 RT60 = decaySeconds × highDecayRatio）
//   → 左右用两组正交的符号向量从 16 路取出（互不相关），width 做 M/S 宽度
// 整体电平归一化：冲激响应每个声道的总能量约为 1（与 decay/size 无关），所以 levelDb 基本等于“湿声比干声低多少 dB”。
// 实测（44.1 kHz）：RT60 误差 ≈ 5%（500 Hz–4 kHz 频带 < 2%）；预延迟后约 60 ms 回声密度达到噪声水平；
// 冲激响应左右相关 ≈ 0；release 下处理 95 秒约 0.27 秒。
//
// 实时安全：所有缓冲区在 init 里按最大 size、最大预延迟和当前采样率预分配；update() 只记录目标值；
// process() 内部按固定的 32 样本控制网格（与外部块大小无关）平滑参数、更新系数，所以结果与调用块大小无关。

// MARK: - A2 内部小工具（混响、延迟、通道组装共用）

/// 夹到范围内；NaN/Inf 时用默认值
@inline(__always) func a2Clamp(_ v: Double, _ lo: Double, _ hi: Double, _ def: Double) -> Double {
    guard v.isFinite else { return def }
    return min(max(v, lo), hi)
}

/// ≥ n 的最小 2 的幂
func a2NextPow2(_ n: Int) -> Int {
    var p = 1
    while p < n { p <<= 1 }
    return p
}

func a2IsPrime(_ n: Int) -> Bool {
    if n < 2 { return false }
    if n % 2 == 0 { return n == 2 }
    var d = 3
    while d * d <= n {
        if n % d == 0 { return false }
        d += 2
    }
    return true
}

/// ≥ n 的最小质数
func a2PrimeAtLeast(_ n: Int) -> Int {
    var p = max(2, n)
    while !a2IsPrime(p) { p += 1 }
    return p
}

/// 一阶平滑器（Double 状态，接近目标时直接吸附，避免 Float 精度下永远“差一点”）
struct A2Smooth {
    var value: Double
    var target: Double
    var coeff: Double

    init(_ v: Double, coeff: Double) {
        value = v
        target = v
        self.coeff = coeff
    }

    /// 按时间常数（秒）和每步样本数设置系数
    static func coefficient(seconds: Double, sampleRate: Double, step: Int = 1) -> Double {
        let t = max(seconds, 1e-5)
        return 1.0 - exp(-Double(step) / (t * sampleRate))
    }

    @inline(__always) mutating func next() -> Double {
        let d = target - value
        if abs(d) <= 1e-7 * max(1.0, abs(target)) {
            value = target
        } else {
            value += d * coeff
        }
        return value
    }

    @inline(__always) mutating func snap() { value = target }
    var settled: Bool { value == target }
}

/// 双二阶滤波器（RBJ Audio EQ Cookbook，转置直接 II 型，Double 状态）。只在 A2 的处理器内部使用。
struct A2Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    var z1 = 0.0, z2 = 0.0

    @inline(__always) mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    mutating func reset() { z1 = 0; z2 = 0 }

    private mutating func set(_ nb0: Double, _ nb1: Double, _ nb2: Double, _ a0: Double, _ na1: Double, _ na2: Double) {
        let inv = 1.0 / a0
        b0 = nb0 * inv; b1 = nb1 * inv; b2 = nb2 * inv
        a1 = na1 * inv; a2 = na2 * inv
    }

    private static func w0(_ f: Double, _ fs: Double) -> Double {
        2.0 * Double.pi * min(max(f, 1.0), fs * 0.49) / fs
    }

    mutating func setLowPass(_ f: Double, q: Double, fs: Double) {
        let w = A2Biquad.w0(f, fs), c = cos(w), alpha = sin(w) / (2 * q)
        set((1 - c) / 2, 1 - c, (1 - c) / 2, 1 + alpha, -2 * c, 1 - alpha)
    }

    mutating func setHighPass(_ f: Double, q: Double, fs: Double) {
        let w = A2Biquad.w0(f, fs), c = cos(w), alpha = sin(w) / (2 * q)
        set((1 + c) / 2, -(1 + c), (1 + c) / 2, 1 + alpha, -2 * c, 1 - alpha)
    }

    /// 带通，中心频率处 0 dB
    mutating func setBandPass(_ f: Double, q: Double, fs: Double) {
        let w = A2Biquad.w0(f, fs), c = cos(w), alpha = sin(w) / (2 * q)
        set(alpha, 0, -alpha, 1 + alpha, -2 * c, 1 - alpha)
    }

    mutating func setHighShelf(_ f: Double, q: Double, gainDb: Double, fs: Double) {
        let a = pow(10.0, gainDb / 40.0)
        let w = A2Biquad.w0(f, fs), c = cos(w), alpha = sin(w) / (2 * q)
        let sa = 2 * sqrt(a) * alpha
        set(a * ((a + 1) + (a - 1) * c + sa),
            -2 * a * ((a - 1) + (a + 1) * c),
            a * ((a + 1) + (a - 1) * c - sa),
            (a + 1) - (a - 1) * c + sa,
            2 * ((a - 1) - (a + 1) * c),
            (a + 1) - (a - 1) * c - sa)
    }
}

/// 三次拉格朗日分数延迟读取。w 为“基准”写位置，读取 w − d 处（d 可为小数）的值。
/// 要求 w − floor(d) + 1 处已经写入（预延迟：w 为刚写入的位置，d ≥ 1；FDN：w 为尚未写入的位置，d ≥ 2）。
@inline(__always) func a2CubicRead(_ buf: UnsafeMutablePointer<Float>, _ mask: Int, _ w: Int, _ d: Double) -> Float {
    let di = Int(d)
    let f = Float(d - Double(di))
    let i0 = w &- di
    let xm1 = buf[(i0 &+ 1) & mask]
    let x0 = buf[i0 & mask]
    let x1 = buf[(i0 &- 1) & mask]
    let x2 = buf[(i0 &- 2) & mask]
    let fm1 = f - 1, fm2 = f - 2, fp1 = f + 1
    let t1 = fm1 * fm2
    let t2 = fp1 * f
    return (-f * t1 * (1.0 / 6.0)) * xm1 + (fp1 * t1 * 0.5) * x0 + (-t2 * fm2 * 0.5) * x1 + (t2 * fm1 * (1.0 / 6.0)) * x2
}

/// 线性插值分数延迟读取（早期反射抽头用）
@inline(__always) func a2LinearRead(_ buf: UnsafeMutablePointer<Float>, _ mask: Int, _ w: Int, _ d: Double) -> Float {
    let di = Int(d)
    let f = Float(d - Double(di))
    let i0 = w &- di
    let x0 = buf[i0 & mask]
    let x1 = buf[(i0 &- 1) & mask]
    return x0 + (x1 - x0) * f
}

// MARK: - 混响

public final class Reverb {
    // 固定结构常数
    private static let lineCount = 16
    private static let tick = 32                       // 控制网格（样本）
    private static let maxPreDelayMs = 250.0
    private static let maxLongestMs = 120.0            // size = 1 时最长延迟线
    private static let minLongestMs = 30.0             // size = 0 时最长延迟线
    /// 16 条线相对最长线的比例（0.42…1 大致几何分布 + 小扰动，避免规则间距）
    private static let lineRatios: [Double] = [1.0, 0.951, 0.884, 0.846, 0.787, 0.755, 0.701, 0.672,
                                               0.624, 0.598, 0.556, 0.533, 0.495, 0.474, 0.441, 0.421]
    /// 调制速度（Hz），0.3–1 Hz，各不相同
    private static let lfoRates: [Double] = [0.31, 0.83, 0.43, 0.97, 0.53, 0.37, 0.71, 0.61,
                                             0.34, 0.89, 0.47, 0.77, 0.58, 0.41, 0.66, 0.93]
    /// 注入与左右输出的符号向量（左右正交 → 互不相关）
    private static let injectSigns: [Float] = [-1, 1, -1, -1, 1, -1, -1, -1, 1, 1, 1, 1, 1, -1, -1, 1]
    private static let outLSigns: [Float] = [-1, 1, -1, 1, -1, -1, -1, 1, 1, 1, -1, -1, -1, -1, 1, -1]
    private static let outRSigns: [Float] = [-1, -1, -1, 1, -1, 1, -1, -1, -1, 1, 1, 1, -1, -1, -1, 1]
    /// 输入扩散全通长度（ms，换算后取互不相同的质数）
    private static let diffuserMs: [Double] = [2.9, 4.1, 6.3, 8.7]
    /// 早期反射抽头（ms，size 缩放前）与增益
    private static let erTimesL: [Double] = [3.1, 5.9, 9.7, 13.3, 18.4, 24.9]
    private static let erTimesR: [Double] = [3.9, 7.1, 10.9, 15.2, 20.6, 27.3]
    private static let erGainsL: [Float] = [0.92, -0.71, 0.60, 0.47, -0.37, 0.27]
    private static let erGainsR: [Float] = [0.88, 0.75, -0.57, 0.49, -0.34, -0.29]
    private static let erScaleMax = 2.0
    /// 衰减滤波高架的过渡频率（Hz）：低于它按 decaySeconds 衰减，高于它逐渐趋向 decaySeconds × highDecayRatio
    private static let shelfHz = 3500.0

    private let fs: Double
    private let maxBlockSize: Int

    // 预延迟缓冲（同时供早期反射抽头读取）
    private let pre: UnsafeMutablePointer<Float>
    private let preMask: Int
    private var preW = 0

    // 输入扩散全通
    private let ap: UnsafeMutablePointer<Float>
    private let apLen: Int
    private let apMask: Int
    private var apW = 0
    private let apDelay: UnsafeMutablePointer<Int>       // 4
    private var apG0 = 0.0, apG1 = 0.0                   // 前两级 / 后两级系数

    // 早期反射：抽头参数与“抹平”全通
    private let erOffL: UnsafeMutablePointer<Double>     // 6，样本数（size 缩放前）
    private let erOffR: UnsafeMutablePointer<Double>
    private let erGL: UnsafeMutablePointer<Float>
    private let erGR: UnsafeMutablePointer<Float>
    private let erAp: UnsafeMutablePointer<Float>        // 2 × erApLen
    private let erApLen: Int
    private let erApMask: Int
    private var erApW = 0
    private let erApDL: Int
    private let erApDR: Int
    private let erNormL: Float
    private let erNormR: Float

    // FDN
    private let lines: UnsafeMutablePointer<Float>       // lineCount × lineLen
    private let lineLen: Int
    private let lineMask: Int
    private var fw = 0
    private let lenTarget: UnsafeMutablePointer<Double>  // 目标长度（质数样本数）
    private let lenCur: UnsafeMutablePointer<Double>     // 平滑后的名义长度
    private let dCur: UnsafeMutablePointer<Double>       // 当前读延迟（含调制）
    private let dInc: UnsafeMutablePointer<Double>       // 每样本增量（控制网格内线性斜坡）
    private let lfoPhase: UnsafeMutablePointer<Double>
    private let lfoInc: UnsafeMutablePointer<Double>     // 每个控制步的相位增量
    private let shB0: UnsafeMutablePointer<Float>
    private let shB1: UnsafeMutablePointer<Float>
    private let shA1: UnsafeMutablePointer<Float>
    private let shS: UnsafeMutablePointer<Float>
    private let zb: UnsafeMutablePointer<Float>          // lineCount 个临时值
    private let inj: UnsafeMutablePointer<Float>
    private let cL: UnsafeMutablePointer<Float>
    private let cR: UnsafeMutablePointer<Float>

    // 输入滤波
    private var hp = A2Biquad()
    private var lp = A2Biquad()
    private var hpHzApplied = -1.0
    private var lpHzApplied = -1.0

    // 目标参数（update 写入）
    private var tPre = 0.0          // 样本
    private var tDecay = 1.4
    private var tRatio = 0.55
    private var tSize = 0.6
    private var tDiff = 0.75
    private var tLowLog = log(250.0)
    private var tHighLog = log(7000.0)
    private var tWidth = 1.0

    // 平滑后的参数（控制网格上更新）
    private var sPre = 0.0
    private var sDecayLog = log(1.4)
    private var sRatio = 0.55
    private var sSize = 0.6
    private var sDiff = 0.75
    private var sLowLog = log(250.0)
    private var sHighLog = log(7000.0)
    private var sWidth = 1.0
    private var shelvesDirty = true

    // 每样本斜坡量
    private var preCur = 1.0, preInc = 0.0
    private var erScaleCur = 1.0, erScaleInc = 0.0
    private var lateGainCur: Float = 0, lateGainInc: Float = 0
    private var erGainCur: Float = 0, erGainInc: Float = 0
    private var midGainCur: Float = 1, midGainInc: Float = 0
    private var sideGainCur: Float = 1, sideGainInc: Float = 0

    // 控制网格
    private var tickPos = 0
    private var needsSnap = true
    private var antiDenormal: Float = 1e-20

    // 平滑系数（每控制步）
    private let kPre: Double
    private let kSize: Double
    private let kFilter: Double
    private let kDecay: Double
    private let kWidth: Double
    private let maxPreStep: Double     // 每控制步预延迟最大变化（样本）
    private let maxLenStep: Double     // 每控制步延迟线最大变化（样本）
    private let shelfK: Double         // tan(π·shelfHz/fs)

    public init(sampleRate: Double, maxBlockSize: Int) {
        let fs = (sampleRate.isFinite && sampleRate > 1000) ? sampleRate : 44100
        self.fs = fs
        self.maxBlockSize = max(1, maxBlockSize)
        let n = Reverb.lineCount
        let tick = Double(Reverb.tick)

        // 预延迟 + 早期反射缓冲
        let preNeeded = Int(ceil((Reverb.maxPreDelayMs + Reverb.erTimesR.max()! * Reverb.erScaleMax + 5) * fs / 1000)) + 16
        let preLen = a2NextPow2(preNeeded)
        pre = .allocate(capacity: preLen)
        pre.initialize(repeating: 0, count: preLen)
        preMask = preLen - 1

        // 扩散全通：长度取互不相同的质数
        apDelay = .allocate(capacity: 4)
        var apMax = 1
        var used = [Int]()
        for i in 0..<4 {
            var p = a2PrimeAtLeast(Int((Reverb.diffuserMs[i] * fs / 1000).rounded()))
            while used.contains(p) { p = a2PrimeAtLeast(p + 1) }
            used.append(p)
            apDelay[i] = p
            apMax = max(apMax, p)
        }
        apLen = a2NextPow2(apMax + 2)
        apMask = apLen - 1
        ap = .allocate(capacity: apLen * 4)
        ap.initialize(repeating: 0, count: apLen * 4)

        // 早期反射
        erOffL = .allocate(capacity: 6); erOffR = .allocate(capacity: 6)
        erGL = .allocate(capacity: 6); erGR = .allocate(capacity: 6)
        var eL: Float = 0, eR: Float = 0
        for i in 0..<6 {
            erOffL[i] = Reverb.erTimesL[i] * fs / 1000
            erOffR[i] = Reverb.erTimesR[i] * fs / 1000
            erGL[i] = Reverb.erGainsL[i]
            erGR[i] = Reverb.erGainsR[i]
            eL += erGL[i] * erGL[i]
            eR += erGR[i] * erGR[i]
        }
        erNormL = 1 / sqrtf(eL)
        erNormR = 1 / sqrtf(eR)
        erApDL = a2PrimeAtLeast(Int(1.13e-3 * fs))
        erApDR = a2PrimeAtLeast(Int(1.39e-3 * fs))
        erApLen = a2NextPow2(max(erApDL, erApDR) + 2)
        erApMask = erApLen - 1
        erAp = .allocate(capacity: erApLen * 2)
        erAp.initialize(repeating: 0, count: erApLen * 2)

        // FDN 延迟线：最长 120 ms + 调制深度 + 插值余量
        let maxLine = Int(ceil(Reverb.maxLongestMs * fs / 1000)) + Int(ceil(10 * fs / 44100)) + 64
        lineLen = a2NextPow2(maxLine)
        lineMask = lineLen - 1
        lines = .allocate(capacity: lineLen * n)
        lines.initialize(repeating: 0, count: lineLen * n)

        func dbl() -> UnsafeMutablePointer<Double> {
            let p = UnsafeMutablePointer<Double>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }
        func flt(_ v: Float = 0) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: v, count: n)
            return p
        }
        lenTarget = dbl(); lenCur = dbl(); dCur = dbl(); dInc = dbl(); lfoPhase = dbl(); lfoInc = dbl()
        shB0 = flt(1); shB1 = flt(); shA1 = flt(); shS = flt()
        zb = flt(); inj = flt(); cL = flt(); cR = flt()
        for i in 0..<n {
            lfoPhase[i] = 2 * Double.pi * Double(i) * 0.381966
            lfoInc[i] = 2 * Double.pi * Reverb.lfoRates[i] * tick / fs
            inj[i] = Reverb.injectSigns[i]
            cL[i] = Reverb.outLSigns[i]
            cR[i] = Reverb.outRSigns[i]
        }

        kPre = A2Smooth.coefficient(seconds: 0.06, sampleRate: fs, step: Reverb.tick)
        kSize = A2Smooth.coefficient(seconds: 0.12, sampleRate: fs, step: Reverb.tick)
        kFilter = A2Smooth.coefficient(seconds: 0.03, sampleRate: fs, step: Reverb.tick)
        kDecay = A2Smooth.coefficient(seconds: 0.05, sampleRate: fs, step: Reverb.tick)
        kWidth = A2Smooth.coefficient(seconds: 0.03, sampleRate: fs, step: Reverb.tick)
        maxPreStep = 0.2 * tick
        maxLenStep = 0.02 * tick      // 改 size/decay 时延迟线最多以 2% 的速度滑动（尾巴音高偏移 < 35 音分）
        shelfK = tan(Double.pi * min(Reverb.shelfHz, fs * 0.4) / fs)

        update(ReverbSettings())
    }

    deinit {
        pre.deallocate(); ap.deallocate(); apDelay.deallocate()
        erOffL.deallocate(); erOffR.deallocate(); erGL.deallocate(); erGR.deallocate(); erAp.deallocate()
        lines.deallocate()
        lenTarget.deallocate(); lenCur.deallocate(); dCur.deallocate(); dInc.deallocate()
        lfoPhase.deallocate(); lfoInc.deallocate()
        shB0.deallocate(); shB1.deallocate(); shA1.deallocate(); shS.deallocate()
        zb.deallocate(); inj.deallocate(); cL.deallocate(); cR.deallocate()
    }

    /// 实时安全：只记录目标值（含质数长度的计算，不分配内存）
    public func update(_ s: ReverbSettings) {
        tPre = a2Clamp(s.preDelayMs, 0, Reverb.maxPreDelayMs, 40) * fs / 1000
        tDecay = a2Clamp(s.decaySeconds, 0.1, 12, 1.4)
        tRatio = a2Clamp(s.highDecayRatio, 0.05, 1, 0.55)
        tSize = a2Clamp(s.size, 0, 1, 0.6)
        tDiff = a2Clamp(s.diffusion, 0, 1, 0.75)
        let nyq = fs * 0.45
        let low = a2Clamp(s.lowCutHz, 20, 2000, 250)
        let high = a2Clamp(s.highCutHz, 500, 20000, 7000)
        tLowLog = log(min(low, nyq * 0.5))
        tHighLog = log(min(max(high, low * 1.5), nyq))
        tWidth = a2Clamp(s.width, 0, 1, 1)

        // 延迟线目标长度：最长线 = 30·4^size ms（30–120 ms），各线按比例，取互不相同的质数。
        // 衰减很长时保证模态足够密（16 条线总长 ≥ 约 RT60/4，最长线 ≥ 23 ms × RT60），否则小房间 + 长衰减会有金属振铃。
        let longestMs = min(max(Reverb.minLongestMs * pow(4.0, tSize), 23 * tDecay), Reverb.maxLongestMs)
        let longest = longestMs * fs / 1000
        let n = Reverb.lineCount
        for i in 0..<n {
            var p = a2PrimeAtLeast(Int((longest * Reverb.lineRatios[i]).rounded()))
            var clash = true
            while clash {
                clash = false
                for j in 0..<i where Int(lenTarget[j]) == p {
                    clash = true
                    p = a2PrimeAtLeast(p + 1)
                    break
                }
            }
            lenTarget[i] = Double(p)
        }
    }

    /// 清空声音状态（参数保留，平滑值直接跳到目标）
    public func reset() {
        pre.update(repeating: 0, count: preMask + 1)
        ap.update(repeating: 0, count: apLen * 4)
        erAp.update(repeating: 0, count: erApLen * 2)
        lines.update(repeating: 0, count: lineLen * Reverb.lineCount)
        shS.update(repeating: 0, count: Reverb.lineCount)
        hp.reset(); lp.reset()
        preW = 0; apW = 0; erApW = 0; fw = 0
        tickPos = 0
        needsSnap = true
    }

    public func process(input: UnsafePointer<Float>, outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>, frameCount: Int) {
        var done = 0
        let tick = Reverb.tick
        while done < frameCount {
            if tickPos == 0 { controlTick() }
            let n = min(frameCount - done, tick - tickPos)
            render(input + done, outL + done, outR + done, n)
            tickPos = (tickPos + n) & (tick - 1)
            done += n
        }
    }

    // MARK: 控制网格

    /// 每 32 个样本调用一次：平滑参数、更新滤波器系数，并为接下来 32 个样本设置线性斜坡
    private func controlTick() {
        let n = Reverb.lineCount
        let tick = Double(Reverb.tick)
        let snap = needsSnap

        if snap {
            sPre = tPre
            sDecayLog = log(tDecay)
            sRatio = tRatio
            sSize = tSize
            sDiff = tDiff
            sLowLog = tLowLog
            sHighLog = tHighLog
            sWidth = tWidth
            for i in 0..<n { lenCur[i] = lenTarget[i] }
            shelvesDirty = true
        } else {
            var dp = (tPre - sPre) * kPre
            dp = min(max(dp, -maxPreStep), maxPreStep)
            sPre = abs(tPre - sPre) < 0.01 ? tPre : sPre + dp
            sDecayLog = smoothTo(sDecayLog, log(tDecay), kDecay, 1e-5)
            sRatio = smoothTo(sRatio, tRatio, kDecay, 1e-5)
            sSize = smoothTo(sSize, tSize, kSize, 1e-5)
            sDiff = smoothTo(sDiff, tDiff, kDecay, 1e-5)
            sLowLog = smoothTo(sLowLog, tLowLog, kFilter, 1e-4)
            sHighLog = smoothTo(sHighLog, tHighLog, kFilter, 1e-4)
            sWidth = smoothTo(sWidth, tWidth, kWidth, 1e-5)
            for i in 0..<n {
                let d = lenTarget[i] - lenCur[i]
                if d != 0 {
                    if abs(d) < 0.01 {
                        lenCur[i] = lenTarget[i]
                    } else {
                        lenCur[i] += min(max(d * kSize, -maxLenStep), maxLenStep)
                    }
                    shelvesDirty = true
                }
            }
        }

        // 输入滤波器
        if sLowLog != hpHzApplied {
            hp.setHighPass(exp(sLowLog), q: 0.7071, fs: fs)
            hpHzApplied = sLowLog
        }
        if sHighLog != lpHzApplied {
            lp.setLowPass(exp(sHighLog), q: 0.7071, fs: fs)
            lpHzApplied = sHighLog
        }

        // 扩散系数
        apG0 = 0.1 + 0.62 * sDiff
        apG1 = 0.1 + 0.52 * sDiff

        // 衰减滤波（一阶高架）：DC 增益 gLo，Nyquist 增益 gHi
        let decay = exp(sDecayLog)
        if shelvesDirty || snap || decayChanged(decay) {
            let k = shelfK
            let c = -3.0 * log(10.0) / (decay * fs)
            for i in 0..<n {
                let L = lenCur[i]
                let gLo = exp(c * L)
                let gHi = exp(c * L / sRatio)
                let r = sqrt(gLo / gHi)
                let a0 = 1 + k / r
                shB0[i] = Float(gHi * (1 + k * r) / a0)
                shB1[i] = Float(gHi * (k * r - 1) / a0)
                shA1[i] = Float((k / r - 1) / a0)
            }
            shelvesDirty = false
            lastDecayApplied = decay
            lastRatioApplied = sRatio
        }

        // 调制后的读延迟：斜坡到下一个控制点
        // 调制深度随延迟线长度增加（约 3–7.5 个样本 @44.1k），最大音高偏移 < 2 音分，听不出颤音
        let depth = (1.5 + 0.05 * (lenCur[0] * 1000 / fs)) * fs / 44100
        var lenSum = 0.0
        for i in 0..<n {
            lfoPhase[i] += lfoInc[i]
            if lfoPhase[i] > 2 * Double.pi { lfoPhase[i] -= 2 * Double.pi }
            let next = lenCur[i] + depth * sin(lfoPhase[i])
            if snap { dCur[i] = next; dInc[i] = 0 } else { dInc[i] = (next - dCur[i]) / tick }
            lenSum += lenCur[i]
        }

        // 预延迟读位置（≥1 样本）
        let preNext = 1.0 + sPre
        if snap { preCur = preNext; preInc = 0 } else { preInc = (preNext - preCur) / tick }

        // 早期反射时间缩放
        let erScaleNext = 0.6 + 1.4 * sSize
        if snap { erScaleCur = erScaleNext; erScaleInc = 0 } else { erScaleInc = (erScaleNext - erScaleCur) / tick }

        // 电平归一化：晚期混响能量 ≈ (1 − erFrac)，早期反射能量 ≈ erFrac
        let lavg = lenSum / Double(n)
        let erFrac = 0.22 - 0.12 * sSize
        // 每过一遍延迟线能量乘 e^(−x)，x = 13.8·L/(RT60·fs)；总能量 = N/(1 − e^(−x))（第一遍不衰减）
        let x = 13.8 * lavg / (decay * fs)
        let late = sqrt((1 - exp(-x)) / Double(n)) * sqrt(1 - erFrac)
        let er = sqrt(erFrac)
        // 宽度（M/S），保持每个声道能量不变
        let w = sWidth
        let comp = sqrt(2 / (1 + w * w))
        let lateNext = Float(late), erNext = Float(er)
        let midNext = Float(comp), sideNext = Float(comp * w)
        let inv = 1 / Float(tick)
        if snap {
            lateGainCur = lateNext; lateGainInc = 0
            erGainCur = erNext; erGainInc = 0
            midGainCur = midNext; midGainInc = 0
            sideGainCur = sideNext; sideGainInc = 0
        } else {
            lateGainInc = (lateNext - lateGainCur) * inv
            erGainInc = (erNext - erGainCur) * inv
            midGainInc = (midNext - midGainCur) * inv
            sideGainInc = (sideNext - sideGainCur) * inv
        }
        needsSnap = false
    }

    private var lastDecayApplied = -1.0
    private var lastRatioApplied = -1.0
    @inline(__always) private func decayChanged(_ d: Double) -> Bool { d != lastDecayApplied || sRatio != lastRatioApplied }

    @inline(__always) private func smoothTo(_ v: Double, _ t: Double, _ k: Double, _ eps: Double) -> Double {
        let d = t - v
        return abs(d) < eps ? t : v + d * k
    }

    // MARK: 逐样本处理（n ≤ 32，不跨控制点）

    private func render(_ input: UnsafePointer<Float>, _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>, _ count: Int) {
        let n = Reverb.lineCount
        var hp = self.hp, lp = self.lp
        let pre = self.pre, preMask = self.preMask
        var preW = self.preW
        let ap = self.ap, apLen = self.apLen, apMask = self.apMask
        var apW = self.apW
        let apD0 = apDelay[0], apD1 = apDelay[1], apD2 = apDelay[2], apD3 = apDelay[3]
        let g0 = Float(apG0), g1 = Float(apG1)
        let erAp = self.erAp, erApMask = self.erApMask, erApLen = self.erApLen
        var erApW = self.erApW
        let erApDL = self.erApDL, erApDR = self.erApDR
        let erOffL = self.erOffL, erOffR = self.erOffR, erGL = self.erGL, erGR = self.erGR
        let erNormL = self.erNormL, erNormR = self.erNormR
        let lines = self.lines, lineLen = self.lineLen, lineMask = self.lineMask
        var fw = self.fw
        let dCur = self.dCur, dInc = self.dInc
        let shB0 = self.shB0, shB1 = self.shB1, shA1 = self.shA1, shS = self.shS
        let zb = self.zb, inj = self.inj, cL = self.cL, cR = self.cR
        var preCur = self.preCur
        let preInc = self.preInc
        var erScale = self.erScaleCur
        let erScaleInc = self.erScaleInc
        var lateG = lateGainCur, erG = erGainCur, midG = midGainCur, sideG = sideGainCur
        let lateI = lateGainInc, erI = erGainInc, midI = midGainInc, sideI = sideGainInc
        var dn = antiDenormal
        let hadamardScale: Float = 0.25   // 1/√16
        let erApG: Float = 0.55

        for k in 0..<count {
            // 1. 输入带限
            var x = Double(input[k])
            x = hp.process(x)
            x = lp.process(x)
            pre[preW] = Float(x) + dn
            dn = -dn

            // 2. 预延迟
            let u = a2CubicRead(pre, preMask, preW, preCur)

            // 3. 早期反射（以预延迟后的位置为起点）
            var el: Float = 0, er: Float = 0
            for t in 0..<6 {
                el += erGL[t] * a2LinearRead(pre, preMask, preW, preCur + erOffL[t] * erScale)
                er += erGR[t] * a2LinearRead(pre, preMask, preW, preCur + erOffR[t] * erScale)
            }
            el *= erNormL
            er *= erNormR
            // 一级短全通把离散抽头抹平一点
            do {
                let bL = erAp
                let dL = bL[(erApW &- erApDL) & erApMask]
                let wL = el + erApG * dL
                bL[erApW] = wL
                el = dL - erApG * wL
                let bR = erAp + erApLen
                let dR = bR[(erApW &- erApDR) & erApMask]
                let wR = er + erApG * dR
                bR[erApW] = wR
                er = dR - erApG * wR
                erApW = (erApW &+ 1) & erApMask
            }

            // 4. 输入扩散（4 级串联全通）
            var v = u
            do {
                let b0 = ap
                let d0 = b0[(apW &- apD0) & apMask]
                let w0 = v + g0 * d0
                b0[apW] = w0
                v = d0 - g0 * w0
                let b1 = ap + apLen
                let d1 = b1[(apW &- apD1) & apMask]
                let w1 = v + g0 * d1
                b1[apW] = w1
                v = d1 - g0 * w1
                let b2 = ap + 2 * apLen
                let d2 = b2[(apW &- apD2) & apMask]
                let w2 = v + g1 * d2
                b2[apW] = w2
                v = d2 - g1 * w2
                let b3 = ap + 3 * apLen
                let d3 = b3[(apW &- apD3) & apMask]
                let w3 = v + g1 * d3
                b3[apW] = w3
                v = d3 - g1 * w3
                apW = (apW &+ 1) & apMask
            }

            // 5. FDN：读（调制 + 三次拉格朗日插值）→ 衰减滤波 → Hadamard → 写回（加注入）
            //    （写成 while 循环 + 指针，debug 构建下也足够快）
            var outLate: Float = 0, outLateR: Float = 0
            var i = 0
            while i < n {
                let d = dCur[i]
                let di = Int(d)
                let f = Float(d - Double(di))
                let base = lines + i &* lineLen
                let i0 = fw &- di
                let xm1 = base[(i0 &+ 1) & lineMask]
                let x0 = base[i0 & lineMask]
                let x1 = base[(i0 &- 1) & lineMask]
                let x2 = base[(i0 &- 2) & lineMask]
                let fm1 = f - 1, fm2 = f - 2, fp1 = f + 1
                let t1 = fm1 * fm2, t2 = fp1 * f
                let y = (-f * t1 * (1.0 / 6.0)) * xm1 + (fp1 * t1 * 0.5) * x0 + (-t2 * fm2 * 0.5) * x1 + (t2 * fm1 * (1.0 / 6.0)) * x2
                dCur[i] = d + dInc[i]
                let z = shB0[i] * y + shS[i]
                shS[i] = shB1[i] * y - shA1[i] * z
                zb[i] = z
                outLate += cL[i] * y
                outLateR += cR[i] * y
                i &+= 1
            }
            // 16×16 Hadamard（快速沃尔什变换，4 级蝶形全部展开）+ 注入，写回延迟线
            let p0 = zb[0], p1 = zb[1], p2 = zb[2], p3 = zb[3], p4 = zb[4], p5 = zb[5], p6 = zb[6], p7 = zb[7], p8 = zb[8], p9 = zb[9], p10 = zb[10], p11 = zb[11], p12 = zb[12], p13 = zb[13], p14 = zb[14], p15 = zb[15]
            let q0 = p0 + p1, q1 = p0 - p1, q2 = p2 + p3, q3 = p2 - p3
            let q4 = p4 + p5, q5 = p4 - p5, q6 = p6 + p7, q7 = p6 - p7
            let q8 = p8 + p9, q9 = p8 - p9, q10 = p10 + p11, q11 = p10 - p11
            let q12 = p12 + p13, q13 = p12 - p13, q14 = p14 + p15, q15 = p14 - p15
            let r0 = q0 + q2, r2 = q0 - q2, r1 = q1 + q3, r3 = q1 - q3
            let r4 = q4 + q6, r6 = q4 - q6, r5 = q5 + q7, r7 = q5 - q7
            let r8 = q8 + q10, r10 = q8 - q10, r9 = q9 + q11, r11 = q9 - q11
            let r12 = q12 + q14, r14 = q12 - q14, r13 = q13 + q15, r15 = q13 - q15
            let s0 = r0 + r4, s4 = r0 - r4, s1 = r1 + r5, s5 = r1 - r5
            let s2 = r2 + r6, s6 = r2 - r6, s3 = r3 + r7, s7 = r3 - r7
            let s8 = r8 + r12, s12 = r8 - r12, s9 = r9 + r13, s13 = r9 - r13
            let s10 = r10 + r14, s14 = r10 - r14, s11 = r11 + r15, s15 = r11 - r15
            let t0 = s0 + s8, t8 = s0 - s8, t1 = s1 + s9, t9 = s1 - s9
            let t2 = s2 + s10, t10 = s2 - s10, t3 = s3 + s11, t11 = s3 - s11
            let t4 = s4 + s12, t12 = s4 - s12, t5 = s5 + s13, t13 = s5 - s13
            let t6 = s6 + s14, t14 = s6 - s14, t7 = s7 + s15, t15 = s7 - s15
            (lines + 0 &* lineLen)[fw] = t0 * hadamardScale + inj[0] * v
            (lines + 1 &* lineLen)[fw] = t1 * hadamardScale + inj[1] * v
            (lines + 2 &* lineLen)[fw] = t2 * hadamardScale + inj[2] * v
            (lines + 3 &* lineLen)[fw] = t3 * hadamardScale + inj[3] * v
            (lines + 4 &* lineLen)[fw] = t4 * hadamardScale + inj[4] * v
            (lines + 5 &* lineLen)[fw] = t5 * hadamardScale + inj[5] * v
            (lines + 6 &* lineLen)[fw] = t6 * hadamardScale + inj[6] * v
            (lines + 7 &* lineLen)[fw] = t7 * hadamardScale + inj[7] * v
            (lines + 8 &* lineLen)[fw] = t8 * hadamardScale + inj[8] * v
            (lines + 9 &* lineLen)[fw] = t9 * hadamardScale + inj[9] * v
            (lines + 10 &* lineLen)[fw] = t10 * hadamardScale + inj[10] * v
            (lines + 11 &* lineLen)[fw] = t11 * hadamardScale + inj[11] * v
            (lines + 12 &* lineLen)[fw] = t12 * hadamardScale + inj[12] * v
            (lines + 13 &* lineLen)[fw] = t13 * hadamardScale + inj[13] * v
            (lines + 14 &* lineLen)[fw] = t14 * hadamardScale + inj[14] * v
            (lines + 15 &* lineLen)[fw] = t15 * hadamardScale + inj[15] * v
            fw = (fw &+ 1) & lineMask

            // 6. 输出：晚期 + 早期，M/S 宽度
            let l = outLate * lateG + el * erG
            let r = outLateR * lateG + er * erG
            let mid = (l + r) * 0.5
            let side = (l - r) * 0.5
            outL[k] = mid * midG + side * sideG
            outR[k] = mid * midG - side * sideG

            preCur += preInc
            erScale += erScaleInc
            lateG += lateI; erG += erI; midG += midI; sideG += sideI
            preW = (preW &+ 1) & preMask
        }

        self.hp = hp; self.lp = lp
        self.preW = preW; self.apW = apW; self.erApW = erApW; self.fw = fw
        self.preCur = preCur; self.erScaleCur = erScale
        lateGainCur = lateG; erGainCur = erG; midGainCur = midG; sideGainCur = sideG
        antiDenormal = dn
    }
}
