import Foundation
import Accelerate
import VocalDSP
import VocalPitch

/// 按录音匹配音色。
///
/// 内置预设的 EQ 是按一条校准录音（手机录音 + Demucs 分离的人声，原声偏暗）调出来的。换一条录音（换麦克风、
/// 换环境、换歌手）时，同样的 EQ 会得到不同的音色。这里先测出新录音的长期平均频谱（只统计在唱的部分），
/// 和校准录音比较，把差值（平滑、限幅后）折算到 EQ 各频段的增益上，让处理后的音色接近预设原本的效果。
public enum ToneMatch {
    /// 1/3 倍频程中心频率：80 Hz … 16 kHz，共 24 个
    public static let centers: [Double] = (0..<24).map { 80 * pow(2, Double($0) / 3) }

    /// 校准录音的长期平均谱（dB，以 400 Hz–4 kHz 各频带平均为 0）。由 `vocalcli tone` 对校准录音 Vocal.wav（本机素材，不在仓库里）测得。
    public static let calibrationLTAS: [Double] = [
        -7.63, -8.84, -1.10, 5.73, 14.47, 15.17, 4.15, 5.19, 9.92, 5.74, 7.27, -0.12,
        -2.31, -5.62, -6.74, -4.35, -3.27, -5.71, -8.29, -9.76, -11.10, -11.10, -11.53, -17.65,
    ]

    /// 测量一段人声的长期平均谱（1/3 倍频程，dB，以 400 Hz–4 kHz 平均为 0）。
    /// 只统计“在唱”的帧：帧电平不低于歌唱段平均电平 15 dB 以上。
    public static func ltas(_ samples: [Float], sampleRate: Double, activeRMSDb: Double? = nil) -> [Double] {
        let n = 4096, hop = 2048
        guard samples.count > n, sampleRate > 0 else { return Array(repeating: 0, count: centers.count) }
        let log2n = vDSP_Length(12)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return Array(repeating: 0, count: centers.count) }
        defer { vDSP_destroy_fftsetup(setup) }

        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))

        // 帧电平，用来挑选在唱的帧
        let frameCount = (samples.count - n) / hop + 1
        var frameDb = [Float](repeating: -120, count: frameCount)
        samples.withUnsafeBufferPointer { p in
            for f in 0..<frameCount {
                var ms: Float = 0
                vDSP_measqv(p.baseAddress! + f * hop, 1, &ms, vDSP_Length(n))
                frameDb[f] = 10 * log10f(max(ms, 1e-20))
            }
        }
        let reference: Float
        if let a = activeRMSDb, a > -100 {
            reference = Float(a)
        } else {
            // 取电平最高的 30% 帧的中位数作为“歌唱电平”
            let sorted = frameDb.sorted()
            reference = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.85))]
        }
        let gate = reference - 15

        var power = [Double](repeating: 0, count: n / 2)
        var used = 0
        var frame = [Float](repeating: 0, count: n)
        var real = [Float](repeating: 0, count: n / 2)
        var imag = [Float](repeating: 0, count: n / 2)
        var mag = [Float](repeating: 0, count: n / 2)
        samples.withUnsafeBufferPointer { p in
            for f in 0..<frameCount where frameDb[f] >= gate {
                vDSP_vmul(p.baseAddress! + f * hop, 1, window, 1, &frame, 1, vDSP_Length(n))
                real.withUnsafeMutableBufferPointer { rp in
                    imag.withUnsafeMutableBufferPointer { ip in
                        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        frame.withUnsafeBufferPointer { fp in
                            fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                                vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
                            }
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                        vDSP_zvmags(&split, 1, &mag, 1, vDSP_Length(n / 2))
                    }
                }
                for k in 1..<(n / 2) { power[k] += Double(mag[k]) }
                used += 1
            }
        }
        guard used > 0 else { return Array(repeating: 0, count: centers.count) }

        let binHz = sampleRate / Double(n)
        var levels = [Double](repeating: -120, count: centers.count)
        for (b, fc) in centers.enumerated() {
            let lo = fc / pow(2, 1.0 / 6), hi = min(fc * pow(2, 1.0 / 6), sampleRate * 0.49)
            guard hi > lo else { continue }
            let k0 = max(1, Int((lo / binHz).rounded(.up)))
            let k1 = min(n / 2 - 1, Int((hi / binHz).rounded(.down)))
            var s = 0.0
            if k1 >= k0 {
                for k in k0...k1 { s += power[k] }
            } else {
                s = power[max(1, min(n / 2 - 1, Int((fc / binHz).rounded())))]
            }
            levels[b] = 10 * log10(max(s, 1e-30))
        }
        // 以 400 Hz–4 kHz 为基准（避开基频所在的低频区，那里随歌曲音域变化很大）
        let refBands = centers.indices.filter { centers[$0] >= 390 && centers[$0] <= 4100 }
        let base = refBands.map { levels[$0] }.reduce(0, +) / Double(max(1, refBands.count))
        return levels.map { $0 - base }
    }

    /// 补偿比例：一般只补 80%（保守）
    static let compensationFactor: Double = 0.8
    /// 录音偏亮、需要把 4 kHz 以上往下收时只补 60%（P1）。
    /// 原因：齿音控制在 EQ 之前，录音偏亮时它已经多压了一些高频，EQ 再按全额往下收就“压了两遍”。
    /// 用真实录音模拟换麦克风（+4 dB/4 kHz 高架、−3 dB/200 Hz 低架）测得：8.5–15.4 kHz 相对 mellow-vox
    /// 不开匹配 +2.2 dB、按 80% 补 −1.57 dB、按 60% 补 −0.80 dB，各频段最大偏差从 1.57 dB 降到 0.80 dB；
    /// 偏暗（−4/+3）的录音需要往上补，齿音控制不会多压，仍按 80%（试过 60–70%，偏暗时最大偏差会从 0.81 dB 变大到 0.9–1.2 dB）。
    static let brightHighBandFactor: Double = 0.6
    static let highBandStartHz: Double = 4000

    /// 新录音相对校准录音需要的补偿（dB，每个 1/3 倍频程一个值）。平滑、限幅，只补 80%（保守）；
    /// 4 kHz 以上需要往下收时只补 60%（见 brightHighBandFactor）。
    public static func compensation(forLTAS newLTAS: [Double]) -> [Double] {
        guard newLTAS.count == centers.count else { return Array(repeating: 0, count: centers.count) }
        var d = zip(calibrationLTAS, newLTAS).map { $0 - $1 }
        // 三点平滑两遍
        for _ in 0..<2 {
            var s = d
            for i in d.indices {
                let a = d[max(0, i - 1)], b = d[i], c = d[min(d.count - 1, i + 1)]
                s[i] = 0.25 * a + 0.5 * b + 0.25 * c
            }
            d = s
        }
        return d.enumerated().map { i, v in
            let f = centers[i]
            // 低频主要由歌曲音域（基频）决定，不是麦克风音色，只做很小的修正
            let limit: Double = f < 300 ? 1.5 : (f < 1000 ? 3 : (f > 12000 ? 4 : 6))
            let k = (f >= highBandStartHz && v < 0) ? brightHighBandFactor : compensationFactor
            return max(-limit, min(limit, v * k))
        }
    }

    /// 直接从音频算补偿
    public static func compensation(for samples: [Float], sampleRate: Double, activeRMSDb: Double?) -> [Double] {
        compensation(forLTAS: ltas(samples, sampleRate: sampleRate, activeRMSDb: activeRMSDb))
    }

    /// 补偿是否基本为零（录音和校准录音相近）
    public static func isNegligible(_ compensation: [Double]) -> Bool {
        compensation.allSatisfy { abs($0) < 0.75 }
    }

    /// EQ 增益的上下限（与 EQ 界面一致）
    public static let gainLimitDb: Double = 18

    /// EQ 是否“全平”：所有启用的钟形/架形频段增益都是 0（例如“原声自然”）。
    /// 这种设置是有意保留录音本来的音色，音色匹配不改它（套预设、开关音色匹配、存为我的预设三处都走 adjustedEQ，行为一致）。
    public static func isFlat(_ eq: EQSettings) -> Bool {
        eq.bands.allSatisfy { b in
            !(b.enabled && (b.kind == .peak || b.kind == .lowShelf || b.kind == .highShelf)) || abs(b.gainDb) < 1e-9
        }
    }

    /// 把补偿曲线折算进 EQ：只改启用的钟形/架形频段的增益（频率、Q 不动），用带正则的最小二乘拟合，结果夹在 ±18 dB（EQ 的范围）。
    /// EQ 全平时原样返回（见 isFlat）。
    public static func adjustedEQ(_ eq: EQSettings, compensation: [Double], sampleRate: Double) -> EQSettings {
        guard compensation.count == centers.count, compensation.contains(where: { abs($0) > 0.05 }) else { return eq }
        guard !isFlat(eq) else { return eq }
        let eligible = eq.bands.indices.filter {
            let b = eq.bands[$0]
            return b.enabled && (b.kind == .peak || b.kind == .lowShelf || b.kind == .highShelf)
        }
        guard !eligible.isEmpty else { return eq }
        let freqs = centers.filter { $0 < sampleRate * 0.45 }
        let m = freqs.count
        let target = Array(compensation.prefix(m))
        let weights = freqs.map { ($0 >= 150 && $0 <= 12000) ? 1.0 : 0.5 }
        var result = eq

        // 两轮：每轮按当前增益处的局部斜率线性化
        for _ in 0..<2 {
            let current = result.responseDb(at: freqs, sampleRate: sampleRate)
            let base = eq.responseDb(at: freqs, sampleRate: sampleRate)
            let residual = (0..<m).map { target[$0] - (current[$0] - base[$0]) }
            // 每个频段增益 +1 dB 时的响应变化
            var cols: [[Double]] = []
            for k in eligible {
                var b = result.bands[k]
                let r0 = b.responseDb(at: freqs, sampleRate: sampleRate)
                b.gainDb += 1
                let r1 = b.responseDb(at: freqs, sampleRate: sampleRate)
                cols.append(zip(r1, r0).map { $0 - $1 })
            }
            let kCount = cols.count
            var ata = [[Double]](repeating: [Double](repeating: 0, count: kCount), count: kCount)
            var atb = [Double](repeating: 0, count: kCount)
            for i in 0..<kCount {
                for j in 0..<kCount {
                    var s = 0.0
                    for f in 0..<m { s += weights[f] * cols[i][f] * cols[j][f] }
                    ata[i][j] = s
                }
                var s = 0.0
                for f in 0..<m { s += weights[f] * cols[i][f] * residual[f] }
                atb[i] = s
            }
            let trace = (0..<kCount).map { ata[$0][$0] }.reduce(0, +)
            let lambda = 0.05 * trace / Double(max(1, kCount)) + 1e-6
            for i in 0..<kCount { ata[i][i] += lambda }
            guard let delta = solve(ata, atb) else { break }
            for (idx, k) in eligible.enumerated() {
                result.bands[k].gainDb = max(-gainLimitDb, min(gainLimitDb, result.bands[k].gainDb + delta[idx]))
            }
        }
        // 增益取 0.1 dB 精度，界面显示更整齐
        for k in eligible { result.bands[k].gainDb = (result.bands[k].gainDb * 10).rounded() / 10 }
        return result
    }

    /// 高斯消元（小矩阵）
    static func solve(_ a: [[Double]], _ b: [Double]) -> [Double]? {
        let n = b.count
        var m = a
        var v = b
        for c in 0..<n {
            var p = c
            for r in (c + 1)..<max(c + 1, n) where abs(m[r][c]) > abs(m[p][c]) { p = r }
            guard abs(m[p][c]) > 1e-12 else { return nil }
            if p != c { m.swapAt(p, c); v.swapAt(p, c) }
            for r in 0..<n where r != c {
                let f = m[r][c] / m[c][c]
                if f == 0 { continue }
                for k in c..<n { m[r][k] -= f * m[c][k] }
                v[r] -= f * v[c]
            }
        }
        return (0..<n).map { v[$0] / m[$0][$0] }
    }
}

/// 工程里记录的音色匹配状态
public struct ToneMatchState: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var compensationDb: [Double]     // 每个 ToneMatch.centers 一个值

    public init(enabled: Bool = true, compensationDb: [Double]) {
        self.enabled = enabled
        self.compensationDb = compensationDb
    }
}

public extension Project {
    /// 测量这条录音相对校准录音的音色差异，记进工程（保留原来的开关状态，默认开启）
    mutating func measureToneMatch(vocal: [Float], analysis: VocalAnalysis?) {
        let comp = ToneMatch.compensation(for: vocal, sampleRate: sampleRate, activeRMSDb: analysis?.activeRMSDb)
        toneMatch = ToneMatchState(enabled: toneMatch?.enabled ?? true, compensationDb: comp)
    }
}
