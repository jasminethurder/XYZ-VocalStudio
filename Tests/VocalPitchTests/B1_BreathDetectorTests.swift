import XCTest
import VocalPitch

final class B1_BreathDetectorTests: XCTestCase {
    let sr = 44_100.0

    /// 合成：歌声（锯齿）+ 乐句间的噪声换气 + 句前的齿音 + 最后一句之后的噪声
    private func syntheticTake() -> (samples: [Float], breath: (Double, Double)) {
        let total = Int(4.6 * sr)
        var x = B1Test.noise(count: total, rms: pow(10, -80.0 / 20), seed: 99)     // 很低的底噪
        func put(_ y: [Float], at t: Double) {
            let s = Int(t * sr)
            for i in 0..<y.count where s + i < x.count { x[s + i] += y[i] }
        }
        func env(_ y: [Float], fade: Double) -> [Float] {
            let f = Int(fade * sr)
            return y.enumerated().map { i, v in
                let a = min(1, Double(i) / Double(f), Double(y.count - 1 - i) / Double(f))
                return v * Float(max(0, a))
            }
        }
        // 三句歌
        put(env(B1Test.synth(duration: 1.0, sampleRate: sr, sawtooth: true) { _ in 220 }, fade: 0.02), at: 0.3)
        put(env(B1Test.synth(duration: 1.0, sampleRate: sr, sawtooth: true) { _ in 247 }, fade: 0.02), at: 1.85)
        put(env(B1Test.synth(duration: 0.8, sampleRate: sr, sawtooth: true) { _ in 262 }, fade: 0.02), at: 3.2)
        // 换气：1–4 kHz 的带通噪声，约 -35 dBFS，350 ms
        var breath = B1Test.noise(count: Int(0.35 * sr), rms: 0.05, seed: 3)
        breath = B1Test.biquad(breath, sampleRate: sr, type: "bp", freq: 2000, q: 0.6)
        let scale = pow(10, -35.0 / 20) / B1Test.rms(breath)
        put(env(breath.map { $0 * scale }, fade: 0.06), at: 1.45)
        // 齿音：6 kHz 以上的噪声，100 ms，紧贴第三句开头
        var s = B1Test.noise(count: Int(0.1 * sr), rms: 0.05, seed: 5)
        s = B1Test.biquad(B1Test.biquad(s, sampleRate: sr, type: "hp", freq: 6000, q: 0.7), sampleRate: sr, type: "hp", freq: 6000, q: 0.7)
        let sScale = pow(10, -30.0 / 20) / B1Test.rms(s)
        put(env(s.map { $0 * sScale }, fade: 0.01), at: 3.10)
        // 最后一句之后的噪声（后面没有句子，不算换气）
        var tail = B1Test.noise(count: Int(0.3 * sr), rms: 0.05, seed: 8)
        tail = B1Test.biquad(tail, sampleRate: sr, type: "bp", freq: 2000, q: 0.6)
        let tScale = pow(10, -35.0 / 20) / B1Test.rms(tail)
        put(env(tail.map { $0 * tScale }, fade: 0.05), at: 4.15)
        return (x, (1.45, 1.80))
    }

    func testSyntheticBreathDetected() {
        let (x, truth) = syntheticTake()
        let track = PitchDetector.analyze(x, sampleRate: sr)
        let breaths = BreathDetector.detect(samples: x, sampleRate: sr, track: track)
        for b in breaths {
            print(String(format: "[B1] 合成素材换气：%.3f–%.3f s，置信度 %.2f", Double(b.startSample) / sr, Double(b.endSample) / sr, b.confidence))
        }
        XCTAssertEqual(breaths.count, 1, "应只检出一处换气（齿音、尾巴噪声都不算）")
        guard let b = breaths.first else { return }
        let a = Double(b.startSample) / sr, e = Double(b.endSample) / sr
        let inter = max(0, min(e, truth.1) - max(a, truth.0))
        let union = max(e, truth.1) - min(a, truth.0)
        XCTAssertGreaterThan(inter / union, 0.6, "与真实换气区间的重合度")
        XCTAssertGreaterThan(b.confidence, 0.3)
        XCTAssertLessThanOrEqual(b.confidence, 1)
        assertNoVoicedOverlap(breaths, track)
    }

    private func assertNoVoicedOverlap(_ breaths: [BreathRegion], _ track: PitchTrack, file: StaticString = #filePath, line: UInt = #line) {
        for (k, b) in breaths.enumerated() {
            XCTAssertLessThan(b.startSample, b.endSample, file: file, line: line)
            if k > 0 { XCTAssertGreaterThanOrEqual(b.startSample, breaths[k - 1].endSample, "区间不重叠、按时间排序", file: file, line: line) }
            // 区间内不应有有声帧（帧中心落在区间里）
            let f0 = Int((Double(b.startSample) / Double(track.hopSize)).rounded(.up))
            let f1 = Int((Double(b.endSample) / Double(track.hopSize)).rounded(.down))
            if f1 >= f0 {
                for i in f0...f1 where i < track.frameCount {
                    XCTAssertFalse(track.isVoiced(i), "换气区间碰到了有声帧 \(i)", file: file, line: line)
                }
            }
        }
    }

    func testNoBreathsInSilenceOrPureTone() {
        let silent = [Float](repeating: 0, count: Int(2 * sr))
        let t1 = PitchDetector.analyze(silent, sampleRate: sr)
        XCTAssertTrue(BreathDetector.detect(samples: silent, sampleRate: sr, track: t1).isEmpty)
        let tone = B1Test.synth(duration: 2, sampleRate: sr, sawtooth: true) { _ in 200 }
        let t2 = PitchDetector.analyze(tone, sampleRate: sr)
        XCTAssertTrue(BreathDetector.detect(samples: tone, sampleRate: sr, track: t2).isEmpty)
        XCTAssertTrue(BreathDetector.detect(samples: [], sampleRate: sr, track: t1).isEmpty)
    }

    // MARK: - apply

    func testApplyIdentityCases() {
        let x = B1Test.noise(count: 50_000, rms: 0.1)
        let r = [BreathRegion(startSample: 10_000, endSample: 30_000, confidence: 1)]
        XCTAssertEqual(BreathDetector.apply(x, sampleRate: sr, breaths: r, reductionDb: 0), x)
        XCTAssertEqual(BreathDetector.apply(x, sampleRate: sr, breaths: [], reductionDb: 6), x)
    }

    func testApplyGainAndFades() {
        let x = [Float](repeating: 0.5, count: 50_000)
        let r = [BreathRegion(startSample: 10_000, endSample: 30_000, confidence: 1)]
        let y = BreathDetector.apply(x, sampleRate: sr, breaths: r, reductionDb: 6)
        XCTAssertEqual(y.count, x.count)
        // 区间外逐样本不变
        for i in 0..<10_000 { XCTAssertEqual(y[i], x[i]) }
        for i in 30_000..<50_000 { XCTAssertEqual(y[i], x[i]) }
        // 渐变之后是满衰减
        let g = Float(pow(10, -6.0 / 20))
        let fade = Int(0.02 * sr)
        for i in (10_000 + fade)..<(30_000 - fade) { XCTAssertEqual(y[i], 0.5 * g, accuracy: 1e-6) }
        // 渐变单调、平滑（相邻样本增益变化很小）
        for i in 10_000..<(10_000 + fade) {
            XCTAssertLessThanOrEqual(y[i + 1], y[i] + 1e-7)
            XCTAssertLessThan(abs(y[i + 1] - y[i]), 0.001)
        }
        for i in (30_000 - fade)..<29_999 { XCTAssertGreaterThanOrEqual(y[i + 1], y[i] - 1e-7) }
        XCTAssertTrue(B1Test.allFinite(y))
    }

    func testApplyEdgeCases() {
        let x = [Float](repeating: 0.5, count: 30_000)
        // 越界、很短、置信度低
        let r = [BreathRegion(startSample: -500, endSample: 300, confidence: 1),
                 BreathRegion(startSample: 5_000, endSample: 5_100, confidence: 1),
                 BreathRegion(startSample: 20_000, endSample: 40_000, confidence: 0)]
        let y = BreathDetector.apply(x, sampleRate: sr, breaths: r, reductionDb: 12)
        XCTAssertEqual(y.count, x.count)
        XCTAssertTrue(B1Test.allFinite(y))
        XCTAssertTrue(y.allSatisfy { $0 <= 0.5 && $0 > 0 })
        XCTAssertEqual(y[4_000], 0.5)
        XCTAssertLessThan(y[5_050], 0.5)
        // 置信度 0 的区间减一半（6 dB）
        XCTAssertEqual(y[25_000], 0.5 * Float(pow(10, -6.0 / 20)), accuracy: 1e-5)
    }

    /// 真实素材：与之前人工标出的 23 处换气对比
    func testRealVocalBreaths() throws {
        let (x, rate) = try B1Test.requireMono("Vocal.wav")
        let markers = try B1Test.requireBreathMarkers()
        let track = PitchDetector.analyze(x, sampleRate: rate)
        let t0 = Date()
        let breaths = BreathDetector.detect(samples: x, sampleRate: rate, track: track)
        let dt = Date().timeIntervalSince(t0)
        assertNoVoicedOverlap(breaths, track)
        var hit = Set<Int>()
        var extra = 0
        var lines: [String] = []
        for b in breaths {
            let a = Double(b.startSample) / rate, e = Double(b.endSample) / rate
            let m = markers.indices.filter { min(e, markers[$0].1) - max(a, markers[$0].0) > 0.02 }
            m.forEach { hit.insert($0) }
            if m.isEmpty { extra += 1 }
            lines.append(String(format: "%.2f–%.2f%@", a, e, m.isEmpty ? "(未标)" : ""))
        }
        let missed = markers.indices.filter { !hit.contains($0) }.map { String(format: "%.2f–%.2f", markers[$0].0, markers[$0].1) }
        print(String(format: "[B1] Vocal.wav 换气：检出 %d 处（耗时 %.3f s），人工标记 %d 处，重合 %d 处，未标的检出 %d 处；漏掉：%@",
                     breaths.count, dt, markers.count, hit.count, extra, missed.joined(separator: " ")))
        print("[B1] 检出列表：" + lines.joined(separator: " "))
        XCTAssertEqual(markers.count, 23)
        XCTAssertGreaterThanOrEqual(hit.count, 18)
        XCTAssertLessThanOrEqual(extra, 5)
        XCTAssertGreaterThanOrEqual(breaths.count, 15)
        XCTAssertLessThanOrEqual(breaths.count, 40)
    }
}
