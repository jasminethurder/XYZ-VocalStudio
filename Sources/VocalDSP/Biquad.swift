import Foundation

// 【A1 负责】双二阶滤波器（RBJ Audio EQ Cookbook），转置直接 II 型，状态用 Double。
// 频率一律夹在 (1 Hz, 0.49·fs)，Q 夹在 [0.025, 100]，增益夹在 ±60 dB；非有限值会被替换成安全的默认值。

public struct BiquadCoefficients: Equatable, Sendable {
    public var b0: Double, b1: Double, b2: Double, a1: Double, a2: Double   // a0 已归一化为 1

    public init(b0: Double = 1, b1: Double = 0, b2: Double = 0, a1: Double = 0, a2: Double = 0) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
    }

    public static let identity = BiquadCoefficients()

    // MARK: 公共预处理

    @inline(__always) static func safeRate(_ sampleRate: Double) -> Double {
        (sampleRate.isFinite && sampleRate > 0) ? sampleRate : 44100
    }

    /// 返回 (cos ω0, sin ω0, α = sin ω0 / 2Q)
    @inline(__always) static func prepare(_ frequency: Double, _ q: Double, _ sampleRate: Double) -> (cosw: Double, sinw: Double, alpha: Double) {
        let fs = safeRate(sampleRate)
        let f = min(max(frequency.isFinite ? frequency : 1000, 1.0), 0.49 * fs)
        let qq = min(max(q.isFinite ? q : 0.7071067811865476, 0.025), 100)
        let w0 = 2 * Double.pi * f / fs
        let s = sin(w0)
        return (cos(w0), s, s / (2 * qq))
    }

    @inline(__always) static func safeGain(_ g: Double) -> Double {
        g.isFinite ? min(max(g, -60), 60) : 0
    }

    @inline(__always) static func normalized(_ b0: Double, _ b1: Double, _ b2: Double,
                                             _ a0: Double, _ a1: Double, _ a2: Double) -> BiquadCoefficients {
        let inv = 1 / a0
        return BiquadCoefficients(b0: b0 * inv, b1: b1 * inv, b2: b2 * inv, a1: a1 * inv, a2: a2 * inv)
    }

    // MARK: RBJ 公式

    public static func lowPass(frequency: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        let (c, _, alpha) = prepare(frequency, q, sampleRate)
        let b = (1 - c) / 2
        return normalized(b, 1 - c, b, 1 + alpha, -2 * c, 1 - alpha)
    }

    public static func highPass(frequency: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        let (c, _, alpha) = prepare(frequency, q, sampleRate)
        let b = (1 + c) / 2
        return normalized(b, -(1 + c), b, 1 + alpha, -2 * c, 1 - alpha)
    }

    /// 带通，中心频率处 0 dB
    public static func bandPass(frequency: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        let (c, _, alpha) = prepare(frequency, q, sampleRate)
        return normalized(alpha, 0, -alpha, 1 + alpha, -2 * c, 1 - alpha)
    }

    public static func peak(frequency: Double, q: Double, gainDb: Double, sampleRate: Double) -> BiquadCoefficients {
        let (c, _, alpha) = prepare(frequency, q, sampleRate)
        let A = pow(10, safeGain(gainDb) / 40)
        return normalized(1 + alpha * A, -2 * c, 1 - alpha * A, 1 + alpha / A, -2 * c, 1 - alpha / A)
    }

    public static func lowShelf(frequency: Double, q: Double, gainDb: Double, sampleRate: Double) -> BiquadCoefficients {
        let (c, _, alpha) = prepare(frequency, q, sampleRate)
        let A = pow(10, safeGain(gainDb) / 40)
        let sq = 2 * A.squareRoot() * alpha
        return normalized(A * ((A + 1) - (A - 1) * c + sq),
                          2 * A * ((A - 1) - (A + 1) * c),
                          A * ((A + 1) - (A - 1) * c - sq),
                          (A + 1) + (A - 1) * c + sq,
                          -2 * ((A - 1) + (A + 1) * c),
                          (A + 1) + (A - 1) * c - sq)
    }

    public static func highShelf(frequency: Double, q: Double, gainDb: Double, sampleRate: Double) -> BiquadCoefficients {
        let (c, _, alpha) = prepare(frequency, q, sampleRate)
        let A = pow(10, safeGain(gainDb) / 40)
        let sq = 2 * A.squareRoot() * alpha
        return normalized(A * ((A + 1) + (A - 1) * c + sq),
                          -2 * A * ((A - 1) + (A + 1) * c),
                          A * ((A + 1) + (A - 1) * c - sq),
                          (A + 1) - (A - 1) * c + sq,
                          2 * ((A - 1) - (A + 1) * c),
                          (A + 1) - (A - 1) * c - sq)
    }

    public static func allPass(frequency: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        let (c, _, alpha) = prepare(frequency, q, sampleRate)
        return normalized(1 - alpha, -2 * c, 1 + alpha, 1 + alpha, -2 * c, 1 - alpha)
    }

    /// 该滤波器在 frequency 处的幅度响应（dB）。
    /// 用 φ = sin²(ω/2) 的形式计算 |H|²，低频处数值精确（RBJ Cookbook 推荐写法）。
    public func magnitudeDb(at frequency: Double, sampleRate: Double) -> Double {
        let fs = BiquadCoefficients.safeRate(sampleRate)
        let f = min(max(frequency.isFinite ? frequency : 0, 0), 0.5 * fs)
        let s = sin(Double.pi * f / fs)
        let phi = s * s
        let bs = b0 + b1 + b2
        let num = bs * bs - 4 * phi * (b0 * b1 + 4 * b0 * b2 + b1 * b2) + 16 * b0 * b2 * phi * phi
        let as_ = 1 + a1 + a2
        let den = as_ * as_ - 4 * phi * (a1 + 4 * a2 + a1 * a2) + 16 * a2 * phi * phi
        return 10 * log10(max(num, 1e-30)) - 10 * log10(max(den, 1e-30))
    }
}

public final class BiquadFilter {
    public private(set) var coefficients: BiquadCoefficients = .identity
    private var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    private var z1 = 0.0, z2 = 0.0

    public init(_ c: BiquadCoefficients = .identity) { setCoefficients(c) }

    /// 更换系数（保留状态，避免爆音）
    public func setCoefficients(_ c: BiquadCoefficients) {
        coefficients = c
        b0 = c.b0; b1 = c.b1; b2 = c.b2; a1 = c.a1; a2 = c.a2
    }

    public func reset() { z1 = 0; z2 = 0 }

    @inline(__always) public func processSample(_ x: Float) -> Float {
        let xd = Double(x)
        let y = b0 * xd + z1
        z1 = b1 * xd - a1 * y + z2
        z2 = b2 * xd - a2 * y
        return Float(y)
    }

    public func process(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        process(input: UnsafePointer(buffer), output: buffer, frameCount: frameCount)
    }

    /// 非原地版本（input 与 output 相同也可以）
    public func process(input: UnsafePointer<Float>, output: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        var s1 = z1, s2 = z2
        let c0 = b0, c1 = b1, c2 = b2, e1 = a1, e2 = a2
        for i in 0..<frameCount {
            let x = Double(input[i])
            let y = c0 * x + s1
            s1 = c1 * x - e1 * y + s2
            s2 = c2 * x - e2 * y
            output[i] = Float(y)
        }
        // 冲掉非规格化数和异常值
        if abs(s1) < 1e-30 { s1 = 0 }
        if abs(s2) < 1e-30 { s2 = 0 }
        if !s1.isFinite || !s2.isFinite { s1 = 0; s2 = 0 }
        z1 = s1; z2 = s2
    }
}
