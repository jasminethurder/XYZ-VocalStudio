import XCTest
@testable import VocalCore

final class C_AudioFileIOTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("C_AudioFileIOTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// 测试信号：几个正弦 + 少量噪声，峰值约 -3 dBFS
    func makeSignal(frames: Int, channels: Int, sampleRate: Double = 44100) -> AudioData {
        var rng = Dither(seed: 12345)
        var chans: [[Float]] = []
        for c in 0..<channels {
            var x = [Float](repeating: 0, count: frames)
            for i in 0..<frames {
                let t = Double(i) / sampleRate
                let v = 0.35 * sin(2 * .pi * (220 + 110 * Double(c)) * t) + 0.2 * sin(2 * .pi * 1234.5 * t + Double(c))
                    + 0.1 * sin(2 * .pi * 7000 * t) + 0.02 * (rng.uniform() - 0.5)
                x[i] = Float(v)
            }
            chans.append(x)
        }
        return AudioData(channels: chans, sampleRate: sampleRate)
    }

    func maxErrorDb(_ a: AudioData, _ b: AudioData) -> Double {
        var m: Float = 0
        for c in 0..<a.channelCount {
            for i in 0..<a.frameCount { m = max(m, abs(a.channels[c][i] - b.channels[c][i])) }
        }
        return 20 * log10(max(Double(m), 1e-20))
    }

    func rmsErrorDb(_ a: AudioData, _ b: AudioData) -> Double {
        var s = 0.0
        var n = 0
        for c in 0..<a.channelCount {
            for i in 0..<a.frameCount { let d = Double(a.channels[c][i] - b.channels[c][i]); s += d * d; n += 1 }
        }
        return 10 * log10(max(s / Double(max(n, 1)), 1e-40))
    }

    func testFloat32RoundTripIsExact() throws {
        let sig = makeSignal(frames: 50_000, channels: 2)
        let url = dir.appendingPathComponent("f32.wav")
        try AudioFileIO.writeWAV(sig, to: url, bitDepth: .float32)
        let back = try AudioFileIO.read(url)
        XCTAssertEqual(back.sampleRate, 44100)
        XCTAssertEqual(back.channelCount, 2)
        XCTAssertEqual(back.frameCount, sig.frameCount)
        XCTAssertEqual(back.channels, sig.channels)
    }

    func testInt24RoundTrip() throws {
        let sig = makeSignal(frames: 100_000, channels: 2, sampleRate: 48000)
        let url = dir.appendingPathComponent("i24.wav")
        try AudioFileIO.writeWAV(sig, to: url, bitDepth: .int24)
        let back = try AudioFileIO.read(url)
        XCTAssertEqual(back.sampleRate, 48000)
        XCTAssertEqual(back.frameCount, sig.frameCount)
        let err = maxErrorDb(sig, back)
        XCTAssertLessThan(err, -130, "24 位最大误差 \(err) dB")
        // 文件大小 ≈ 头 + 帧数 × 声道 × 3 字节
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! NSNumber
        XCTAssertEqual(Double(size.intValue), Double(100_000 * 2 * 3), accuracy: 4096)
    }

    func testInt16RoundTripWithDither() throws {
        let sig = makeSignal(frames: 100_000, channels: 1)
        let url = dir.appendingPathComponent("i16.wav")
        try AudioFileIO.writeWAV(sig, to: url, bitDepth: .int16)
        let back = try AudioFileIO.read(url)
        XCTAssertEqual(back.frameCount, sig.frameCount)
        let rms = rmsErrorDb(sig, back)
        let mx = maxErrorDb(sig, back)
        XCTAssertLessThan(rms, -90, "16 位 RMS 误差 \(rms) dB")
        XCTAssertGreaterThan(rms, -110, "应该有抖动噪声（TPDF），RMS 误差 \(rms) dB")
        XCTAssertLessThan(mx, -84, "16 位最大误差 \(mx) dB（TPDF 最多 1.5 LSB）")
        // 抖动是固定种子：两次写出完全一样
        let url2 = dir.appendingPathComponent("i16b.wav")
        try AudioFileIO.writeWAV(sig, to: url2, bitDepth: .int16)
        XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: url2))
    }

    func testClippingDoesNotWrapAround() throws {
        let x: [Float] = [0, 0.5, 1.0, 1.5, -1.0, -2.0, .nan, .infinity, 0.25]
        let sig = AudioData(mono: x, sampleRate: 44100)
        for depth in [WAVBitDepth.int16, .int24] {
            let url = dir.appendingPathComponent("clip\(depth.rawValue).wav")
            try AudioFileIO.writeWAV(sig, to: url, bitDepth: depth)
            let back = try AudioFileIO.read(url).channels[0]
            XCTAssertEqual(back.count, x.count)
            XCTAssertGreaterThan(back[2], 0.999)
            XCTAssertGreaterThan(back[3], 0.999, "超过 1 的样本应被限制在最大正值，不能回绕成负数")
            XCTAssertLessThan(back[5], -0.999)
            XCTAssertEqual(back[6], 0, accuracy: 1e-3, "NaN 应写成 0")
            XCTAssertEqual(back[7], 0, accuracy: 1e-3, "Inf 应写成 0")
        }
    }

    func testM4ARoundTripLength() throws {
        let sig = makeSignal(frames: 44100 * 3 + 123, channels: 2)
        let url = dir.appendingPathComponent("sub/dir/a.m4a")   // 目录不存在时自动创建
        try AudioFileIO.writeM4A(sig, to: url, bitRate: 256_000)
        let back = try AudioFileIO.read(url)
        XCTAssertEqual(back.sampleRate, 44100)
        XCTAssertEqual(back.channelCount, 2)
        XCTAssertEqual(Double(back.frameCount), Double(sig.frameCount), accuracy: 1024, "m4a 读回长度应与原始一致（±1 个 AAC 包）")
        // 内容对齐（编码器延迟已去掉）：中段相关性很高
        let n = min(back.frameCount, sig.frameCount)
        var sxy = 0.0, sxx = 0.0, syy = 0.0
        for i in 10_000..<(n - 10_000) {
            let a = Double(sig.channels[0][i]), b = Double(back.channels[0][i])
            sxy += a * b; sxx += a * a; syy += b * b
        }
        XCTAssertGreaterThan(sxy / sqrt(sxx * syy), 0.99)
    }

    func testM4AMonoAndHighSampleRate() throws {
        let mono = makeSignal(frames: 96000, channels: 1, sampleRate: 96000)
        let url = dir.appendingPathComponent("m.m4a")
        try AudioFileIO.writeM4A(mono, to: url)
        let back = try AudioFileIO.read(url)
        XCTAssertEqual(back.channelCount, 1)
        XCTAssertEqual(back.sampleRate, 48000, "96 kHz 应转成 48 kHz 再编码 AAC")
        XCTAssertEqual(back.duration, 1.0, accuracy: 0.03)
    }

    func testOverwriteAndNoTempLeftovers() throws {
        let url = dir.appendingPathComponent("o.wav")
        try AudioFileIO.writeWAV(makeSignal(frames: 1000, channels: 1), to: url, bitDepth: .int24)
        try AudioFileIO.writeWAV(makeSignal(frames: 2000, channels: 2), to: url, bitDepth: .int24)
        let back = try AudioFileIO.read(url)
        XCTAssertEqual(back.frameCount, 2000)
        XCTAssertEqual(back.channelCount, 2)
        let items = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(items.filter { $0.contains(".tmp.") }, [], "临时文件应已清理")
    }

    func testExportFormatHelper() throws {
        let sig = makeSignal(frames: 4410, channels: 2)
        for f in ExportFormat.allCases {
            let url = dir.appendingPathComponent("x-\(f.rawValue).\(f.fileExtension)")
            try AudioFileIO.write(sig, to: url, format: f)
            let back = try AudioFileIO.read(url)
            XCTAssertEqual(back.channelCount, 2)
            XCTAssertEqual(Double(back.frameCount), 4410, accuracy: f == .m4a ? 1024 : 0)
        }
    }

    func testReadErrors() {
        XCTAssertThrowsError(try AudioFileIO.read(dir.appendingPathComponent("nope.wav"))) { e in
            guard case AudioFileError.cannotOpen = e else { return XCTFail("应为 cannotOpen：\(e)") }
            XCTAssertNotNil((e as? LocalizedError)?.errorDescription)
        }
        let bogus = dir.appendingPathComponent("bogus.wav")
        try? Data("not audio".utf8).write(to: bogus)
        XCTAssertThrowsError(try AudioFileIO.read(bogus))
        XCTAssertThrowsError(try AudioFileIO.writeWAV(AudioData(channels: [], sampleRate: 44100), to: dir.appendingPathComponent("e.wav")))
    }

    func testReadRealM4A() throws {
        let url = URL(fileURLWithPath: LocalTestAudio.outputsDir + "唱歌录音-原音轨.m4a")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("没有测试素材") }
        let a = try AudioFileIO.read(url)
        XCTAssertEqual(a.frameCount, 4_194_219)
        XCTAssertEqual(a.duration, 95.107, accuracy: 0.001)
        XCTAssertEqual(a.channelCount, 2)
        XCTAssertEqual(a.sampleRate, 44100)
        let info = try AudioFileIO.info(url)
        XCTAssertEqual(info.frames, 4_194_219)
    }

    func testReadRealWAVMatchesM4ALength() throws {
        let url = URL(fileURLWithPath: LocalTestAudio.workDir + "full32.wav")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("没有测试素材") }
        let a = try AudioFileIO.read(url)
        XCTAssertEqual(a.frameCount, 4_194_219)
        XCTAssertEqual(a.channelCount, 2)
        XCTAssertTrue(a.channels.allSatisfy { $0.allSatisfy(\.isFinite) })
    }
}
