import Foundation
import Accelerate

// 【A1 负责】高质量离线重采样（加窗 sinc / Kaiser，多相实现），任意比例；阻带衰减 ≥ 90 dB，通带到 0.45·min(fs)。
//
// - 截止频率 0.475·min(fs)（通带 0.45、阻带从 0.5·min(fs) 起），Kaiser β 按 100 dB 设计，核半宽 72 个低采样率周期。
// - 输出长度 = round(n·target/source)，输出第 j 个样本对应输入时刻 j·source/target（无整体延迟，时间对齐）。
// - 两个采样率都是整数且化简后的相位数 ≤ 4096（常见的 44.1k/48k/96k/22.05k 等都满足）时，预计算每个相位的精确系数（每相单独归一化直流增益），
//   用 vDSP 点积；否则用 512 相/输入样本的系数表，相间线性插值。

public enum Resampler {
    private static let attenuationDb = 100.0
    private static let halfWidthLowRateSamples = 72.0
    private static let maxExactPhases = 4096
    private static let tablePhases = 512

    public static func resample(_ input: [Float], from sourceRate: Double, to targetRate: Double) -> [Float] {
        guard sourceRate.isFinite, targetRate.isFinite, sourceRate > 0, targetRate > 0 else { return input }
        if sourceRate == targetRate || input.isEmpty { return input }
        let n = input.count
        let outCount = Int((Double(n) * targetRate / sourceRate).rounded())
        guard outCount > 0 else { return [] }

        let minRate = min(sourceRate, targetRate)
        let nu = 0.475 * minRate / sourceRate                       // 截止频率（周期/输入样本）
        let halfWidth = halfWidthLowRateSamples * sourceRate / minRate // 核半宽（输入样本）
        let beta = a1KaiserBeta(attenuationDb: attenuationDb)
        let K = Int(halfWidth.rounded(.up)) + 1                      // 每个输出用 2K 个输入样本
        let taps = 2 * K

        @inline(__always) func kernel(_ tau: Double) -> Double {
            if abs(tau) >= halfWidth { return 0 }
            return 2 * nu * a1Sinc(2 * nu * tau) * a1Kaiser(tau / halfWidth, beta: beta)
        }

        // 两端补零：xp[k + K] = x[k]
        var xp = [Float](repeating: 0, count: n + 2 * K + 2)
        xp.withUnsafeMutableBufferPointer { p in
            input.withUnsafeBufferPointer { src in
                (p.baseAddress! + K).update(from: src.baseAddress!, count: n)
            }
        }
        var out = [Float](repeating: 0, count: outCount)

        // 有理数比例：精确多相
        if let (up, down) = rationalRatio(sourceRate, targetRate), up <= maxExactPhases {
            // 输出 j 的输入时刻 t = j·down/up：n0 = ⌊t⌋，相位 φ = (j·down) mod up
            var bank = [Float](repeating: 0, count: up * taps)
            for phi in 0..<up {
                let frac = Double(phi) / Double(up)
                var sum = 0.0
                var coefs = [Double](repeating: 0, count: taps)
                for m in 0..<taps {
                    // 第 m 个系数乘输入样本 k = n0 − K + 1 + m，τ = t − k = frac + K − 1 − m
                    let v = kernel(frac + Double(K - 1 - m))
                    coefs[m] = v
                    sum += v
                }
                let inv = sum != 0 ? 1 / sum : 1
                for m in 0..<taps { bank[phi * taps + m] = Float(coefs[m] * inv) }
            }
            xp.withUnsafeBufferPointer { xb in
                bank.withUnsafeBufferPointer { bb in
                    out.withUnsafeMutableBufferPointer { ob in
                        let xBase = xb.baseAddress!
                        let bBase = bb.baseAddress!
                        for j in 0..<outCount {
                            let pos = j * down
                            let n0 = pos / up
                            let phi = pos - n0 * up
                            // 输入 k = n0 − K + 1 + m 在 xp 中的位置是 n0 + 1 + m
                            var acc: Float = 0
                            vDSP_dotpr(xBase + (n0 + 1), 1, bBase + phi * taps, 1, &acc, vDSP_Length(taps))
                            ob[j] = acc
                        }
                    }
                }
            }
            return out
        }

        // 一般比例：系数表 + 相间线性插值
        let P = tablePhases
        let tableLen = Int((halfWidth * Double(P)).rounded(.up)) + 2
        var table = [Double](repeating: 0, count: tableLen + 1)
        for i in 0...tableLen { table[i] = kernel(Double(i) / Double(P)) }
        let step = sourceRate / targetRate
        xp.withUnsafeBufferPointer { xb in
            table.withUnsafeBufferPointer { tb in
                out.withUnsafeMutableBufferPointer { ob in
                    for j in 0..<outCount {
                        let t = Double(j) * step
                        let n0 = Int(t.rounded(.down))
                        let frac = t - Double(n0)
                        var acc = 0.0
                        var wsum = 0.0
                        let base = n0 + 1
                        for m in 0..<taps {
                            let tau = abs(frac + Double(K - 1 - m)) * Double(P)
                            let i0 = Int(tau)
                            if i0 >= tableLen { continue }
                            let f = tau - Double(i0)
                            let w = tb[i0] + (tb[i0 + 1] - tb[i0]) * f
                            wsum += w
                            let idx = base + m
                            if idx >= 0 && idx < xb.count { acc += w * Double(xb[idx]) }
                        }
                        ob[j] = Float(wsum != 0 ? acc / wsum : acc)
                    }
                }
            }
        }
        return out
    }

    /// 两个整数采样率化简后的 (up, down)：输出/输入 = up/down
    private static func rationalRatio(_ source: Double, _ target: Double) -> (Int, Int)? {
        guard source == source.rounded(), target == target.rounded(),
              source < 1e7, target < 1e7 else { return nil }
        let s = Int(source), t = Int(target)
        var a = s, b = t
        while b != 0 { (a, b) = (b, a % b) }
        let g = max(a, 1)
        return (t / g, s / g)
    }
}
