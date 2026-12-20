import Foundation
import Accelerate
import os

// 【A1 负责】给界面画实时频谱用。音频线程调用 push()（用 tryLock，拿不到锁就丢弃这一块，绝不阻塞），
// 界面线程调用 spectrum() 取对数频率轴上的 dB 值（Hann 窗 FFT，用 Accelerate/vDSP）。
//
// 对数频率轴采样：每个输出点覆盖相邻点几何中点之间的频带，取以下三者的最大值：
//   1) 该点频率处在相邻频点间按 dB 线性插值的值（频点比输出点稀疏的低频段主要靠它，曲线连续）；
//   2) 频带内最大频点的功率（正弦不管落在哪个频带都读数准确）；
//   3) 频带内总功率 ÷ Hann 窗等效噪声带宽（1.5 个频点）——相当于分数倍频程实时分析仪（RTA），
//      高频段每个点覆盖很多频点，噪声读数是许多频点的和，起伏小，曲线平滑不出现锯齿；
//      正弦的主瓣功率之和 ÷ 1.5 正好等于正弦功率，没有扇贝损失。
// 幅度定标：满幅正弦（峰值 1.0）≈ 0 dB。

public final class SpectrumAnalyzer: @unchecked Sendable {
    private struct RingState {
        var writeIndex = 0
        var filled = 0
    }

    private let size: Int
    private let ring: UnsafeMutablePointer<Float>
    private let lock = OSAllocatedUnfairLock(initialState: RingState())
    private let dftSetup: vDSP_DFT_Setup?
    private let window: [Float]
    private let ampScale: Float
    private let enbw: Float

    public init(fftSize: Int = 8192) {
        // 取 2 的幂，范围 256...65536
        var n = 256
        while n < min(max(fftSize, 256), 65536) { n <<= 1 }
        size = n
        ring = .allocate(capacity: n)
        ring.initialize(repeating: 0, count: n)
        dftSetup = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(n), .FORWARD)
        var w = [Float](repeating: 0, count: n)
        vDSP_hann_window(&w, vDSP_Length(n), Int32(vDSP_HANN_DENORM))
        window = w
        let sum = w.reduce(0, +)
        // vDSP 实数 DFT 输出是数学 DFT 的 2 倍；单边幅度谱 = 2|X|/Σw
        ampScale = sum > 0 ? 1 / sum : 0
        let sumSq = w.reduce(0) { $0 + $1 * $1 }
        enbw = sum > 0 ? Float(n) * sumSq / (sum * sum) : 1.5
    }

    deinit {
        if let s = dftSetup { vDSP_DFT_DestroySetup(s) }
        ring.deallocate()
    }

    /// 音频线程调用：拿不到锁就丢弃这一块
    public func push(_ samples: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        let n = size
        let buf = ring
        _ = lock.withLockIfAvailableUnchecked { st -> Bool in
            var src = samples
            var remaining = count
            if remaining > n {
                src += remaining - n
                remaining = n
            }
            var w = st.writeIndex
            while remaining > 0 {
                let m = min(remaining, n - w)
                (buf + w).update(from: src, count: m)
                w += m
                if w == n { w = 0 }
                src += m
                remaining -= m
            }
            st.writeIndex = w
            st.filled = min(n, st.filled + count)
            return true
        }
    }

    public func clear() {
        let n = size
        let buf = ring
        lock.withLockUnchecked { st in
            buf.update(repeating: 0, count: n)
            st.writeIndex = 0
            st.filled = 0
        }
    }

    /// 返回 pointCount 个点，频率从 minHz 到 maxHz 按对数均匀分布；值为 dB（约 -120...0，满幅正弦 ≈ 0 dB）
    public func spectrum(sampleRate: Double, pointCount: Int, minHz: Double = 20, maxHz: Double = 20000) -> [Float] {
        guard pointCount > 0 else { return [] }
        let floorDb: Float = -120
        guard let setup = dftSetup, sampleRate.isFinite, sampleRate > 0 else {
            return [Float](repeating: floorDb, count: pointCount)
        }
        let n = size
        let half = n / 2

        // 1. 取最近 n 个样本（按时间顺序）
        var frame = [Float](repeating: 0, count: n)
        let buf = ring
        let filled: Int = frame.withUnsafeMutableBufferPointer { dst in
            lock.withLockUnchecked { st -> Int in
                let w = st.writeIndex
                // 最旧的样本在 w 处
                (dst.baseAddress!).update(from: buf + w, count: n - w)
                (dst.baseAddress! + (n - w)).update(from: buf, count: w)
                return st.filled
            }
        }
        if filled == 0 { return [Float](repeating: floorDb, count: pointCount) }

        // 2. 加窗 + 实数 DFT
        var evens = [Float](repeating: 0, count: half)
        var odds = [Float](repeating: 0, count: half)
        for i in 0..<half {
            evens[i] = frame[2 * i] * window[2 * i]
            odds[i] = frame[2 * i + 1] * window[2 * i + 1]
        }
        var outR = [Float](repeating: 0, count: half)
        var outI = [Float](repeating: 0, count: half)
        vDSP_DFT_Execute(setup, evens, odds, &outR, &outI)

        // 3. 功率谱（幅度平方，满幅正弦 = 1）
        var power = [Float](repeating: 0, count: half + 1)
        let s = ampScale
        power[0] = (outR[0] * s * 0.5) * (outR[0] * s * 0.5)
        power[half] = (outI[0] * s * 0.5) * (outI[0] * s * 0.5)
        for k in 1..<half {
            let re = outR[k] * s
            let im = outI[k] * s
            power[k] = re * re + im * im
        }
        let powDb: [Float] = power.map { 10 * log10f(max($0, 1e-14)) }

        // 4. 对数频率轴
        let binHz = sampleRate / Double(n)
        let lo = max(minHz.isFinite ? minHz : 20, 1e-3)
        let hi = max(maxHz.isFinite ? maxHz : 20000, lo * 1.0001)
        var result = [Float](repeating: floorDb, count: pointCount)
        let ratio = pointCount > 1 ? pow(hi / lo, 1 / Double(pointCount - 1)) : 1
        let edge = ratio.squareRoot()
        for i in 0..<pointCount {
            let f = pointCount > 1 ? lo * pow(ratio, Double(i)) : lo
            // 该点频率处在频点间按 dB 线性插值
            let pos = min(max(f / binHz, 0), Double(half))
            let k0 = min(Int(pos), half - 1)
            let frac = Float(pos - Double(k0))
            var v = powDb[k0] + (powDb[k0 + 1] - powDb[k0]) * frac
            // 频带内：最大频点 与 总功率/等效噪声带宽（边缘频点按与频带重叠的比例计入，频带宽度连续变化，不出现锯齿）
            if pointCount > 1 {
                let a = f / edge / binHz          // 频带下沿（以频点为单位）
                let b = f * edge / binHz          // 频带上沿
                let kFirst = max(0, Int((a - 0.5).rounded(.up)))
                let kLast = min(half, Int((b + 0.5).rounded(.down)))
                if kLast >= kFirst {
                    var mx: Float = 0
                    var sum: Float = 0
                    for k in kFirst...kLast {
                        let kd = Double(k)
                        let overlap = min(b, kd + 0.5) - max(a, kd - 0.5)
                        if overlap <= 0 { continue }
                        let pk = power[k]
                        sum += pk * Float(min(overlap, 1))
                        if kd >= a && kd < b && pk > mx { mx = pk }
                    }
                    let band = max(mx, sum / enbw)
                    let bandDb = 10 * log10f(max(band, 1e-14))
                    if bandDb > v { v = bandDb }
                }
            }
            result[i] = max(floorDb, min(v, 20))
        }
        return result
    }
}
