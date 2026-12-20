import XCTest
import VocalDSP
@testable import VocalCore

// 【P1】最后一轮打磨：预设的底噪压低、EQ 频段名字、M4A 导出的真峰值、音色匹配的高频系数。

final class P1_PolishTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("P1_PolishTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - 预设：底噪压低

    func testPresetNoiseGates() throws {
        for p in PresetLibrary.builtIn {
            let g = p.mix.vocal.noiseGate
            if p.id == "natural" {
                XCTAssertFalse(g.enabled, "原声自然：不做额外处理")
                continue
            }
            XCTAssertTrue(g.enabled, "\(p.name) 要开底噪压低")
            // 歌唱段平均约 −20 dBFS（inputTrim），阈值至少低 25 dB，才不会吃掉轻声的字头字尾和换气
            XCTAssertLessThanOrEqual(g.thresholdDb, -45, p.name)
            XCTAssertGreaterThanOrEqual(g.thresholdDb, -60, p.name)
            XCTAssertTrue((1.5...4).contains(g.ratio), p.name)
            XCTAssertTrue((10...24).contains(g.rangeDb), "最多压 10–24 dB：残留压下去但不变成死寂 \(p.name)")
            XCTAssertLessThanOrEqual(g.attackMs, 5, "重新唱起来时要很快打开 \(p.name)")
            XCTAssertGreaterThanOrEqual(g.holdMs, 50, "保持一会儿，字尾不被切 \(p.name)")
            XCTAssertGreaterThanOrEqual(g.releaseMs, 100, "慢慢压下去，换气收尾自然 \(p.name)")
            XCTAssertGreaterThanOrEqual(p.pitch.breathReductionDb, 4, "换气声收一些 \(p.name)")
            XCTAssertLessThanOrEqual(p.pitch.breathReductionDb, 10, "换气声不能去光 \(p.name)")
        }
        // 设置能存能读（旧工程没有这个字段时按关闭读入，由 Settings 负责；这里只查往返）
        let warm = try XCTUnwrap(PresetLibrary.preset(id: "warm-intimate"))
        let data = try JSONEncoder().encode(warm)
        let back = try JSONDecoder().decode(Preset.self, from: data)
        XCTAssertEqual(back.mix.vocal.noiseGate, warm.mix.vocal.noiseGate)
    }

    /// 在用户真实录音（分离出来的人声）上：唱的地方几乎不动，停顿处的残留压下去
    func testGateOnRealVocalKeepsSingingIntact() throws {
        let path = LocalTestAudio.workDir + "vocals.wav"
        guard FileManager.default.fileExists(atPath: path) else { throw XCTSkip("没有测试素材 \(path)") }
        let audio = try AudioFileIO.read(URL(fileURLWithPath: path))
        let fs = audio.sampleRate
        var x = audio.mono()
        let w = Int(0.02 * fs), m = x.count / w
        func frames(_ y: [Float]) -> [Double] {
            (0..<m).map { k in
                var e = 0.0
                for i in (k * w)..<((k + 1) * w) { e += Double(y[i]) * Double(y[i]) }
                return 10 * log10(e / Double(w) + 1e-20)
            }
        }
        // 按 inputTrim 的做法把歌唱段平均电平放到 −20 dBFS（歌唱帧 = 最响帧 −30 dB 以内）
        let raw = frames(x)
        let top = raw.max() ?? 0
        let act = raw.filter { $0 > top - 30 }
        let activeDb = 10 * log10(act.map { pow(10, $0 / 10) }.reduce(0, +) / Double(act.count))
        let trim = Float(pow(10, (-20 - activeDb) / 20))
        for i in x.indices { x[i] *= trim }
        // 低切（同预设）
        let hp1 = BiquadFilter(.highPass(frequency: 84, q: 0.5411961, sampleRate: fs))
        let hp2 = BiquadFilter(.highPass(frequency: 84, q: 1.3065630, sampleRate: fs))
        x.withUnsafeMutableBufferPointer { hp1.process($0.baseAddress!, frameCount: $0.count); hp2.process($0.baseAddress!, frameCount: $0.count) }
        let before = frames(x)
        for id in ["warm-intimate", "close-clear", "hard-tune"] {
            let p = try XCTUnwrap(PresetLibrary.preset(id: id))
            let gate = NoiseGate(sampleRate: fs)
            gate.update(p.mix.vocal.noiseGate)
            var y = x
            y.withUnsafeMutableBufferPointer { b in
                var off = 0
                while off < b.count { let n = min(4096, b.count - off); gate.process(b.baseAddress! + off, frameCount: n); off += n }
            }
            let after = frames(y)
            let att = zip(before, after).map { $0 - $1 }
            let singing = zip(before, att).filter { $0.0 > -40 }.map(\.1).sorted()
            let residual = zip(before, att).filter { $0.0 < -62 && $0.0 > -100 }.map(\.1)
            let med = singing[singing.count / 2], p95 = singing[Int(Double(singing.count) * 0.95)]
            let resAvg = residual.reduce(0, +) / Double(max(1, residual.count))
            print(String(format: "[P1] %@：歌唱帧 %d 个，衰减中位 %.2f dB、95 分位 %.2f dB；残留帧 %d 个，平均压低 %.1f dB（最多 %.0f）",
                         p.name, singing.count, med, p95, residual.count, resAvg, p.mix.vocal.noiseGate.rangeDb))
            XCTAssertLessThan(med, 0.3, p.name)
            XCTAssertLessThan(p95, 1.5, p.name)
            XCTAssertGreaterThan(resAvg, 0.6 * p.mix.vocal.noiseGate.rangeDb, "停顿处的残留要压下去 \(p.name)")
        }
    }

    // MARK: - EQ 频段名字

    func testEQLabelsDescriptiveOfUse() throws {
        for p in PresetLibrary.builtIn {
            let bands = p.mix.vocal.eq.bands
            for b in bands where b.gainDb > 0 && b.frequency >= 7000 && b.kind == .peak {
                XCTAssertNotEqual(b.label, "齿音区", "\(p.name)：\(Int(b.frequency)) Hz 在提亮，名字不能还叫“齿音区”")
                XCTAssertEqual(b.label, "明亮度", p.name)
            }
            for b in bands where b.label == "齿音区" {
                XCTAssertLessThanOrEqual(b.gainDb, 0, "\(p.name)：叫“齿音区”的那一段应该是在收")
            }
            for b in bands where b.label == "中频饱满" { XCTAssertGreaterThan(b.gainDb, 0, p.name) }
            for b in bands where b.label == "清晰度" { XCTAssertGreaterThanOrEqual(b.gainDb, 3, p.name) }
        }
        // 温润贴耳在 9 kHz 提亮
        let warm = try XCTUnwrap(PresetLibrary.preset(id: "warm-intimate"))
        XCTAssertEqual(warm.mix.vocal.eq.bands[4].label, "明亮度")
    }

    // MARK: - M4A 真峰值

    /// 一段被限幅器压在上限附近的密集信号（AAC 很容易过冲）
    private func limitedSignal(seconds: Double, ceilingDb: Double, fs: Double = 44100) -> AudioData {
        let n = Int(seconds * fs)
        var l = [Float](repeating: 0, count: n), r = l
        var seed: UInt64 = 99
        for i in 0..<n {
            let t = Double(i) / fs
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let nz = Double(seed >> 11) / Double(1 << 53) - 0.5
            let v = 0.9 * sin(2 * .pi * 110 * t) + 0.5 * sin(2 * .pi * 3150 * t) + 0.6 * nz
            l[i] = Float(tanh(2.5 * v))                              // 削得很平的波形
            r[i] = Float(tanh(2.5 * (v * 0.9 + 0.2 * sin(2 * .pi * 7777 * t))))
        }
        // 按真峰值缩放到上限
        let tp = LoudnessMeter.truePeakDb([l, r], sampleRate: fs)
        let g = Float(pow(10, (ceilingDb - tp) / 20))
        return AudioData(channels: [l.map { $0 * g }, r.map { $0 * g }], sampleRate: fs)
    }

    func testM4ATruePeakStaysUnderLimit() throws {
        let ceiling = -1.5
        let sig = limitedSignal(seconds: 4, ceilingDb: ceiling)
        XCTAssertEqual(LoudnessMeter.truePeakDb(sig.channels, sampleRate: sig.sampleRate), ceiling, accuracy: 0.01)
        // 不加保护时 AAC 会超出（说明这个测试信号确实能测到问题）
        let raw = dir.appendingPathComponent("raw.m4a")
        try AudioFileIO.writeM4A(sig, to: raw, bitRate: 256_000, truePeakLimitDb: 20)
        let rawBack = try AudioFileIO.read(raw)
        let rawPeak = LoudnessMeter.truePeakDb(rawBack.channels, sampleRate: rawBack.sampleRate)
        // 按导出格式写（App 和命令行都走这里）：不超过编码前的真峰值
        let url = dir.appendingPathComponent("a.m4a")
        try AudioFileIO.write(sig, to: url, format: .m4a)
        let back = try AudioFileIO.read(url)
        let peak = LoudnessMeter.truePeakDb(back.channels, sampleRate: back.sampleRate)
        // 明确给上限
        let url2 = dir.appendingPathComponent("b.m4a")
        try AudioFileIO.write(sig, to: url2, format: .m4a, truePeakLimitDb: -2)
        let back2 = try AudioFileIO.read(url2)
        let peak2 = LoudnessMeter.truePeakDb(back2.channels, sampleRate: back2.sampleRate)
        print(String(format: "[P1] M4A 真峰值：不保护 %.2f dBTP，按编码前 %.2f dBTP（上限 %.2f），给定 −2 → %.2f dBTP", rawPeak, peak, ceiling, peak2))
        XCTAssertGreaterThan(rawPeak, ceiling, "测试信号要能让 AAC 过冲，否则测不到问题")
        XCTAssertLessThanOrEqual(peak, ceiling + 0.005)
        XCTAssertGreaterThan(peak, ceiling - 0.5, "只降超出的那一点，不能降太多")
        XCTAssertLessThanOrEqual(peak2, -2 + 0.005)
        // 响度只变了一点点
        let l0 = LoudnessMeter.integratedLUFS(sig.channels, sampleRate: sig.sampleRate)
        let l1 = LoudnessMeter.integratedLUFS(back.channels, sampleRate: back.sampleRate)
        XCTAssertEqual(l1, l0, accuracy: 0.6)
    }

    /// 导出 WAV 不受影响：写出来读回去逐样本相同（32 位浮点）
    func testWAVExportUnchanged() throws {
        let sig = limitedSignal(seconds: 1, ceilingDb: -1.5)
        let url = dir.appendingPathComponent("a.wav")
        try AudioFileIO.write(sig, to: url, format: .wav32f, truePeakLimitDb: -6)
        let back = try AudioFileIO.read(url)
        XCTAssertTrue(back.channels == sig.channels, "WAV 原样写入，不因真峰值上限改动")
    }

    /// 真实导出：KTV 大混响（上一轮实测 M4A −1.42 dBTP，超过 −1.5）的完整混音导出成 M4A 不超上限
    func testRealKTVExportM4ATruePeak() throws {
        let work = LocalTestAudio.workDir
        guard FileManager.default.fileExists(atPath: work + "vocals.wav"), FileManager.default.fileExists(atPath: work + "rest.wav") else {
            throw XCTSkip("没有测试素材")
        }
        let v = try AudioFileIO.read(URL(fileURLWithPath: work + "vocals.wav"))
        let b = try AudioFileIO.read(URL(fileURLWithPath: work + "rest.wav"))
        // 取 30–75 s（有主歌和副歌，限幅器在工作）
        let fs = v.sampleRate, a = Int(30 * fs), e = min(v.frameCount, b.frameCount, Int(75 * fs))
        guard e > a + Int(10 * fs) else { throw XCTSkip("素材太短") }
        let vocal = Array(v.mono()[a..<e])
        let backing = AudioData(channels: b.stereo().channels.map { Array($0[a..<e]) }, sampleRate: fs)
        var project = Project(name: "t", sampleRate: fs, hasBacking: true)
        let ktv = try XCTUnwrap(PresetLibrary.preset(id: "ktv-hall"))
        ktv.apply(to: &project)
        project.mix.vocal.inputTrimDb = -11
        project.mix.backing.inputTrimDb = -11
        let mix = MixRenderer.render(vocal: vocal, backing: backing, sampleRate: fs, settings: project.mix).audio
        let url = dir.appendingPathComponent("ktv.m4a")
        try AudioFileIO.write(mix, to: url, format: .m4a)
        let back = try AudioFileIO.read(url)
        let tp = LoudnessMeter.truePeakDb(back.channels, sampleRate: back.sampleRate)
        print(String(format: "[P1] KTV 大混响 M4A：编码前 %.2f dBTP，M4A %.2f dBTP（上限 %.1f）",
                     LoudnessMeter.truePeakDb(mix.channels, sampleRate: fs), tp, project.mix.master.ceilingDbTP))
        XCTAssertLessThanOrEqual(tp, project.mix.master.ceilingDbTP + 0.005)
    }

    // MARK: - 音色匹配的高频系数

    func testToneMatchHighBandFactor() {
        let cal = ToneMatch.calibrationLTAS, f = ToneMatch.centers
        // 自己的录音（和校准录音一样）：补偿为 0、可以忽略
        let same = ToneMatch.compensation(forLTAS: cal)
        XCTAssertTrue(same.allSatisfy { abs($0) < 1e-9 })
        XCTAssertTrue(ToneMatch.isNegligible(same))
        // 偏亮 2 dB（4 kHz 以上）：4 kHz 以上只往下收 60%
        let bright = ToneMatch.compensation(forLTAS: zip(cal, f).map { $1 >= 3000 ? $0 + 2 : $0 })
        // 偏暗 2 dB：往上补 80%
        let dark = ToneMatch.compensation(forLTAS: zip(cal, f).map { $1 >= 3000 ? $0 - 2 : $0 })
        for i in f.indices where f[i] >= 6000 {
            XCTAssertEqual(bright[i], -2 * 0.6, accuracy: 1e-6, "\(f[i]) Hz")
            XCTAssertEqual(dark[i], 2 * 0.8, accuracy: 1e-6, "\(f[i]) Hz")
        }
        // 1 kHz 以下不受影响
        for i in f.indices where f[i] < 1000 {
            XCTAssertEqual(bright[i], 0, accuracy: 1e-6)
            XCTAssertEqual(dark[i], 0, accuracy: 1e-6)
        }
        // 改动只会让往下收的量变小，原来“可以忽略”的录音仍然可以忽略
        let slight = ToneMatch.compensation(forLTAS: zip(cal, f).map { $1 >= 3000 ? $0 + 0.9 : $0 - 0.3 })
        XCTAssertTrue(ToneMatch.isNegligible(slight))
    }
}
