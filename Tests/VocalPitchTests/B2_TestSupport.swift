import Foundation
import Accelerate
import AVFoundation
import VocalPitch

/// B2 测试用的工具：合成信号、简单 YIN、WAV 读写、PitchNet 参考数据转换
enum B2Support {
    static let workDir = String(LocalTestAudio.workDir.dropLast())
    static let fixturePath = LocalTestAudio.fixturesDir + "pitchnet-reference.json"
    static let outDir = LocalTestAudio.scratchDir + "b2"

    /// 测试输出写到标准错误（不缓冲，多个测试一起跑时也不会丢）
    static func log(_ s: String) {
        FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
    }

    // MARK: 合成信号

    /// PolyBLEP 锯齿波，f0 由逐样本函数给出
    static func saw(count: Int, sampleRate fs: Double, amplitude: Float = 0.5, f0: (Int) -> Double) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        var phase = 0.25
        for i in 0..<count {
            let dt = f0(i) / fs
            var v = 2 * phase - 1
            // PolyBLEP 去混叠
            if phase < dt {
                let t = phase / dt
                v -= t + t - t * t - 1
            } else if phase > 1 - dt {
                let t = (phase - 1) / dt
                v -= t * t + t + t + 1
            }
            out[i] = amplitude * Float(v)
            phase += dt
            if phase >= 1 { phase -= 1 }
        }
        return out
    }

    /// 由逐样本 f0 函数（0 = 无声）生成 hop=256 的音高轨迹
    static func track(count: Int, sampleRate fs: Double, hop: Int = 256, f0: (Int) -> Double) -> PitchTrack {
        let frames = count / hop + 1
        var f = [Float](repeating: 0, count: frames)
        for i in 0..<frames { f[i] = Float(f0(min(count - 1, i * hop))) }
        return PitchTrack(sampleRate: fs, hopSize: hop, frequencies: f,
                          confidence: f.map { $0 > 0 ? 1 : 0 }, rmsDb: f.map { $0 > 0 ? -12 : -120 })
    }

    // MARK: 测量

    /// 简单 YIN：窗长 1024，返回中心在 centers 处的频率（Hz，0 = 没测到）
    final class YIN {
        let x: [Float]
        let fs: Double
        let window = 1024
        let minHz: Double
        let maxHz: Double
        private var cumSq: [Double]

        init(_ x: [Float], sampleRate: Double, minHz: Double = 70, maxHz: Double = 1000) {
            self.x = x
            self.fs = sampleRate
            self.minHz = minHz
            self.maxHz = maxHz
            cumSq = [Double](repeating: 0, count: x.count + 1)
            for i in 0..<x.count { cumSq[i + 1] = cumSq[i] + Double(x[i]) * Double(x[i]) }
        }

        func pitch(atSample center: Int, threshold: Double = 0.15) -> Double {
            let tauMax = Int(fs / minHz) + 2
            let tauMin = max(2, Int(fs / maxHz))
            let a = center - window / 2
            guard a >= 0, a + window + tauMax < x.count else { return 0 }
            let e0 = cumSq[a + window] - cumSq[a]
            guard e0 > 1e-8 else { return 0 }
            var cross = [Float](repeating: 0, count: tauMax)
            x.withUnsafeBufferPointer { p in
                let base = p.baseAddress! + a
                vDSP_conv(base, 1, base, 1, &cross, 1, vDSP_Length(tauMax), vDSP_Length(window))
            }
            var d = [Double](repeating: 0, count: tauMax)
            for tau in 1..<tauMax {
                let et = cumSq[a + tau + window] - cumSq[a + tau]
                d[tau] = max(0, e0 + et - 2 * Double(cross[tau]))
            }
            var cmn = [Double](repeating: 1, count: tauMax)
            var run = 0.0
            for tau in 1..<tauMax {
                run += d[tau]
                cmn[tau] = run > 0 ? d[tau] * Double(tau) / run : 1
            }
            var best = -1
            var tau = tauMin
            while tau < tauMax - 1 {
                if cmn[tau] < threshold {
                    while tau + 1 < tauMax - 1 && cmn[tau + 1] < cmn[tau] { tau += 1 }
                    best = tau
                    break
                }
                tau += 1
            }
            if best < 0 {
                var mv = 1.0
                for t in tauMin..<(tauMax - 1) where cmn[t] < mv { mv = cmn[t]; best = t }
                if mv > 0.35 { return 0 }
            }
            guard best > 0 else { return 0 }
            let y0 = cmn[best - 1], y1 = cmn[best], y2 = cmn[best + 1]
            let den = y0 - 2 * y1 + y2
            let off = abs(den) > 1e-12 ? max(-0.5, min(0.5, 0.5 * (y0 - y2) / den)) : 0
            return fs / (Double(best) + off)
        }
    }

    static func cents(_ a: Double, _ b: Double) -> Double { 1200 * log2(a / b) }

    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return .nan }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : 0.5 * (s[s.count / 2 - 1] + s[s.count / 2])
    }

    static func rms(_ v: ArraySlice<Float>) -> Double {
        guard !v.isEmpty else { return 0 }
        var s = 0.0
        for x in v { s += Double(x) * Double(x) }
        return sqrt(s / Double(v.count))
    }

    static func maxAbsDiff(_ v: ArraySlice<Float>) -> Float {
        var m: Float = 0
        var prev: Float? = nil
        for x in v {
            if let p = prev { m = max(m, abs(x - p)) }
            prev = x
        }
        return m
    }

    /// 误差（dB，相对 ref 的 RMS）
    static func errorDb(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>) -> Double {
        precondition(a.count == b.count)
        var e = 0.0, r = 0.0
        for (x, y) in zip(a, b) {
            let d = Double(x) - Double(y)
            e += d * d
            r += Double(y) * Double(y)
        }
        if e == 0 { return -400 }
        return 10 * log10(e / max(r, 1e-30))
    }

    // MARK: WAV

    static func readMono(_ path: String) -> (samples: [Float], sampleRate: Double)? {
        guard FileManager.default.fileExists(atPath: path),
              let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
        let format = file.processingFormat
        let frames = AVAudioFrameCount(file.length)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        do { try file.read(into: buf) } catch { return nil }
        let n = Int(buf.frameLength)
        let ch = Int(format.channelCount)
        guard let data = buf.floatChannelData else { return nil }
        var out = [Float](repeating: 0, count: n)
        for c in 0..<ch {
            let p = data[c]
            for i in 0..<n { out[i] += p[i] / Float(ch) }
        }
        return (out, format.sampleRate)
    }

    static func writeMono(_ samples: [Float], sampleRate: Double, path: String) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        guard let file = try? AVAudioFile(forWriting: URL(fileURLWithPath: path), settings: settings,
                                          commonFormat: .pcmFormatFloat32, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buf.frameLength = AVAudioFrameCount(samples.count)
        let p = buf.floatChannelData![0]
        for i in 0..<samples.count { p[i] = samples[i] }
        try? file.write(from: buf)
    }

    // MARK: PitchNet 参考数据 → VocalAnalysis

    struct Fixture: Decodable {
        struct FNote: Decodable { let start: Double; let end: Double; let originalMidi: Double; let finalMidi: Double }
        let hopSeconds: Double
        let rawF0Hz: [Double]
        let notes: [FNote]
    }

    static func loadFixture() -> Fixture? {
        guard let data = FileManager.default.contents(atPath: fixturePath) else { return nil }
        return try? JSONDecoder().decode(Fixture.self, from: data)
    }

    /// 把 PitchNet 的 f0（hop≈11.6 ms）插值成 hop=256 的轨迹，并用它的音符构造 Note
    static func analysisFromFixture(_ fx: Fixture, samples: [Float], sampleRate fs: Double) -> VocalAnalysis {
        let hop = 256
        let frames = samples.count / hop + 1
        var f = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let u = Double(i * hop) / fs / fx.hopSeconds
            let k = Int(floor(u))
            let t = u - Double(k)
            guard k >= 0, k < fx.rawF0Hz.count else { continue }
            let a = fx.rawF0Hz[k]
            let b = k + 1 < fx.rawF0Hz.count ? fx.rawF0Hz[k + 1] : 0
            if a > 0 && b > 0 {
                f[i] = Float(a * pow(b / a, t))
            } else if a > 0 && t < 0.5 {
                f[i] = Float(a)
            } else if b > 0 && t >= 0.5 {
                f[i] = Float(b)
            }
        }
        var rms = [Float](repeating: -120, count: frames)
        for i in 0..<frames {
            let s = max(0, i * hop - 512), e = min(samples.count, i * hop + 512)
            let r = B2Support.rms(samples[s..<e])
            rms[i] = Float(r > 0 ? 20 * log10(r) : -120)
        }
        let track = PitchTrack(sampleRate: fs, hopSize: hop, frequencies: f,
                               confidence: f.map { $0 > 0 ? 1 : 0 }, rmsDb: rms)
        var notes: [Note] = []
        for (idx, fn) in fx.notes.enumerated() {
            let s = Int((fn.start * fs / Double(hop)).rounded())
            let e = min(frames, Int((fn.end * fs / Double(hop)).rounded()))
            guard e > s else { continue }
            var mids: [Double] = []
            for i in s..<e where f[i] > 0 { mids.append(PitchMath.hzToMidi(Double(f[i]))) }
            let c = mids.isEmpty ? fn.originalMidi : median(mids)
            notes.append(Note(id: idx, startFrame: s, endFrame: e, detectedMidi: c))
        }
        return VocalAnalysis(track: track, notes: notes, detectedKey: MusicalKey(tonic: 8, scale: .major),
                             breaths: [], activeRMSDb: -20, peakDb: 0)
    }

    /// 用 YIN 测每个音符的中心（音符内有声帧的中位数，MIDI）；跳过测不到的
    static func measureNoteCenters(_ samples: [Float], sampleRate fs: Double, notes: [Note], hop: Int,
                                   guide: PitchTrack? = nil) -> [Int: Double] {
        let yin = YIN(samples, sampleRate: fs)
        var out: [Int: Double] = [:]
        for note in notes {
            var mids: [Double] = []
            var i = note.startFrame
            while i < note.endFrame {
                // 有参考轨迹时：只测参考轨迹里的有声帧（与音符中心的统计口径一致），并丢掉明显的八度错误
                if let g = guide, i >= g.frameCount || g.frequencies[i] <= 0 { i += 2; continue }
                let hz = yin.pitch(atSample: i * hop)
                if hz > 0 {
                    var ok = true
                    if let g = guide { ok = abs(cents(hz, Double(g.frequencies[i]))) < 700 }
                    if ok { mids.append(PitchMath.hzToMidi(hz)) }
                }
                i += 2
            }
            if mids.count >= 3 { out[note.id] = median(mids) }
        }
        return out
    }
}
