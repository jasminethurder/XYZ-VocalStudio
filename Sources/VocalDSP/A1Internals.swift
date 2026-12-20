import Foundation
import Accelerate

// 【A1 负责】VocalDSP 内部共用的小工具：Kaiser 窗、系数可平滑过渡的双二阶、真峰值插值滤波器、最小相位 FIR 设计。
// 全部是 internal，不属于公开 API。

// MARK: - 数学

/// 零阶修正贝塞尔函数 I0（Kaiser 窗用）
func a1BesselI0(_ x: Double) -> Double {
    var sum = 1.0
    var term = 1.0
    let q = x * x / 4
    var k = 1.0
    while k < 600 {
        term *= q / (k * k)
        sum += term
        if term < sum * 1e-17 { break }
        k += 1
    }
    return sum
}

/// Kaiser 窗，t ∈ [-1, 1]，窗外为 0
func a1Kaiser(_ t: Double, beta: Double) -> Double {
    if abs(t) > 1 { return 0 }
    return a1BesselI0(beta * (max(0, 1 - t * t)).squareRoot()) / a1BesselI0(beta)
}

/// 归一化 sinc：sin(πx)/(πx)
@inline(__always) func a1Sinc(_ x: Double) -> Double {
    if abs(x) < 1e-12 { return 1 }
    let px = Double.pi * x
    return sin(px) / px
}

/// 由阻带衰减（dB）估计 Kaiser β
func a1KaiserBeta(attenuationDb a: Double) -> Double {
    if a > 50 { return 0.1102 * (a - 8.7) }
    if a >= 21 { return 0.5842 * pow(a - 21, 0.4) + 0.07886 * (a - 21) }
    return 0
}

/// 一阶平滑系数：每步向目标靠近的比例（steps 个样本的时间常数为 ms）
@inline(__always) func a1SmoothCoef(ms: Double, sampleRate: Double, steps: Double = 1) -> Double {
    let fs = sampleRate > 0 ? sampleRate : 44100
    let tau = max(ms, 0.001) * 0.001 * fs
    return 1 - exp(-steps / tau)
}

// MARK: - 系数可平滑过渡的双二阶

/// 内部用的双二阶（转置直接 II 型，Double 状态）。setTarget 后在 rampSteps 个“步”内把系数线性过渡到目标，
/// 每步由调用者在处理一小段（通常 16 个样本）之前调用 advance()。
/// 稳定的双二阶系数集合（a1,a2 三角形）是凸的，线性插值的中间系数也稳定。
struct A1RampBiquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    var target = BiquadCoefficients.identity
    var d0 = 0.0, d1 = 0.0, d2 = 0.0, d3 = 0.0, d4 = 0.0
    var stepsLeft = 0
    var z1 = 0.0, z2 = 0.0

    init() {}

    init(_ c: BiquadCoefficients) {
        b0 = c.b0; b1 = c.b1; b2 = c.b2; a1 = c.a1; a2 = c.a2
        target = c
    }

    var isSettled: Bool { stepsLeft == 0 }

    /// 已稳定且系数是直通
    var isIdentity: Bool {
        stepsLeft == 0 && b0 == 1 && b1 == 0 && b2 == 0 && a1 == 0 && a2 == 0
    }

    mutating func setTarget(_ c: BiquadCoefficients, rampSteps: Int, snap: Bool) {
        if snap || rampSteps <= 0 {
            target = c
            snapToTarget()
            if isIdentity { clearState() }
            return
        }
        if c == target { return }
        target = c
        let n = Double(rampSteps)
        d0 = (c.b0 - b0) / n
        d1 = (c.b1 - b1) / n
        d2 = (c.b2 - b2) / n
        d3 = (c.a1 - a1) / n
        d4 = (c.a2 - a2) / n
        stepsLeft = rampSteps
    }

    mutating func snapToTarget() {
        b0 = target.b0; b1 = target.b1; b2 = target.b2; a1 = target.a1; a2 = target.a2
        stepsLeft = 0
    }

    @inline(__always) mutating func advance() {
        guard stepsLeft > 0 else { return }
        stepsLeft -= 1
        if stepsLeft == 0 {
            snapToTarget()
        } else {
            b0 += d0; b1 += d1; b2 += d2; a1 += d3; a2 += d4
        }
    }

    @inline(__always) mutating func clearState() { z1 = 0; z2 = 0 }

    @inline(__always) mutating func flushDenormals() {
        if abs(z1) < 1e-30 { z1 = 0 }
        if abs(z2) < 1e-30 { z2 = 0 }
        if !z1.isFinite || !z2.isFinite { z1 = 0; z2 = 0 }
    }

    @inline(__always) mutating func tick(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    /// 原地处理一段（系数在这段内不变）
    @inline(__always) mutating func run(_ buf: UnsafeMutablePointer<Float>, _ n: Int) {
        var s1 = z1, s2 = z2
        let c0 = b0, c1 = b1, c2 = b2, e1 = a1, e2 = a2
        for i in 0..<n {
            let x = Double(buf[i])
            let y = c0 * x + s1
            s1 = c1 * x - e1 * y + s2
            s2 = c2 * x - e2 * y
            buf[i] = Float(y)
        }
        z1 = s1; z2 = s2
    }

    /// 非原地处理一段
    @inline(__always) mutating func run(_ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>, _ n: Int) {
        var s1 = z1, s2 = z2
        let c0 = b0, c1 = b1, c2 = b2, e1 = a1, e2 = a2
        for i in 0..<n {
            let x = Double(input[i])
            let y = c0 * x + s1
            s1 = c1 * x - e1 * y + s2
            s2 = c2 * x - e2 * y
            output[i] = Float(y)
        }
        z1 = s1; z2 = s2
    }
}

extension A1RampBiquad {
    /// 四级串联在同一个循环里处理：各级的递归互相独立，CPU 可以并行流水，比逐级处理快数倍。
    /// 结果与逐级调用 run 完全相同。不用的级传入一个直通（identity、状态为 0）的级即可。
    static func runFused4(_ p0: UnsafeMutablePointer<A1RampBiquad>, _ p1: UnsafeMutablePointer<A1RampBiquad>,
                          _ p2: UnsafeMutablePointer<A1RampBiquad>, _ p3: UnsafeMutablePointer<A1RampBiquad>,
                          _ buf: UnsafeMutablePointer<Float>, _ n: Int) {
        let ab0 = p0.pointee.b0, ab1 = p0.pointee.b1, ab2 = p0.pointee.b2, aa1 = p0.pointee.a1, aa2 = p0.pointee.a2
        let bb0 = p1.pointee.b0, bb1 = p1.pointee.b1, bb2 = p1.pointee.b2, ba1 = p1.pointee.a1, ba2 = p1.pointee.a2
        let cb0 = p2.pointee.b0, cb1 = p2.pointee.b1, cb2 = p2.pointee.b2, ca1 = p2.pointee.a1, ca2 = p2.pointee.a2
        let db0 = p3.pointee.b0, db1 = p3.pointee.b1, db2 = p3.pointee.b2, da1 = p3.pointee.a1, da2 = p3.pointee.a2
        var az1 = p0.pointee.z1, az2 = p0.pointee.z2
        var bz1 = p1.pointee.z1, bz2 = p1.pointee.z2
        var cz1 = p2.pointee.z1, cz2 = p2.pointee.z2
        var dz1 = p3.pointee.z1, dz2 = p3.pointee.z2
        for i in 0..<n {
            let x = Double(buf[i])
            let ya = ab0 * x + az1
            az1 = ab1 * x - aa1 * ya + az2
            az2 = ab2 * x - aa2 * ya
            let yb = bb0 * ya + bz1
            bz1 = bb1 * ya - ba1 * yb + bz2
            bz2 = bb2 * ya - ba2 * yb
            let yc = cb0 * yb + cz1
            cz1 = cb1 * yb - ca1 * yc + cz2
            cz2 = cb2 * yb - ca2 * yc
            let yd = db0 * yc + dz1
            dz1 = db1 * yc - da1 * yd + dz2
            dz2 = db2 * yc - da2 * yd
            buf[i] = Float(yd)
        }
        p0.pointee.z1 = az1; p0.pointee.z2 = az2
        p1.pointee.z1 = bz1; p1.pointee.z2 = bz2
        p2.pointee.z1 = cz1; p2.pointee.z2 = cz2
        p3.pointee.z1 = dz1; p3.pointee.z2 = dz2
    }
}

/// 系数过渡的默认参数：每 16 个样本走一步，约 20 ms 走完
enum A1Ramp {
    static let subBlock = 16
    static func steps(sampleRate: Double, ms: Double = 20) -> Int {
        max(1, Int((ms * 0.001 * sampleRate / Double(subBlock)).rounded()))
    }
}

// MARK: - 真峰值插值滤波器（响度表和限幅器共用，保证两者对“真峰值”的估计完全一致）

/// 4 倍过采样插值：原型为 97 点 Kaiser 加窗 sinc（截止 = 原采样率的奈奎斯特频率），中心在第 48 点。
/// 相位 0 恰好是原样本延迟 12 点；相位 k（1...3）给出 x(n − 12 + k/4) 的估计：y_k[n] = Σ_j h_k[j]·x[n−j]。
enum A1TruePeakFIR {
    static let delay = 12
    static let tapsPerPhase = 24
    /// 三个分数相位（k = 1, 2, 3）的系数，每个 24 点，按时间顺序（h_k[0] 乘最新样本）
    static let phases: [[Float]] = {
        let center = 48
        let beta = 7.0
        var out: [[Float]] = []
        for k in 1...3 {
            var taps = [Double](repeating: 0, count: tapsPerPhase)
            for j in 0..<tapsPerPhase {
                let i = 4 * j + k
                let t = Double(i - center) / 4.0
                taps[j] = a1Sinc(t) * a1Kaiser(Double(i - center) / Double(center), beta: beta)
            }
            let s = taps.reduce(0, +)
            out.append(taps.map { Float($0 / s) })   // 每个相位直流增益归一为 1
        }
        return out
    }()

    /// 为 vDSP_conv 准备的倒序系数（vDSP_conv 用正步长时做相关运算）
    static let phasesReversed: [[Float]] = phases.map { Array($0.reversed()) }
}

// MARK: - 最小相位 FIR（倒谱法）

/// 把线性相位 FIR 转为幅度响应基本相同的最小相位 FIR（低频群延迟很小）。只在初始化时调用。
func a1MinimumPhase(_ h: [Double], fftSize: Int = 16384) -> [Double] {
    let n = fftSize
    guard h.count < n / 4,
          let fwd = vDSP_DFT_zop_CreateSetupD(nil, vDSP_Length(n), .FORWARD),
          let inv = vDSP_DFT_zop_CreateSetupD(fwd, vDSP_Length(n), .INVERSE) else { return h }
    defer {
        vDSP_DFT_DestroySetupD(inv)
        vDSP_DFT_DestroySetupD(fwd)
    }
    var re = [Double](repeating: 0, count: n)
    var im = [Double](repeating: 0, count: n)
    var oRe = [Double](repeating: 0, count: n)
    var oIm = [Double](repeating: 0, count: n)
    for i in 0..<h.count { re[i] = h[i] }
    vDSP_DFT_ExecuteD(fwd, re, im, &oRe, &oIm)
    // 对数幅度
    for i in 0..<n {
        let m = (oRe[i] * oRe[i] + oIm[i] * oIm[i]).squareRoot()
        re[i] = log(max(m, 1e-9))
        im[i] = 0
    }
    vDSP_DFT_ExecuteD(inv, re, im, &oRe, &oIm)   // 实倒谱 × n
    // 折叠成因果倒谱
    let invN = 1.0 / Double(n)
    re[0] = oRe[0] * invN
    for i in 1..<(n / 2) { re[i] = 2 * oRe[i] * invN }
    re[n / 2] = oRe[n / 2] * invN
    for i in (n / 2 + 1)..<n { re[i] = 0 }
    for i in 0..<n { im[i] = 0 }
    vDSP_DFT_ExecuteD(fwd, re, im, &oRe, &oIm)
    for i in 0..<n {
        let e = exp(oRe[i])
        re[i] = e * cos(oIm[i])
        im[i] = e * sin(oIm[i])
    }
    vDSP_DFT_ExecuteD(inv, re, im, &oRe, &oIm)
    return (0..<h.count).map { oRe[$0] * invN }
}

// MARK: - 4 倍过采样器（饱和器用）

/// 4 倍过采样用的低通原型：224 点 Kaiser 加窗 sinc（通带到 0.45·fs 波动 < 0.001 dB，阻带从 0.55·fs 起约 -89 dB），
/// 再转为最小相位（幅度响应不变），低频群延迟约 2.4 个原采样点（线性相位版本约 28 个）。
enum A1Oversampler4x {
    static let factor = 4
    static let tapsPerPhase = 56
    static let length = factor * tapsPerPhase

    /// 线性相位原型（直流增益 1）
    static let linearPhasePrototype: [Double] = {
        let n = length
        let c = Double(n - 1) / 2
        let fc = 0.5 / Double(factor)      // 截止 = 原奈奎斯特（相对过采样率）
        let beta = a1KaiserBeta(attenuationDb: 88)
        var h = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) - c
            h[i] = 2 * fc * a1Sinc(2 * fc * t) * a1Kaiser(t / (c + 0.5), beta: beta)
        }
        let s = h.reduce(0, +)
        return h.map { $0 / s }
    }()

    /// 最小相位原型（直流增益 1）
    static let prototype: [Double] = {
        let m = a1MinimumPhase(linearPhasePrototype)
        let s = m.reduce(0, +)
        return m.map { $0 / s }
    }()
}
