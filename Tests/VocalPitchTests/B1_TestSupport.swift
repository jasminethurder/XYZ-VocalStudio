import Foundation
import AVFoundation
import XCTest
import VocalPitch

/// B1 测试用的工具：合成信号、读真实素材、读 PitchNet 参考。全部放在命名空间里，避免和别人的测试重名。
enum B1Test {
    static let workDir = LocalTestAudio.workDir
    static let referencePath = LocalTestAudio.fixturesDir + "pitchnet-reference.json"
    /// 偏好参考参数（本机资料，不在仓库里；没有时相关测试跳过）
    static let paramsJSONPath = LocalTestAudio.repoRoot + "/docs/偏好参考-温润贴耳-参数.json"

    // MARK: - 真实素材

    static func readMono(_ path: String) -> (samples: [Float], sampleRate: Double)? {
        guard FileManager.default.fileExists(atPath: path),
              let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buf)) != nil,
              let data = buf.floatChannelData else { return nil }
        let ch = Int(buf.format.channelCount)
        let n = Int(buf.frameLength)
        var out = [Float](repeating: 0, count: n)
        let scale = 1 / Float(max(1, ch))
        for c in 0..<ch {
            let p = data[c]
            for i in 0..<n { out[i] += p[i] * scale }
        }
        return (out, file.processingFormat.sampleRate)
    }

    /// 读 work/ 下的素材，不存在就跳过测试
    static func requireMono(_ name: String) throws -> (samples: [Float], sampleRate: Double) {
        guard let r = readMono(workDir + name) else {
            throw XCTSkip("测试素材不存在：\(workDir + name)")
        }
        return r
    }

    struct RefNote: Decodable {
        let start: Double
        let end: Double
        let originalMidi: Double
        let finalMidi: Double
    }

    struct Reference: Decodable {
        let hopSeconds: Double
        let rawF0Hz: [Double]
        let notes: [RefNote]
    }

    static func requireReference() throws -> Reference {
        guard let data = FileManager.default.contents(atPath: referencePath) else {
            throw XCTSkip("PitchNet 参考文件不存在：\(referencePath)")
        }
        return try JSONDecoder().decode(Reference.self, from: data)
    }

    /// 之前人工标出的 23 处换气（起点秒、终点秒）
    static func requireBreathMarkers() throws -> [(Double, Double)] {
        guard let data = FileManager.default.contents(atPath: paramsJSONPath),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rec = obj["本次录音"] as? [String: Any],
              let marks = rec["仅本素材的时间标记"] as? [String: Any],
              let list = marks["前处理换气_衰减dB"] as? [[Double]] else {
            throw XCTSkip("参数 JSON 不存在或格式不对：\(paramsJSONPath)")
        }
        return list.compactMap { $0.count >= 2 ? ($0[0], $0[1]) : nil }
    }

    // MARK: - 合成信号

    /// 相位累加合成。sawtooth = true 时为带限锯齿（谐波到 0.45·fs 为止），否则为正弦。
    static func synth(duration: Double, sampleRate: Double, amplitude: Float = 0.3,
                      sawtooth: Bool, freq: (Double) -> Double) -> [Float] {
        let n = Int(duration * sampleRate)
        var out = [Float](repeating: 0, count: n)
        var phase = 0.0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let f = freq(t)
            if sawtooth {
                let h = max(1, Int(0.45 * sampleRate / f))
                // 用复数旋转递推 sin(kφ)，比逐个调用 sin 快
                let c = cos(phase), s = sin(phase)
                var ck = c, sk = s
                var acc = 0.0
                for k in 1...h {
                    acc += sk / Double(k)
                    let nc = ck * c - sk * s
                    sk = sk * c + ck * s
                    ck = nc
                }
                out[i] = amplitude * Float(acc * 0.55)
            } else {
                out[i] = amplitude * Float(sin(phase))
            }
            phase += 2 * Double.pi * f / sampleRate
            if phase > 2 * Double.pi { phase -= 2 * Double.pi }
        }
        return out
    }

    /// 可复现的白噪声（近似高斯），指定 RMS
    static func noise(count: Int, rms: Float, seed: UInt64 = 12345) -> [Float] {
        var state = seed &* 6364136223846793005 &+ 1442695040888963407
        func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            // 12 个均匀分布相加 ≈ 高斯，方差 1
            var s = 0.0
            for _ in 0..<12 { s += next() }
            out[i] = Float(s - 6) * rms
        }
        return out
    }

    static func rms(_ x: [Float]) -> Float {
        guard !x.isEmpty else { return 0 }
        var s = 0.0
        for v in x { s += Double(v) * Double(v) }
        return Float(sqrt(s / Double(x.count)))
    }

    /// 二阶 RBJ 滤波（测试里造带通噪声用）
    static func biquad(_ x: [Float], sampleRate: Double, type: String, freq: Double, q: Double) -> [Float] {
        let w0 = 2 * Double.pi * freq / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cw = cos(w0)
        var b0 = 0.0, b1 = 0.0, b2 = 0.0
        switch type {
        case "hp": b0 = (1 + cw) / 2; b1 = -(1 + cw); b2 = (1 + cw) / 2
        case "lp": b0 = (1 - cw) / 2; b1 = 1 - cw; b2 = (1 - cw) / 2
        default: b0 = alpha; b1 = 0; b2 = -alpha   // 带通（峰值增益 1）
        }
        let a0 = 1 + alpha, a1 = -2 * cw, a2 = 1 - alpha
        var y = [Float](repeating: 0, count: x.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in 0..<x.count {
            let xi = Double(x[i])
            let yi = (b0 * xi + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2) / a0
            x2 = x1; x1 = xi; y2 = y1; y1 = yi
            y[i] = Float(yi)
        }
        return y
    }

    static func cents(_ f: Double, _ ref: Double) -> Double { 1200 * log2(f / ref) }

    static func allFinite(_ x: [Float]) -> Bool { x.allSatisfy { $0.isFinite } }
}
