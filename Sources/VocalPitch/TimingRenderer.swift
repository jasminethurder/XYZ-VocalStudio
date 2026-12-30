import Accelerate
import Foundation

/// 在修音后的单声道人声上做 WSOLA。每个窗口按原采样率拷贝，靠相似波形的重叠拼接改变音长。
/// 合成窗的位置由目标时间决定，不累加前一窗的搜索误差。
public enum TimingRenderer {
    public static func render(_ input: [Float], sampleRate: Double, map: TimingMap) -> [Float] {
        guard !map.isIdentity, (8000...384000).contains(sampleRate) else { return input }
        let hop = Int((sampleRate * 0.016).rounded())
        let radius = Int((sampleRate * 0.008).rounded())
        guard input.count >= hop * 3 else { return input }
        let fade = (0..<hop).map { Float(0.5 - 0.5 * cos(Double.pi * Double($0) / Double(hop))) }
        var output = input
        input.withUnsafeBufferPointer { raw in
            let x = raw.baseAddress!
            let last = input.count - 2 * hop
            var previous = 0
            for pos in stride(from: hop, through: last, by: hop) {
                let center = Double(pos + hop) / sampleRate
                let delta = map.source(center) - center
                let predicted = min(last, max(0, pos + Int((delta * sampleRate).rounded())))
                let continuation = previous + hop
                if predicted == pos && continuation == pos {
                    previous = pos
                    continue
                }
                let next: Int
                if predicted == pos || pos + hop > last {
                    next = pos
                } else if continuation <= last && abs(predicted - continuation) <= 1 {
                    next = continuation
                } else {
                    next = bestOverlap(x, from: continuation, target: predicted, end: last, hop: hop, radius: radius)
                }
                for i in 0..<hop {
                    let a = x[continuation + i]
                    output[pos + i] = a + (x[next + i] - a) * fade[i]
                }
                previous = next
            }
        }
        return output
    }

    private static func bestOverlap(_ x: UnsafePointer<Float>, from: Int, target: Int, end: Int,
                                    hop: Int, radius: Int) -> Int {
        let first = max(0, target - radius), last = min(end, target + radius)
        let length = vDSP_Length(hop)
        var power: Float = 0
        vDSP_svesq(x + from, 1, &power, length)
        guard power > 1e-9 else { return target }
        var best = target
        var score: Float = -.infinity
        func test(_ i: Int) {
            var dot: Float = 0, energy: Float = 0
            vDSP_dotpr(x + from, 1, x + i, 1, &dot, length)
            vDSP_svesq(x + i, 1, &energy, length)
            // 对能量差异和离目标太远的位置轻微降权，避免周期信号把时间一直往前推。
            let distance = Float(abs(i - target)) / Float(radius)
            let quality = 2 * dot / (power + energy) - 0.09 * distance * distance
            if quality > score { score = quality; best = i }
        }
        let coarse = max(2, hop / 160)
        test(target)
        for i in stride(from: first, through: last, by: coarse) { test(i) }
        for i in max(first, best - coarse)...min(last, best + coarse) { test(i) }
        return best
    }
}
