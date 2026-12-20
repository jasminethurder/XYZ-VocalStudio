import Foundation
import XCTest
import AVFoundation
import VocalDSP

/// A2 测试用的小工具（不依赖 VocalDSP 里的滤波器，自己实现，避免被测对象和测量工具耦合）
enum A2T {
    /// 可复现的白噪声（均匀分布，-amp...amp）
    static func noise(_ count: Int, amp: Float = 0.5, seed: UInt64 = 12345) -> [Float] {
        var s = seed
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            let u = Float(Double(s >> 11) / Double(1 << 53))
            out[i] = (u * 2 - 1) * amp
        }
        return out
    }

    static func sine(_ count: Int, freq: Double, amp: Float, sampleRate: Double = 44100) -> [Float] {
        (0..<count).map { amp * Float(sin(2 * Double.pi * freq * Double($0) / sampleRate)) }
    }

    static func rms(_ x: ArraySlice<Float>) -> Double {
        guard !x.isEmpty else { return 0 }
        var s = 0.0
        for v in x { s += Double(v) * Double(v) }
        return sqrt(s / Double(x.count))
    }

    static func rms(_ x: [Float]) -> Double { rms(x[...]) }

    static func peak(_ x: ArraySlice<Float>) -> Float { x.reduce(0) { max($0, abs($1)) } }

    static func allFinite(_ x: [Float]) -> Bool { x.allSatisfy { $0.isFinite } }

    static func correlation(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>) -> Double {
        let n = min(a.count, b.count)
        var sa = 0.0, sb = 0.0, sab = 0.0, saa = 0.0, sbb = 0.0
        var ia = a.startIndex, ib = b.startIndex
        for _ in 0..<n {
            let x = Double(a[ia]), y = Double(b[ib])
            sa += x; sb += y; sab += x * y; saa += x * x; sbb += y * y
            ia += 1; ib += 1
        }
        let dn = Double(n)
        let cov = sab / dn - sa / dn * sb / dn
        let va = saa / dn - sa / dn * sa / dn
        let vb = sbb / dn - sb / dn * sb / dn
        return cov / sqrt(max(va * vb, 1e-30))
    }

    /// 简单的 RBJ 双二阶（测试测量用）
    struct Biquad {
        var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
        var z1 = 0.0, z2 = 0.0
        mutating func run(_ x: [Float]) -> [Float] {
            var y = [Float](repeating: 0, count: x.count)
            for i in 0..<x.count {
                let xi = Double(x[i])
                let yi = b0 * xi + z1
                z1 = b1 * xi - a1 * yi + z2
                z2 = b2 * xi - a2 * yi
                y[i] = Float(yi)
            }
            return y
        }
        static func make(_ kind: String, f: Double, q: Double, fs: Double) -> Biquad {
            let w = 2 * Double.pi * f / fs, c = cos(w), al = sin(w) / (2 * q)
            var nb0 = 0.0, nb1 = 0.0, nb2 = 0.0
            switch kind {
            case "lp": nb0 = (1 - c) / 2; nb1 = 1 - c; nb2 = (1 - c) / 2
            case "hp": nb0 = (1 + c) / 2; nb1 = -(1 + c); nb2 = (1 + c) / 2
            default: nb0 = al; nb1 = 0; nb2 = -al   // bp
            }
            let a0 = 1 + al
            return Biquad(b0: nb0 / a0, b1: nb1 / a0, b2: nb2 / a0, a1: -2 * c / a0, a2: (1 - al) / a0)
        }
    }

    /// 4 阶高通（两级），检测“咔哒”类宽带瞬态用
    static func highPass4(_ x: [Float], f: Double, fs: Double = 44100) -> [Float] {
        var a = Biquad.make("hp", f: f, q: 0.5412, fs: fs)
        var b = Biquad.make("hp", f: f, q: 1.3066, fs: fs)
        return b.run(a.run(x))
    }

    /// 倍频程带通（两级二阶带通）
    static func octaveBand(_ x: [Float], center: Double, fs: Double = 44100) -> [Float] {
        var a = Biquad.make("bp", f: center, q: 1.41, fs: fs)
        var b = Biquad.make("bp", f: center, q: 1.41, fs: fs)
        return b.run(a.run(x))
    }

    /// Schroeder 反向积分求 RT60：在 EDC 的 [from, to] dB 区间做线性拟合并外推到 -60 dB
    static func rt60(_ channels: [[Float]], sampleRate: Double, from: Double = -5, to: Double = -35) -> Double {
        let n = channels[0].count
        var e = [Double](repeating: 0, count: n)
        for ch in channels { for i in 0..<n { e[i] += Double(ch[i]) * Double(ch[i]) } }
        var edc = [Double](repeating: 0, count: n)
        var acc = 0.0
        for i in stride(from: n - 1, through: 0, by: -1) { acc += e[i]; edc[i] = acc }
        let total = edc[0]
        var xs = [Double](), ys = [Double]()
        for i in 0..<n {
            let db = 10 * log10(max(edc[i] / total, 1e-30))
            if db <= from && db >= to {
                xs.append(Double(i) / sampleRate)
                ys.append(db)
            }
            if db < to { break }
        }
        guard xs.count > 10 else { return 0 }
        let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
        var sxy = 0.0, sxx = 0.0
        for i in 0..<xs.count { sxy += (xs[i] - mx) * (ys[i] - my); sxx += (xs[i] - mx) * (xs[i] - mx) }
        let slope = sxy / sxx
        return -60 / slope
    }

    /// 用混响处理一段信号（按 block 分块）
    static func runReverb(_ r: Reverb, _ x: [Float], block: Int = 512) -> ([Float], [Float]) {
        var l = [Float](repeating: 0, count: x.count), rr = [Float](repeating: 0, count: x.count)
        x.withUnsafeBufferPointer { xp in
            l.withUnsafeMutableBufferPointer { lp in
                rr.withUnsafeMutableBufferPointer { rp in
                    var i = 0
                    while i < x.count {
                        let n = min(block, x.count - i)
                        r.process(input: xp.baseAddress! + i, outL: lp.baseAddress! + i, outR: rp.baseAddress! + i, frameCount: n)
                        i += n
                    }
                }
            }
        }
        return (l, rr)
    }

    static func runDelay(_ d: StereoDelay, _ x: [Float], block: Int = 512) -> ([Float], [Float]) {
        var l = [Float](repeating: 0, count: x.count), rr = [Float](repeating: 0, count: x.count)
        x.withUnsafeBufferPointer { xp in
            l.withUnsafeMutableBufferPointer { lp in
                rr.withUnsafeMutableBufferPointer { rp in
                    var i = 0
                    while i < x.count {
                        let n = min(block, x.count - i)
                        d.process(input: xp.baseAddress! + i, outL: lp.baseAddress! + i, outR: rp.baseAddress! + i, frameCount: n)
                        i += n
                    }
                }
            }
        }
        return (l, rr)
    }

    /// 读测试素材（单声道：多声道时取平均）；不存在返回 nil
    static func loadMono(_ path: String) -> (samples: [Float], sampleRate: Double)? {
        guard FileManager.default.fileExists(atPath: path),
              let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
        let format = AVAudioFormat(standardFormatWithSampleRate: f.processingFormat.sampleRate, channels: f.processingFormat.channelCount)!
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(f.length)) else { return nil }
        guard (try? f.read(into: buf)) != nil, let data = buf.floatChannelData else { return nil }
        let n = Int(buf.frameLength), chs = Int(format.channelCount)
        var out = [Float](repeating: 0, count: n)
        for c in 0..<chs { for i in 0..<n { out[i] += data[c][i] } }
        if chs > 1 { let s = 1 / Float(chs); for i in 0..<n { out[i] *= s } }
        return (out, format.sampleRate)
    }

    static func loadStereo(_ path: String) -> (l: [Float], r: [Float], sampleRate: Double)? {
        guard FileManager.default.fileExists(atPath: path),
              let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
        let format = AVAudioFormat(standardFormatWithSampleRate: f.processingFormat.sampleRate, channels: f.processingFormat.channelCount)!
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(f.length)) else { return nil }
        guard (try? f.read(into: buf)) != nil, let data = buf.floatChannelData else { return nil }
        let n = Int(buf.frameLength), chs = Int(format.channelCount)
        let l = Array(UnsafeBufferPointer(start: data[0], count: n))
        let r = chs > 1 ? Array(UnsafeBufferPointer(start: data[1], count: n)) : l
        return (l, r, format.sampleRate)
    }

    static let workDir = LocalTestAudio.workDir
    static let scratch = LocalTestAudio.scratchDir + "a2/"

    /// 写立体声 float WAV（试听用）
    static func writeStereo(_ path: String, _ l: [Float], _ r: [Float], sampleRate: Double) {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(l.count)) else { return }
        buf.frameLength = AVAudioFrameCount(l.count)
        l.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: l.count) }
        r.withUnsafeBufferPointer { buf.floatChannelData![1].update(from: $0.baseAddress!, count: r.count) }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if let f = try? AVAudioFile(forWriting: URL(fileURLWithPath: path), settings: format.settings) {
            try? f.write(from: buf)
        }
    }
}
