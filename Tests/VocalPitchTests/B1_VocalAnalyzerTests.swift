import XCTest
import VocalPitch

final class B1_VocalAnalyzerTests: XCTestCase {
    let sr = 44_100.0

    func testSyntheticMelodyEndToEnd() {
        // C 大调：C4 E4 G4 C5，每个 0.4 s，中间 0.15 s 静音
        var x: [Float] = [Float](repeating: 0, count: Int(0.2 * sr))
        let midis = [60.0, 64, 67, 72, 67, 64, 60]
        for m in midis {
            let f = PitchMath.midiToHz(m)
            x += B1Test.synth(duration: 0.4, sampleRate: sr, amplitude: 0.3, sawtooth: true) { _ in f }
            x += [Float](repeating: 0, count: Int(0.15 * sr))
        }
        var progress: [Double] = []
        let lock = NSLock()
        let a = VocalAnalyzer.analyze(x, sampleRate: sr) { p in lock.lock(); progress.append(p); lock.unlock() }
        print("[B1] 合成旋律分析：音符 \(a.notes.count) 个，调性 \(a.detectedKey.displayName)，activeRMS \(String(format: "%.2f", a.activeRMSDb)) dB，峰值 \(String(format: "%.2f", a.peakDb)) dB")
        XCTAssertEqual(a.notes.count, midis.count)
        for (n, m) in zip(a.notes, midis) { XCTAssertEqual(n.detectedMidi, m, accuracy: 0.05) }
        XCTAssertEqual(a.detectedKey, MusicalKey(tonic: 0, scale: .major))
        XCTAssertEqual(a.track.frameCount, x.count / 256 + 1)
        // 电平：锯齿的 RMS 与峰值
        let tone = B1Test.synth(duration: 0.4, sampleRate: sr, amplitude: 0.3, sawtooth: true) { _ in 261.63 }
        let expectedRMS = 20 * log10(Double(B1Test.rms(tone)))
        XCTAssertEqual(a.activeRMSDb, expectedRMS, accuracy: 1.0)
        let peak = x.map { abs($0) }.max() ?? 0
        XCTAssertEqual(a.peakDb, 20 * log10(Double(peak)), accuracy: 1e-3)
        // 进度：单调、0...1、以 1 结束
        XCTAssertFalse(progress.isEmpty)
        XCTAssertEqual(progress.last ?? 0, 1, accuracy: 1e-9)
        for (p, q) in zip(progress, progress.dropFirst()) { XCTAssertLessThanOrEqual(p, q + 1e-12) }
        XCTAssertTrue(progress.allSatisfy { $0 >= 0 && $0 <= 1 })
        XCTAssertTrue(progress.contains { $0 > 0.5 && $0 <= 0.8 }, "音高阶段应汇报到 0.8 左右")
    }

    func testSilenceAndEmpty() {
        let a = VocalAnalyzer.analyze([Float](repeating: 0, count: Int(sr)), sampleRate: sr)
        XCTAssertTrue(a.notes.isEmpty)
        XCTAssertTrue(a.breaths.isEmpty)
        XCTAssertEqual(a.detectedKey, .chromatic)
        XCTAssertEqual(a.activeRMSDb, -120)
        XCTAssertEqual(a.peakDb, -120)
        let e = VocalAnalyzer.analyze([], sampleRate: sr)
        XCTAssertEqual(e.track.frameCount, 1)
        XCTAssertTrue(e.notes.isEmpty)
    }

    func testCodableRoundTrip() throws {
        let x = B1Test.synth(duration: 1.0, sampleRate: sr, sawtooth: true) { _ in 220 }
        let a = VocalAnalyzer.analyze(x, sampleRate: sr)
        let data = try JSONEncoder().encode(a)
        let b = try JSONDecoder().decode(VocalAnalysis.self, from: data)
        XCTAssertEqual(a, b)
    }

    /// 真实素材完整分析 + 性能（release 下要求 < 3 秒）
    func testRealVocalFullAnalysisPerformance() throws {
        let (x, rate) = try B1Test.requireMono("Vocal.wav")
        let t0 = Date()
        let a = VocalAnalyzer.analyze(x, sampleRate: rate)
        let dt = Date().timeIntervalSince(t0)
        let voiced = a.track.frequencies.filter { $0 > 0 }.count
        print(String(format: "[B1] Vocal.wav 完整分析耗时 %.3f s（%.1f 秒音频）：帧 %d，有声 %.1f%%，音符 %d，调性 %@，换气 %d 处，activeRMS %.2f dB，峰值 %.2f dB",
                     dt, Double(x.count) / rate, a.track.frameCount, 100 * Double(voiced) / Double(a.track.frameCount),
                     a.notes.count, a.detectedKey.displayName, a.breaths.count, a.activeRMSDb, a.peakDb))
        XCTAssertEqual(a.detectedKey, MusicalKey(tonic: 8, scale: .major))
        XCTAssertGreaterThanOrEqual(a.notes.count, 200)
        XCTAssertLessThanOrEqual(a.notes.count, 320)
        XCTAssertGreaterThan(a.breaths.count, 10)
        XCTAssertTrue(a.activeRMSDb > -40 && a.activeRMSDb < -3)
        XCTAssertTrue(a.peakDb > -20 && a.peakDb <= 0.1)
        XCTAssertTrue(B1Test.allFinite(a.track.frequencies + a.track.confidence + a.track.rmsDb))
        #if DEBUG
        XCTAssertLessThan(dt, 30, "debug 构建下也不应太慢")
        #else
        XCTAssertLessThan(dt, 3, "release 下 95 秒人声完整分析应 < 3 秒")
        #endif
    }

    /// 其他几个人声素材也要稳定（调性一致、音符数合理、没有异常值）
    func testOtherVocalFiles() throws {
        var tested = 0
        for name in ["vocals.wav", "Vocal-refined2.wav", "mellow-vox.wav", "popB-vox.wav"] {
            guard let (x, rate) = B1Test.readMono(B1Test.workDir + name) else { continue }
            tested += 1
            let a = VocalAnalyzer.analyze(x, sampleRate: rate)
            print("[B1] \(name)：音符 \(a.notes.count)，调性 \(a.detectedKey.displayName)，换气 \(a.breaths.count)，activeRMS \(String(format: "%.2f", a.activeRMSDb)) dB")
            XCTAssertEqual(a.detectedKey, MusicalKey(tonic: 8, scale: .major), name)
            XCTAssertTrue((180...340).contains(a.notes.count), name)
            XCTAssertTrue(B1Test.allFinite(a.track.frequencies + a.track.rmsDb), name)
        }
        if tested == 0 { throw XCTSkip("没有可用的测试素材") }
    }
}
