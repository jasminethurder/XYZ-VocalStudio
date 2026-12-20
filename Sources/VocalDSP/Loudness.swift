import Foundation
import Accelerate

// 【A1 负责】ITU-R BS.1770-4 / EBU R128 响度测量。
// K 计权滤波器系数按采样率用公式推导（参考 libebur128，48 kHz 时与标准给出的系数一致）。
// 门限：绝对 -70 LUFS，相对 -10 LU；400 ms 块、75% 重叠。声道权重 L/R 都是 1.0；单声道按单声道计算。
// 校验：EBU Tech 3341 —— 1 kHz 正弦、每声道 -23 dBFS 的立体声应测得 -23.0 LUFS（±0.1）。

/// K 计权两级滤波器（预滤波高架 + RLB 高通）
enum A1KWeighting {
    static func coefficients(sampleRate: Double) -> (pre: BiquadCoefficients, rlb: BiquadCoefficients) {
        let fs = BiquadCoefficients.safeRate(sampleRate)
        // 第一级：高架
        var f0 = 1681.974450955533
        let G = 3.999843853973347
        var Q = 0.7071752369554196
        var K = tan(Double.pi * f0 / fs)
        let Vh = pow(10.0, G / 20.0)
        let Vb = pow(Vh, 0.4996667741545416)
        var a0 = 1.0 + K / Q + K * K
        let pre = BiquadCoefficients(b0: (Vh + Vb * K / Q + K * K) / a0,
                                     b1: 2.0 * (K * K - Vh) / a0,
                                     b2: (Vh - Vb * K / Q + K * K) / a0,
                                     a1: 2.0 * (K * K - 1.0) / a0,
                                     a2: (1.0 - K / Q + K * K) / a0)
        // 第二级：RLB 高通（分子按标准保持 1, -2, 1）
        f0 = 38.13547087602444
        Q = 0.5003270373238773
        K = tan(Double.pi * f0 / fs)
        a0 = 1.0 + K / Q + K * K
        let rlb = BiquadCoefficients(b0: 1, b1: -2, b2: 1,
                                     a1: 2.0 * (K * K - 1.0) / a0,
                                     a2: (1.0 - K / Q + K * K) / a0)
        return (pre, rlb)
    }

    /// 把一个声道 K 计权后按 segment 个样本一段累加平方和。includePartial 为 true 时最后不满一段的也算一段。
    static func segmentEnergies(_ x: [Float], count n: Int, segment: Int, sampleRate: Double, includePartial: Bool) -> [Double] {
        guard n > 0, segment > 0 else { return [] }
        let (pre, rlb) = coefficients(sampleRate: sampleRate)
        let full = n / segment
        let segCount = includePartial ? (n + segment - 1) / segment : full
        var out = [Double](repeating: 0, count: segCount)
        let pb0 = pre.b0, pb1 = pre.b1, pb2 = pre.b2, pa1 = pre.a1, pa2 = pre.a2
        let rb0 = rlb.b0, rb1 = rlb.b1, rb2 = rlb.b2, ra1 = rlb.a1, ra2 = rlb.a2
        var p1 = 0.0, p2 = 0.0, r1 = 0.0, r2 = 0.0
        x.withUnsafeBufferPointer { buf in
            for s in 0..<segCount {
                let start = s * segment
                let end = min(start + segment, n)
                var acc = 0.0
                for i in start..<end {
                    let v = Double(buf[i])
                    let y1 = pb0 * v + p1
                    p1 = pb1 * v - pa1 * y1 + p2
                    p2 = pb2 * v - pa2 * y1
                    let y2 = rb0 * y1 + r1
                    r1 = rb1 * y1 - ra1 * y2 + r2
                    r2 = rb2 * y1 - ra2 * y2
                    acc += y2 * y2
                }
                out[s] = acc
            }
        }
        return out
    }

    @inline(__always) static func lufs(meanSquare: Double) -> Double {
        guard meanSquare > 0, meanSquare.isFinite else { return -120 }
        return max(-120, -0.691 + 10 * log10(meanSquare))
    }
}

public enum LoudnessMeter {
    /// 综合响度（LUFS）。channels: 1 或 2 个声道（更多声道时每个声道权重 1）。无有效内容返回 -120
    public static func integratedLUFS(_ channels: [[Float]], sampleRate: Double) -> Double {
        let chans = channels.filter { !$0.isEmpty }
        guard !chans.isEmpty, chans.count == channels.count else { return -120 }
        let fs = BiquadCoefficients.safeRate(sampleRate)
        let n = chans.map(\.count).min() ?? 0
        let step = max(1, Int((0.1 * fs).rounded()))          // 100 ms（75% 重叠）
        let blockLen = Double(4 * step)                          // 400 ms
        var seg = [Double]()
        for ch in chans {
            let e = A1KWeighting.segmentEnergies(ch, count: n, segment: step, sampleRate: fs, includePartial: false)
            if seg.isEmpty { seg = e } else { for i in 0..<min(seg.count, e.count) { seg[i] += e[i] } }
        }
        let blocks = seg.count - 3
        guard blocks > 0 else { return -120 }
        var z = [Double](repeating: 0, count: blocks)
        for j in 0..<blocks {
            z[j] = (seg[j] + seg[j + 1] + seg[j + 2] + seg[j + 3]) / blockLen
        }
        // 绝对门限 -70 LUFS
        let absGate = pow(10.0, (-70.0 + 0.691) / 10.0)
        let gated1 = z.filter { $0 > absGate && $0.isFinite }
        guard !gated1.isEmpty else { return -120 }
        let mean1 = gated1.reduce(0, +) / Double(gated1.count)
        // 相对门限 -10 LU
        let relGate = mean1 * 0.1
        let gated2 = gated1.filter { $0 > relGate }
        guard !gated2.isEmpty else { return -120 }
        let mean2 = gated2.reduce(0, +) / Double(gated2.count)
        return A1KWeighting.lufs(meanSquare: mean2)
    }

    /// 真峰值（dBTP），4 倍过采样（与 Limiter 使用同一个插值滤波器）
    public static func truePeakDb(_ channels: [[Float]], sampleRate: Double) -> Double {
        let T = A1TruePeakFIR.tapsPerPhase
        let D = A1TruePeakFIR.delay
        var coefs = [Float]()
        for k in 0..<3 { coefs += A1TruePeakFIR.phases[k] }
        var peak: Float = 0
        for ch in channels where !ch.isEmpty {
            let n = ch.count
            var m: Float = 0
            vDSP_maxmgv(ch, 1, &m, vDSP_Length(n))
            if m > peak || !m.isFinite { peak = m.isFinite ? m : .infinity }
            // 前面补 T−1 个零，后面补 D+2 个零，使最后一个样本之后的样本间隔也被计算到
            var padded = [Float](repeating: 0, count: T - 1 + n + D + 2)
            padded.withUnsafeMutableBufferPointer { p in
                ch.withUnsafeBufferPointer { src in
                    (p.baseAddress! + (T - 1)).update(from: src.baseAddress!, count: n)
                }
            }
            let outLen = n + D + 2
            var tmp = [Float](repeating: 0, count: outLen)
            coefs.withUnsafeBufferPointer { c in
                for k in 0..<3 {
                    vDSP_conv(padded, 1, c.baseAddress! + k * T + (T - 1), -1, &tmp, 1, vDSP_Length(outLen), vDSP_Length(T))
                    var pm: Float = 0
                    vDSP_maxmgv(tmp, 1, &pm, vDSP_Length(outLen))
                    if pm > peak { peak = pm }
                }
            }
        }
        guard peak.isFinite else { return 120 }
        return peak > 0 ? max(-120, gainToDb(Double(peak))) : -120
    }

    /// 采样峰值（dBFS）
    public static func samplePeakDb(_ channels: [[Float]]) -> Double {
        var peak: Float = 0
        for ch in channels where !ch.isEmpty {
            var m: Float = 0
            vDSP_maxmgv(ch, 1, &m, vDSP_Length(ch.count))
            if m > peak { peak = m }
        }
        return peak > 0 ? max(-120, gainToDb(Double(peak))) : -120
    }

    /// 每 hopSeconds 一个点的短期响度（3 s 窗，以该点时刻为中心；两端窗口截断后按实际长度平均），画响度曲线用。
    /// 第 i 个点对应时刻 i·hopSeconds，点数 = ceil(时长 / hopSeconds)。不做门限。
    public static func shortTermCurve(_ channels: [[Float]], sampleRate: Double, hopSeconds: Double = 0.1) -> [Double] {
        let chans = channels.filter { !$0.isEmpty }
        guard !chans.isEmpty else { return [] }
        let fs = BiquadCoefficients.safeRate(sampleRate)
        let hop = (hopSeconds.isFinite && hopSeconds > 0) ? hopSeconds : 0.1
        let hopS = max(1, Int((hop * fs).rounded()))
        let n = chans.map(\.count).min() ?? 0
        guard n > 0 else { return [] }
        var seg = [Double]()
        for ch in chans {
            let e = A1KWeighting.segmentEnergies(ch, count: n, segment: hopS, sampleRate: fs, includePartial: true)
            if seg.isEmpty { seg = e } else { for i in 0..<min(seg.count, e.count) { seg[i] += e[i] } }
        }
        let segCount = seg.count
        // 前缀和（能量与样本数）
        var cumE = [Double](repeating: 0, count: segCount + 1)
        var cumN = [Double](repeating: 0, count: segCount + 1)
        for i in 0..<segCount {
            cumE[i + 1] = cumE[i] + seg[i]
            let len = min(hopS, n - i * hopS)
            cumN[i + 1] = cumN[i] + Double(len)
        }
        let half = max(1, Int((1.5 * fs / Double(hopS)).rounded()))
        var out = [Double](repeating: -120, count: segCount)
        for i in 0..<segCount {
            let a = max(0, i - half)
            let b = min(segCount, i + half)
            let samples = cumN[b] - cumN[a]
            guard samples > 0 else { continue }
            out[i] = A1KWeighting.lufs(meanSquare: (cumE[b] - cumE[a]) / samples)
        }
        return out
    }
}

/// 实时响度表（瞬时 400 ms / 短期 3 s），在音频线程里喂数据。
/// 以 100 ms 子块累计 K 计权能量，环形缓冲（预分配）保存最近 30 个子块。
public final class RealtimeLoudness {
    private let pre: BiquadCoefficients
    private let rlb: BiquadCoefficients
    private var lp1 = 0.0, lp2 = 0.0, lr1 = 0.0, lr2 = 0.0
    private var rp1 = 0.0, rp2 = 0.0, rr1 = 0.0, rr2 = 0.0
    private let subLen: Int
    private var subCount = 0
    private var subAcc = 0.0
    private let ringSize = 30
    private let ring: UnsafeMutablePointer<Double>
    private var ringPos = 0

    public init(sampleRate: Double) {
        let fs = BiquadCoefficients.safeRate(sampleRate)
        (pre, rlb) = A1KWeighting.coefficients(sampleRate: fs)
        subLen = max(1, Int((0.1 * fs).rounded()))
        ring = .allocate(capacity: 30)
        ring.initialize(repeating: 0, count: 30)
    }

    deinit { ring.deallocate() }

    public func reset() {
        lp1 = 0; lp2 = 0; lr1 = 0; lr2 = 0
        rp1 = 0; rp2 = 0; rr1 = 0; rr2 = 0
        subCount = 0
        subAcc = 0
        ring.update(repeating: 0, count: ringSize)
        ringPos = 0
        momentaryLUFS = -120
        shortTermLUFS = -120
    }

    public func process(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        let pb0 = pre.b0, pb1 = pre.b1, pb2 = pre.b2, pa1 = pre.a1, pa2 = pre.a2
        let rb0 = rlb.b0, rb1 = rlb.b1, rb2 = rlb.b2, ra1 = rlb.a1, ra2 = rlb.a2
        var i = 0
        while i < frameCount {
            let n = min(subLen - subCount, frameCount - i)
            var acc = subAcc
            var a1 = lp1, a2 = lp2, b1 = lr1, b2 = lr2
            var c1 = rp1, c2 = rp2, d1 = rr1, d2 = rr2
            for j in i..<(i + n) {
                let xl = Double(left[j])
                let yl = pb0 * xl + a1
                a1 = pb1 * xl - pa1 * yl + a2
                a2 = pb2 * xl - pa2 * yl
                let zl = rb0 * yl + b1
                b1 = rb1 * yl - ra1 * zl + b2
                b2 = rb2 * yl - ra2 * zl
                let xr = Double(right[j])
                let yr = pb0 * xr + c1
                c1 = pb1 * xr - pa1 * yr + c2
                c2 = pb2 * xr - pa2 * yr
                let zr = rb0 * yr + d1
                d1 = rb1 * yr - ra1 * zr + d2
                d2 = rb2 * yr - ra2 * zr
                acc += zl * zl + zr * zr
            }
            lp1 = a1; lp2 = a2; lr1 = b1; lr2 = b2
            rp1 = c1; rp2 = c2; rr1 = d1; rr2 = d2
            subAcc = acc
            subCount += n
            i += n
            if subCount >= subLen {
                pushSubBlock(subAcc.isFinite ? subAcc : 0)
                subAcc = 0
                subCount = 0
            }
        }
        if !(lp1.isFinite && lp2.isFinite && lr1.isFinite && lr2.isFinite &&
             rp1.isFinite && rp2.isFinite && rr1.isFinite && rr2.isFinite) {
            lp1 = 0; lp2 = 0; lr1 = 0; lr2 = 0
            rp1 = 0; rp2 = 0; rr1 = 0; rr2 = 0
        }
    }

    private func pushSubBlock(_ e: Double) {
        ring[ringPos] = e
        ringPos = (ringPos + 1) % ringSize
        var m = 0.0
        for k in 1...4 { m += ring[(ringPos - k + ringSize) % ringSize] }
        var s = 0.0
        for k in 0..<ringSize { s += ring[k] }
        momentaryLUFS = Float(A1KWeighting.lufs(meanSquare: m / Double(4 * subLen)))
        shortTermLUFS = Float(A1KWeighting.lufs(meanSquare: s / Double(ringSize * subLen)))
    }

    public private(set) var momentaryLUFS: Float = -120
    public private(set) var shortTermLUFS: Float = -120
}
