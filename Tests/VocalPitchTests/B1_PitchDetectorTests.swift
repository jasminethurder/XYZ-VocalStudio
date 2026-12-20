import XCTest
import VocalPitch

final class B1_PitchDetectorTests: XCTestCase {
    let sr = 44_100.0

    /// 内部帧（离开头结尾 margin 秒）的最大音高误差（音分）；所有内部帧必须有声
    private func maxErrorCents(_ track: PitchTrack, from t0: Double, to t1: Double,
                               truth: (Double) -> Double, file: StaticString = #filePath, line: UInt = #line) -> Double {
        var worst = 0.0
        var unvoiced = 0
        for i in 0..<track.frameCount {
            let t = track.time(ofFrame: i)
            guard t >= t0 && t <= t1 else { continue }
            let f = Double(track.frequencies[i])
            if f <= 0 { unvoiced += 1; continue }
            worst = max(worst, abs(B1Test.cents(f, truth(t))))
        }
        XCTAssertEqual(unvoiced, 0, "内部帧不应该判成无声", file: file, line: line)
        return worst
    }

    func testFrameConventions() {
        XCTAssertEqual(PitchDetector.defaultHopSize(sampleRate: 44_100), 256)
        XCTAssertEqual(PitchDetector.defaultHopSize(sampleRate: 48_000), 256)
        XCTAssertEqual(PitchDetector.defaultHopSize(sampleRate: 96_000), 512)
        let x = [Float](repeating: 0, count: 44_100)
        let t = PitchDetector.analyze(x, sampleRate: sr)
        XCTAssertEqual(t.hopSize, 256)
        XCTAssertEqual(t.frameCount, 44_100 / 256 + 1)
        XCTAssertEqual(t.confidence.count, t.frameCount)
        XCTAssertEqual(t.rmsDb.count, t.frameCount)
        XCTAssertTrue(t.frequencies.allSatisfy { $0 == 0 })
        XCTAssertTrue(t.rmsDb.allSatisfy { $0 == -120 })
    }

    func testEmptyAndTinyInput() {
        let e = PitchDetector.analyze([], sampleRate: sr)
        XCTAssertEqual(e.frameCount, 1)
        XCTAssertEqual(e.frequencies, [0])
        let tiny = PitchDetector.analyze([Float](repeating: 0.1, count: 100), sampleRate: sr)
        XCTAssertEqual(tiny.frameCount, 1)
        XCTAssertTrue(B1Test.allFinite(tiny.frequencies + tiny.confidence + tiny.rmsDb))
    }

    func testNonFiniteInput() {
        var x = B1Test.synth(duration: 1.0, sampleRate: sr, sawtooth: true) { _ in 200 }
        x[1000] = .nan
        x[20_000] = .infinity
        let t = PitchDetector.analyze(x, sampleRate: sr)
        XCTAssertTrue(B1Test.allFinite(t.frequencies + t.confidence + t.rmsDb))
        XCTAssertGreaterThan(t.frequencies.filter { $0 > 0 }.count, t.frameCount / 2)
    }

    func testSineAccuracy() {
        for f0 in [82.41, 110.0, 220.0, 440.0, 659.26, 987.77] {
            let x = B1Test.synth(duration: 1.0, sampleRate: sr, sawtooth: false) { _ in f0 }
            let track = PitchDetector.analyze(x, sampleRate: sr)
            let err = maxErrorCents(track, from: 0.05, to: 0.95) { _ in f0 }
            print(String(format: "[B1] 正弦 %.1f Hz：最大误差 %.2f 音分", f0, err))
            XCTAssertLessThan(err, 5, "正弦 \(f0) Hz")
        }
    }

    func testSawtoothAccuracy() {
        for f0 in [98.0, 196.0, 392.0, 784.0] {
            let x = B1Test.synth(duration: 1.0, sampleRate: sr, sawtooth: true) { _ in f0 }
            let track = PitchDetector.analyze(x, sampleRate: sr)
            let err = maxErrorCents(track, from: 0.05, to: 0.95) { _ in f0 }
            print(String(format: "[B1] 锯齿 %.1f Hz：最大误差 %.2f 音分", f0, err))
            XCTAssertLessThan(err, 5, "锯齿 \(f0) Hz")
            XCTAssertGreaterThan(track.confidence[track.frameCount / 2], 0.9)
        }
    }

    func testVibratoSawtooth() {
        // 5.5 Hz、±40 音分颤音
        let truth: (Double) -> Double = { t in 330 * pow(2, (40.0 / 1200) * sin(2 * Double.pi * 5.5 * t)) }
        let x = B1Test.synth(duration: 2.0, sampleRate: sr, sawtooth: true, freq: truth)
        let track = PitchDetector.analyze(x, sampleRate: sr)
        let err = maxErrorCents(track, from: 0.05, to: 1.95, truth: truth)
        print(String(format: "[B1] 颤音锯齿：最大误差 %.2f 音分", err))
        XCTAssertLessThan(err, 5)
    }

    func testGlide() {
        // 2 秒内从 220 Hz 指数滑到 440 Hz
        let truth: (Double) -> Double = { t in 220 * pow(2, t / 2) }
        let x = B1Test.synth(duration: 2.0, sampleRate: sr, sawtooth: true, freq: truth)
        let track = PitchDetector.analyze(x, sampleRate: sr)
        let err = maxErrorCents(track, from: 0.05, to: 1.95, truth: truth)
        print(String(format: "[B1] 滑音 220→440 Hz：最大误差 %.2f 音分", err))
        XCTAssertLessThan(err, 5)
        // 线性（按 Hz）滑音，正弦
        let lin: (Double) -> Double = { t in 220 + 110 * t }
        let y = B1Test.synth(duration: 2.0, sampleRate: sr, sawtooth: false, freq: lin)
        let t2 = PitchDetector.analyze(y, sampleRate: sr)
        let err2 = maxErrorCents(t2, from: 0.05, to: 1.95, truth: lin)
        print(String(format: "[B1] 线性滑音正弦：最大误差 %.2f 音分", err2))
        XCTAssertLessThan(err2, 5)
    }

    func testNoisySawtooth() {
        let f0 = 247.0
        let tone = B1Test.synth(duration: 1.5, sampleRate: sr, sawtooth: true) { _ in f0 }
        let nz = B1Test.noise(count: tone.count, rms: B1Test.rms(tone) * pow(10, -30.0 / 20))
        let x = zip(tone, nz).map { $0 + $1 }
        let track = PitchDetector.analyze(x, sampleRate: sr)
        let err = maxErrorCents(track, from: 0.05, to: 1.45) { _ in f0 }
        print(String(format: "[B1] 锯齿 + -30 dB 噪声：最大误差 %.2f 音分", err))
        XCTAssertLessThan(err, 5)
    }

    func testDCOffsetAndRumble() {
        let f0 = 180.0
        let tone = B1Test.synth(duration: 1.0, sampleRate: sr, sawtooth: true) { _ in f0 }
        let x = tone.enumerated().map { i, v in v + 0.1 + 0.05 * Float(sin(2 * Double.pi * 25 * Double(i) / 44_100)) }
        let track = PitchDetector.analyze(x, sampleRate: sr)
        let err = maxErrorCents(track, from: 0.05, to: 0.95) { _ in f0 }
        XCTAssertLessThan(err, 5)
    }

    func testVoicingSegments() {
        // [静音 0.4][锯齿 200 Hz 0.6][静音 0.4][纯噪声 0.6][锯齿 300 Hz 0.6][静音 0.3]
        var x: [Float] = []
        var spans: [(kind: String, t0: Double, t1: Double, f: Double)] = []
        func add(_ kind: String, _ dur: Double, _ f: Double = 0) {
            let t0 = Double(x.count) / sr
            switch kind {
            case "tone": x += B1Test.synth(duration: dur, sampleRate: sr, sawtooth: true) { _ in f }
            case "noise": x += B1Test.noise(count: Int(dur * sr), rms: 0.05)
            default: x += [Float](repeating: 0, count: Int(dur * sr))
            }
            spans.append((kind, t0, Double(x.count) / sr, f))
        }
        add("silence", 0.4); add("tone", 0.6, 200); add("silence", 0.4)
        add("noise", 0.6); add("tone", 0.6, 300); add("silence", 0.3)
        let track = PitchDetector.analyze(x, sampleRate: sr)
        let margin = 0.04
        var wrong = 0, checked = 0
        for i in 0..<track.frameCount {
            let t = track.time(ofFrame: i)
            guard let s = spans.first(where: { t >= $0.t0 + margin && t <= $0.t1 - margin }) else { continue }
            checked += 1
            let f = Double(track.frequencies[i])
            if s.kind == "tone" {
                if f <= 0 || abs(B1Test.cents(f, s.f)) > 5 { wrong += 1 }
            } else if f > 0 {
                wrong += 1
            }
        }
        print("[B1] 有声/无声段：检查 \(checked) 帧，错误 \(wrong) 帧")
        XCTAssertEqual(wrong, 0)
        // 电平：静音段 -120，音调段合理
        let mid = track.frame(atTime: 0.7)
        XCTAssertGreaterThan(track.rmsDb[mid], -30)
        XCTAssertEqual(track.rmsDb[track.frame(atTime: 0.2)], -120)
    }

    func testOtherSampleRates() {
        for rate in [48_000.0, 96_000.0] {
            let f0 = 220.0
            let x = B1Test.synth(duration: 1.0, sampleRate: rate, sawtooth: true) { _ in f0 }
            let track = PitchDetector.analyze(x, sampleRate: rate)
            XCTAssertEqual(track.hopSize, PitchDetector.defaultHopSize(sampleRate: rate))
            XCTAssertEqual(track.frameCount, x.count / track.hopSize + 1)
            let err = maxErrorCents(track, from: 0.05, to: 0.95) { _ in f0 }
            print(String(format: "[B1] %.0f Hz 采样率：最大误差 %.2f 音分", rate, err))
            XCTAssertLessThan(err, 5)
        }
    }

    func testProgressCallback() {
        let x = B1Test.synth(duration: 3.0, sampleRate: sr, sawtooth: true) { _ in 200 }
        var values: [Double] = []
        let lock = NSLock()
        _ = PitchDetector.analyze(x, sampleRate: sr) { p in
            lock.lock(); values.append(p); lock.unlock()
        }
        XCTAssertFalse(values.isEmpty)
        XCTAssertEqual(values.last ?? 0, 1, accuracy: 1e-9)
        XCTAssertLessThanOrEqual(values.count, 60, "进度回调要降频")
        for (a, b) in zip(values, values.dropFirst()) { XCTAssertLessThanOrEqual(a, b + 1e-12) }
        XCTAssertTrue(values.allSatisfy { $0 >= 0 && $0 <= 1 })
    }

    /// 真实素材：与 PitchNet 的 rawF0Hz 对比
    func testRealVocalAgainstPitchNet() throws {
        let (x, rate) = try B1Test.requireMono("Vocal.wav")
        let ref = try B1Test.requireReference()
        let t0 = Date()
        let track = PitchDetector.analyze(x, sampleRate: rate)
        let dt = Date().timeIntervalSince(t0)
        XCTAssertTrue(B1Test.allFinite(track.frequencies + track.confidence + track.rmsDb))

        // 在参考时间点上对我们的曲线做对数插值
        func ours(at t: Double) -> Double {
            let p = t * rate / Double(track.hopSize)
            let i = Int(floor(p)), fr = p - Double(i)
            guard i >= 0, i + 1 < track.frameCount else { return 0 }
            let a = Double(track.frequencies[i]), b = Double(track.frequencies[i + 1])
            if a > 0 && b > 0 { return exp2(log2(a) * (1 - fr) + log2(b) * fr) }
            return fr < 0.5 ? a : b
        }
        // 时间轴对齐：在 ±20 ms 内找偏差最小的偏移
        var best = (offset: 0.0, bad: 1.0, both: 0, meanAbs: 0.0, octave: 0)
        for offMs in stride(from: -20.0, through: 20.0, by: 1.0) {
            var both = 0, bad = 0, oct = 0
            var sumAbs = 0.0
            for (k, f) in ref.rawF0Hz.enumerated() where f > 0 {
                let m = ours(at: Double(k) * ref.hopSeconds + offMs / 1000)
                guard m > 0 else { continue }
                both += 1
                let c = abs(B1Test.cents(m, f))
                if c > 50 { bad += 1 } else { sumAbs += c }
                if abs(c - 1200) < 100 { oct += 1 }
            }
            let ratio = Double(bad) / Double(max(1, both))
            if ratio < best.bad { best = (offMs, ratio, both, sumAbs / Double(max(1, both - bad)), oct) }
        }
        let voicedRatio = Double(track.frequencies.filter { $0 > 0 }.count) / Double(track.frameCount)
        print(String(format: "[B1] Vocal.wav 音高：耗时 %.3f s，有声比例 %.1f%%；与 PitchNet 对齐偏移 %.0f ms，双方都有声 %d 帧，偏差 > 50 音分 %.2f%%，八度错 %d 帧，其余平均偏差 %.1f 音分",
                     dt, voicedRatio * 100, best.offset, best.both, best.bad * 100, best.octave, best.meanAbs))
        XCTAssertGreaterThan(best.both, 4000)
        XCTAssertLessThan(best.bad, 0.03)

        // 有声段内部不应有大量八度跳变
        var jumps = 0, pairs = 0
        for i in 1..<track.frameCount where track.frequencies[i] > 0 && track.frequencies[i - 1] > 0 {
            pairs += 1
            if abs(B1Test.cents(Double(track.frequencies[i]), Double(track.frequencies[i - 1]))) > 900 { jumps += 1 }
        }
        print("[B1] 相邻有声帧跳变 > 9 半音：\(jumps) / \(pairs)")
        XCTAssertLessThan(Double(jumps) / Double(max(1, pairs)), 0.002)
    }
}
