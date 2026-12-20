import XCTest
import VocalPitch

final class B1_NoteSegmenterTests: XCTestCase {
    let sr = 44_100.0
    let hop = 256

    /// 用“每帧的 MIDI 曲线（nil = 无声）”构造音高轨
    private func makeTrack(duration: Double, midi: (Double) -> Double?) -> PitchTrack {
        let n = Int(duration * sr) / hop + 1
        var f = [Float](repeating: 0, count: n)
        var c = [Float](repeating: 0, count: n)
        var r = [Float](repeating: -120, count: n)
        // 轻微的抖动（±5 音分，可复现）
        var seed: UInt64 = 7
        for i in 0..<n {
            let t = Double(i * hop) / sr
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let jitter = (Double(seed >> 11) / Double(1 << 53) - 0.5) * 0.1
            if let m = midi(t) {
                f[i] = Float(PitchMath.midiToHz(m + jitter))
                c[i] = 0.95
                r[i] = -18
            }
        }
        return PitchTrack(sampleRate: sr, hopSize: hop, frequencies: f, confidence: c, rmsDb: r)
    }

    private struct Expected {
        let start: Double
        let end: Double
        let midi: Double
    }

    /// 合成旋律：含颤音、滑音、起音上滑、无声间隙、快速音阶、孤立的短碎片
    private func syntheticMelody() -> (PitchTrack, [Expected]) {
        let expected: [Expected] = [
            Expected(start: 0.10, end: 0.60, midi: 60),   // A 平稳
            Expected(start: 0.70, end: 1.50, midi: 64),   // B 5.5 Hz ±0.8 半音颤音
            Expected(start: 1.50, end: 2.00, midi: 62),   // C 与 B 之间 60 ms 滑音
            Expected(start: 2.015, end: 2.50, midi: 67),  // D 15 ms 小间隙后，起音 80 ms 从 65 上滑
            Expected(start: 2.80, end: 3.30, midi: 57),   // E 4 Hz ±1 半音颤音（不能切开）
            Expected(start: 3.30, end: 3.45, midi: 59),   // F G H 连续快速音阶
            Expected(start: 3.45, end: 3.60, midi: 60),
            Expected(start: 3.60, end: 3.90, midi: 62),
            Expected(start: 4.50, end: 5.00, midi: 55),   // I
        ]
        let track = makeTrack(duration: 5.3) { t in
            switch t {
            case 0.10..<0.60: return 60
            case 0.70..<1.47: return 64 + 0.8 * sin(2 * Double.pi * 5.5 * (t - 0.70))
            case 1.47..<1.53: return 64 + 0.8 * sin(2 * Double.pi * 5.5 * 0.77) * (1.53 - t) / 0.06 - 2 * (t - 1.47) / 0.06
            case 1.53..<2.00: return 62
            case 2.015..<2.095: return 65 + 2 * (t - 2.015) / 0.08
            case 2.095..<2.50: return 67
            case 2.80..<3.30: return 57 + sin(2 * Double.pi * 4 * (t - 2.80))
            case 3.30..<3.45: return 59
            case 3.45..<3.60: return 60
            case 3.60..<3.90: return 62
            case 4.20..<4.23: return 70                    // 孤立 30 ms 碎片：应丢弃
            case 4.50..<5.00: return 55
            default: return nil
            }
        }
        return (track, expected)
    }

    func testSyntheticMelody() {
        let (track, expected) = syntheticMelody()
        let notes = NoteSegmenter.segment(track)
        let fd = track.frameDuration
        for n in notes {
            print(String(format: "[B1] 音符 %d：%.3f–%.3f s  MIDI %.2f", n.id, Double(n.startFrame) * fd, Double(n.endFrame) * fd, n.detectedMidi))
        }
        XCTAssertEqual(notes.count, expected.count, "音符数")
        guard notes.count == expected.count else { return }
        for (n, e) in zip(notes, expected) {
            let s = Double(n.startFrame) * fd, t = Double(n.endFrame) * fd
            XCTAssertEqual(s, e.start, accuracy: 0.03, "音符 \(n.id) 起点")
            XCTAssertEqual(t, e.end, accuracy: 0.03, "音符 \(n.id) 终点")
            XCTAssertEqual(n.detectedMidi, e.midi, accuracy: 0.15, "音符 \(n.id) 音高")
        }
    }

    func testNoteInvariants() {
        let (track, _) = syntheticMelody()
        let notes = NoteSegmenter.segment(track)
        checkInvariants(notes, track)
    }

    private func checkInvariants(_ notes: [Note], _ track: PitchTrack, file: StaticString = #filePath, line: UInt = #line) {
        for (k, n) in notes.enumerated() {
            XCTAssertEqual(n.id, k, "id 按时间顺序从 0 编号", file: file, line: line)
            XCTAssertLessThan(n.startFrame, n.endFrame, file: file, line: line)
            XCTAssertGreaterThanOrEqual(n.startFrame, 0, file: file, line: line)
            XCTAssertLessThanOrEqual(n.endFrame, track.frameCount, file: file, line: line)
            XCTAssertTrue(n.detectedMidi.isFinite, file: file, line: line)
            if k > 0 { XCTAssertGreaterThanOrEqual(n.startFrame, notes[k - 1].endFrame, "音符不重叠", file: file, line: line) }
        }
    }

    func testEmptyAndUnvoiced() {
        let empty = PitchTrack(sampleRate: sr, hopSize: hop, frequencies: [], confidence: [], rmsDb: [])
        XCTAssertTrue(NoteSegmenter.segment(empty).isEmpty)
        let silent = makeTrack(duration: 2) { _ in nil }
        XCTAssertTrue(NoteSegmenter.segment(silent).isEmpty)
    }

    func testReferencePitch() {
        let track = makeTrack(duration: 1) { t in (0.1..<0.9).contains(t) ? 69 : nil }
        let a = NoteSegmenter.segment(track, referenceA4: 440)
        let b = NoteSegmenter.segment(track, referenceA4: 442)
        XCTAssertEqual(a.count, 1)
        XCTAssertEqual(b.count, 1)
        XCTAssertEqual(a[0].detectedMidi - b[0].detectedMidi, 12 * log2(442.0 / 440), accuracy: 0.01)
    }

    func testVibratoNotSplit() {
        // 4–7 Hz、±1 半音以内的颤音（各种起始相位）都不应切开
        for rate in [4.0, 4.5, 5.5, 7.0] {
            for phase in [0.0, 0.5 * Double.pi, Double.pi, 1.5 * Double.pi] {
                let track = makeTrack(duration: 2.2) { t in
                    (0.1..<2.1).contains(t) ? 62 + 0.95 * sin(2 * Double.pi * rate * t + phase) : nil
                }
                let notes = NoteSegmenter.segment(track)
                XCTAssertEqual(notes.count, 1, "\(rate) Hz 颤音（相位 \(phase)）被切开了")
                if let n = notes.first { XCTAssertEqual(n.detectedMidi, 62, accuracy: 0.3) }
            }
        }
        // 延迟出现的颤音（先平稳 300 ms 再开始颤）
        let delayed = makeTrack(duration: 2.0) { t in
            guard (0.1..<1.9).contains(t) else { return nil }
            return t < 0.4 ? 60 : 60 + 0.9 * sin(2 * Double.pi * 5 * (t - 0.4))
        }
        XCTAssertEqual(NoteSegmenter.segment(delayed).count, 1)
    }

    func testStepBetweenVibratoNotes() {
        // 两个带 ±0.7 半音颤音的长音，中间跳 2 个半音 → 两个音
        let track = makeTrack(duration: 2.2) { t in
            switch t {
            case 0.1..<1.0: return 60 + 0.7 * sin(2 * Double.pi * 5.5 * t)
            case 1.0..<2.0: return 62 + 0.7 * sin(2 * Double.pi * 5.5 * t)
            default: return nil
            }
        }
        let notes = NoteSegmenter.segment(track)
        XCTAssertEqual(notes.count, 2)
        guard notes.count == 2 else { return }
        XCTAssertEqual(Double(notes[1].startFrame) * track.frameDuration, 1.0, accuracy: 0.06)
        XCTAssertEqual(notes[0].detectedMidi, 60, accuracy: 0.3)
        XCTAssertEqual(notes[1].detectedMidi, 62, accuracy: 0.3)
    }

    func testBriefNeighborNote() {
        // 58 → 59.4（110 ms 的经过音）→ 58：应切出三个音
        let track = makeTrack(duration: 1.2) { t in
            switch t {
            case 0.1..<0.45: return 58
            case 0.45..<0.56: return 59.4
            case 0.56..<1.0: return 58
            default: return nil
            }
        }
        let notes = NoteSegmenter.segment(track)
        XCTAssertEqual(notes.count, 3)
        if notes.count == 3 { XCTAssertEqual(notes[1].detectedMidi, 59.4, accuracy: 0.1) }
    }

    func testStepsSplitAtTransitionMiddle() {
        // 台阶：60 → 61（1 半音）→ 63，各 300 ms，台阶之间 40 ms 线性过渡
        let track = makeTrack(duration: 1.2) { t in
            switch t {
            case 0.1..<0.38: return 60
            case 0.38..<0.42: return 60 + (t - 0.38) / 0.04
            case 0.42..<0.68: return 61
            case 0.68..<0.72: return 61 + 2 * (t - 0.68) / 0.04
            case 0.72..<1.0: return 63
            default: return nil
            }
        }
        let notes = NoteSegmenter.segment(track)
        let fd = track.frameDuration
        XCTAssertEqual(notes.count, 3)
        guard notes.count == 3 else { return }
        XCTAssertEqual(Double(notes[1].startFrame) * fd, 0.40, accuracy: 0.02)
        XCTAssertEqual(Double(notes[2].startFrame) * fd, 0.70, accuracy: 0.02)
        XCTAssertEqual(notes[0].detectedMidi, 60, accuracy: 0.1)
        XCTAssertEqual(notes[1].detectedMidi, 61, accuracy: 0.1)
        XCTAssertEqual(notes[2].detectedMidi, 63, accuracy: 0.1)
    }

    /// 真实素材：音符数和与 PitchNet 259 个音符的匹配情况
    func testRealVocalNotes() throws {
        let (x, rate) = try B1Test.requireMono("Vocal.wav")
        let ref = try B1Test.requireReference()
        let track = PitchDetector.analyze(x, sampleRate: rate)
        let notes = NoteSegmenter.segment(track)
        checkInvariants(notes, track)
        let fd = track.frameDuration
        var matched = 0
        var diffs: [Double] = []
        for rn in ref.notes {
            var best: Note?
            var bestOverlap = 0.0
            for n in notes {
                let ov = min(Double(n.endFrame) * fd, rn.end) - max(Double(n.startFrame) * fd, rn.start)
                if ov > bestOverlap { bestOverlap = ov; best = n }
            }
            if let b = best, bestOverlap >= 0.5 * min(rn.end - rn.start, Double(b.endFrame - b.startFrame) * fd) {
                matched += 1
                diffs.append(abs(b.detectedMidi - rn.originalMidi) * 100)
            }
        }
        diffs.sort()
        let mean = diffs.reduce(0, +) / Double(max(1, diffs.count))
        let median = diffs.isEmpty ? 0 : diffs[diffs.count / 2]
        let rate0 = Double(matched) / Double(ref.notes.count)
        print(String(format: "[B1] Vocal.wav 音符：%d 个（PitchNet %d 个），按时间重叠匹配 %d 个（%.1f%%），中心音高差 平均 %.1f 音分 / 中位数 %.1f 音分",
                     notes.count, ref.notes.count, matched, rate0 * 100, mean, median))
        XCTAssertGreaterThanOrEqual(notes.count, 200)
        XCTAssertLessThanOrEqual(notes.count, 320)
        XCTAssertGreaterThan(rate0, 0.85)
        XCTAssertLessThan(median, 20)
        XCTAssertLessThan(mean, 35)
    }
}
