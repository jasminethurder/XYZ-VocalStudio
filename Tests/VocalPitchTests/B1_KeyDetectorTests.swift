import XCTest
import VocalPitch

final class B1_KeyDetectorTests: XCTestCase {
    let sr = 44_100.0
    let hop = 256

    /// 由 (MIDI, 拍数) 序列造音符（每拍 0.25 s；拍数为负表示休止）和对应的音高轨
    private func melody(_ events: [(Double, Double)], centsOffset: Double = 0) -> ([Note], PitchTrack) {
        let beat = 0.25
        let fd = Double(hop) / sr
        var notes: [Note] = []
        var t = 0.2
        var spans: [(Int, Int, Double)] = []
        for (m, beats) in events {
            let dur = abs(beats) * beat
            if beats > 0 {
                let a = Int((t / fd).rounded()), b = Int(((t + dur - 0.02) / fd).rounded())
                spans.append((a, b, m + centsOffset / 100))
            }
            t += dur
        }
        let n = Int((t + 0.3) / fd) + 1
        var f = [Float](repeating: 0, count: n)
        var r = [Float](repeating: -120, count: n)
        let c = [Float](repeating: 0.9, count: n)
        for s in spans {
            notes.append(Note(id: notes.count, startFrame: s.0, endFrame: s.1, detectedMidi: s.2))
            for i in s.0..<min(n, s.1) {
                f[i] = Float(PitchMath.midiToHz(s.2))
                r[i] = -18
            }
        }
        return (notes, PitchTrack(sampleRate: sr, hopSize: hop, frequencies: f, confidence: c, rmsDb: r))
    }

    /// 大调旋律（音级相对主音的半音数，拍数），首尾落在主音
    private func majorTune(tonic: Int) -> [(Double, Double)] {
        let base = 60.0 + Double(tonic)
        let degrees: [(Double, Double)] = [
            (0, 2), (2, 1), (4, 1), (5, 1), (7, 2), (9, 1), (7, 1), (4, 1), (2, 1), (0, 3), (0, -2),
            (4, 1), (7, 1), (12, 2), (11, 1), (9, 1), (7, 2), (5, 1), (4, 1), (2, 1), (0, 4),
        ]
        return degrees.map { ($0.1 > 0 ? base + $0.0 : 0, $0.1) }
    }

    /// 小调旋律（自然小调 + 和声小调的导音），首尾落在主音
    private func minorTune(tonic: Int) -> [(Double, Double)] {
        let base = 57.0 + Double(tonic - 9)
        let degrees: [(Double, Double)] = [
            (0, 2), (3, 1), (7, 2), (5, 1), (3, 1), (2, 1), (0, 2), (0, -2),
            (7, 1), (8, 1), (11, 1), (12, 2), (10, 1), (8, 1), (7, 2), (3, 1), (2, 1), (0, 4),
        ]
        return degrees.map { ($0.1 > 0 ? base + $0.0 : 0, $0.1) }
    }

    func testCMajorScaleMelody() {
        let (notes, track) = melody(majorTune(tonic: 0))
        let key = KeyDetector.detect(notes: notes, track: track)
        print("[B1] C 大调旋律 → \(key.displayName)")
        XCTAssertEqual(key, MusicalKey(tonic: 0, scale: .major))
    }

    func testAMinorScaleMelody() {
        let (notes, track) = melody(minorTune(tonic: 9))
        let key = KeyDetector.detect(notes: notes, track: track)
        let r = KeyDetector.ranked(notes: notes, track: track)
        print("[B1] A 小调旋律 → \(key.displayName)；前三：" + r.prefix(3).map { "\($0.key.displayName) \(String(format: "%.3f", $0.score))" }.joined(separator: "，"))
        XCTAssertEqual(key, MusicalKey(tonic: 9, scale: .minor))
    }

    func testAllTwentyFourKeys() {
        for tonic in 0..<12 {
            let (mn, mt) = melody(majorTune(tonic: tonic))
            XCTAssertEqual(KeyDetector.detect(notes: mn, track: mt), MusicalKey(tonic: tonic, scale: .major), "大调 \(tonic)")
            let (nn, nt) = melody(minorTune(tonic: tonic))
            XCTAssertEqual(KeyDetector.detect(notes: nn, track: nt), MusicalKey(tonic: tonic, scale: .minor), "小调 \(tonic)")
        }
    }

    func testDetuneRobustness() {
        // 整体偏高 35 音分 / 偏低 40 音分也能认对
        for off in [35.0, -40.0] {
            let (notes, track) = melody(majorTune(tonic: 8), centsOffset: off)
            XCTAssertEqual(KeyDetector.detect(notes: notes, track: track), MusicalKey(tonic: 8, scale: .major), "偏移 \(off) 音分")
        }
    }

    func testRankedOrderAndEmpty() {
        let (notes, track) = melody(majorTune(tonic: 2))
        let r = KeyDetector.ranked(notes: notes, track: track)
        XCTAssertEqual(r.count, 24)
        XCTAssertEqual(Set(r.map(\.key)).count, 24)
        for (a, b) in zip(r, r.dropFirst()) { XCTAssertGreaterThanOrEqual(a.score, b.score) }
        XCTAssertEqual(r.first?.key, KeyDetector.detect(notes: notes, track: track))

        let empty = PitchTrack(sampleRate: sr, hopSize: hop, frequencies: [0, 0, 0], confidence: [0, 0, 0], rmsDb: [-120, -120, -120])
        XCTAssertEqual(KeyDetector.detect(notes: [], track: empty), .chromatic)
        XCTAssertEqual(KeyDetector.ranked(notes: [], track: empty).count, 24)
    }

    func testFallbackToFramesWithoutNotes() {
        let (_, track) = melody(majorTune(tonic: 5))
        XCTAssertEqual(KeyDetector.detect(notes: [], track: track).tonic, 5)
    }

    /// 真实素材必须认成降 A 大调
    func testRealVocalIsAFlatMajor() throws {
        let (x, rate) = try B1Test.requireMono("Vocal.wav")
        let track = PitchDetector.analyze(x, sampleRate: rate)
        let notes = NoteSegmenter.segment(track)
        let r = KeyDetector.ranked(notes: notes, track: track)
        print("[B1] Vocal.wav 调性排名：" + r.prefix(4).map { "\($0.key.displayName) \(String(format: "%.3f", $0.score))" }.joined(separator: "，"))
        XCTAssertEqual(KeyDetector.detect(notes: notes, track: track), MusicalKey(tonic: 8, scale: .major))
    }
}
