import XCTest
import AVFoundation
@testable import VocalDSP

// A1 测试用的小工具（信号生成、测量、读真实素材）

enum A1T {
    static let workDir = LocalTestAudio.workDir
    static let scratchDir = LocalTestAudio.scratchDir + "a1/"

    static func sine(freq: Double, amp: Double, seconds: Double, sampleRate: Double, phase: Double = 0) -> [Float] {
        let n = Int(seconds * sampleRate)
        return (0..<n).map { Float(amp * sin(2 * Double.pi * freq * Double($0) / sampleRate + phase)) }
    }

    /// 两端加升余弦淡入淡出（避免信号突然开始/结束带来的样本间过冲）
    static func faded(_ x: [Float], samples: Int) -> [Float] {
        var y = x
        let m = min(samples, x.count / 2)
        guard m > 0 else { return y }
        for i in 0..<m {
            let w = Float(0.5 - 0.5 * cos(Double.pi * Double(i) / Double(m)))
            y[i] *= w
            y[x.count - 1 - i] *= w
        }
        return y
    }

    /// 确定性白噪声（均匀分布，峰值 amp）
    static func noise(count: Int, amp: Float, seed: UInt64 = 12345) -> [Float] {
        var s = seed
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            let u = Float(Double(s >> 11) / Double(1 << 53))
            out[i] = (u * 2 - 1) * amp
        }
        return out
    }

    static func rms(_ x: ArraySlice<Float>) -> Double {
        guard !x.isEmpty else { return 0 }
        var s = 0.0
        for v in x { s += Double(v) * Double(v) }
        return (s / Double(x.count)).squareRoot()
    }

    static func peak(_ x: ArraySlice<Float>) -> Float {
        x.reduce(0) { max($0, abs($1)) }
    }

    static func db(_ v: Double) -> Double { 20 * log10(max(v, 1e-30)) }

    /// 用最小二乘拟合 x ≈ a·sin + b·cos，返回某频率分量的幅度
    static func toneAmplitude(_ x: ArraySlice<Float>, freq: Double, sampleRate: Double) -> Double {
        var ss = 0.0, sc = 0.0, cc = 0.0, xs = 0.0, xc = 0.0
        let start = x.startIndex
        for i in x.indices {
            let t = 2 * Double.pi * freq * Double(i - start) / sampleRate
            let s = sin(t), c = cos(t)
            let v = Double(x[i])
            ss += s * s; sc += s * c; cc += c * c
            xs += v * s; xc += v * c
        }
        let det = ss * cc - sc * sc
        guard abs(det) > 1e-12 else { return 0 }
        let a = (xs * cc - xc * sc) / det
        let b = (xc * ss - xs * sc) / det
        return (a * a + b * b).squareRoot()
    }

    static func allFinite(_ x: [Float]) -> Bool { x.allSatisfy { $0.isFinite } }

    /// 用 4 阶巴特沃斯高通（cutoff）滤出“咔哒”类高频瞬态，返回 range 内的最大绝对值
    static func highFrequencyResidual(_ x: [Float], cutoff: Double, sampleRate: Double, range: Range<Int>) -> Float {
        let f1 = BiquadFilter(.highPass(frequency: cutoff, q: 0.5411961, sampleRate: sampleRate))
        let f2 = BiquadFilter(.highPass(frequency: cutoff, q: 1.3065630, sampleRate: sampleRate))
        var y = x
        y.withUnsafeMutableBufferPointer { p in
            f1.process(p.baseAddress!, frameCount: p.count)
            f2.process(p.baseAddress!, frameCount: p.count)
        }
        return peak(y[range])
    }

    /// 按块处理（模拟音频线程）
    static func processInBlocks(_ x: inout [Float], block: Int, _ body: (UnsafeMutablePointer<Float>, Int, Int) -> Void) {
        x.withUnsafeMutableBufferPointer { p in
            var off = 0
            while off < p.count {
                let n = min(block, p.count - off)
                body(p.baseAddress! + off, n, off)
                off += n
            }
        }
    }

    /// 读 WAV（全部声道，Float）。文件不存在时返回 nil
    static func readWav(_ name: String) throws -> (channels: [[Float]], sampleRate: Double)? {
        let path = name.hasPrefix("/") ? name : workDir + name
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(file.length)
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else { return nil }
        try file.read(into: buf)
        let n = Int(buf.frameLength)
        var chans: [[Float]] = []
        for c in 0..<Int(buf.format.channelCount) {
            chans.append(Array(UnsafeBufferPointer(start: buf.floatChannelData![c], count: n)))
        }
        return (chans, file.processingFormat.sampleRate)
    }

    static func requireWav(_ name: String) throws -> (channels: [[Float]], sampleRate: Double) {
        guard let w = try readWav(name) else { throw XCTSkip("测试素材不存在：\(name)") }
        return w
    }

    static func writeWav(_ channels: [[Float]], sampleRate: Double, name: String) {
        try? FileManager.default.createDirectory(atPath: scratchDir, withIntermediateDirectories: true)
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels.count)),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(channels[0].count)) else { return }
        buf.frameLength = AVAudioFrameCount(channels[0].count)
        for c in 0..<channels.count {
            channels[c].withUnsafeBufferPointer { src in
                buf.floatChannelData![c].update(from: src.baseAddress!, count: channels[c].count)
            }
        }
        if let f = try? AVAudioFile(forWriting: URL(fileURLWithPath: scratchDir + name), settings: fmt.settings) {
            try? f.write(from: buf)
        }
    }

    static func time(_ body: () -> Void) -> Double {
        let t0 = CFAbsoluteTimeGetCurrent()
        body()
        return CFAbsoluteTimeGetCurrent() - t0
    }
}
