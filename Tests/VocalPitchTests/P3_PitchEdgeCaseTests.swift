import XCTest
@testable import VocalPitch

// 【P3】VocalPitch 的边界情况回归：NaN/∞/越界值、空输入、1 帧、0 个音符、损坏的音符范围、A4 到边界。
// 这些在修之前都会让程序直接崩溃（Int(NaN)、a..<b 且 a > b），或者在 release（-Ounchecked）下悄悄越界。

final class P3_PitchEdgeCaseTests: XCTestCase {

    // MARK: 调内最近音

    func testNearestScaleMidiWithNonFiniteInput() {
        let key = MusicalKey(tonic: 8, scale: .major)
        XCTAssertTrue(key.nearestScaleMidi(.nan).isNaN)
        XCTAssertEqual(key.nearestScaleMidi(.infinity), key.nearestScaleMidi(1000))
        XCTAssertEqual(key.nearestScaleMidi(-.infinity), key.nearestScaleMidi(-1000))
        XCTAssertTrue(key.nearestScaleMidi(1e300).isFinite)
        XCTAssertTrue(key.nearestScaleMidi(-1e300).isFinite)
        XCTAssertEqual(key.nearestScaleMidi(60.2), 60)       // C 在 A♭ 大调里
        XCTAssertEqual(MusicalKey.chromatic.nearestScaleMidi(61.6), 62)
    }

    /// 从工程文件解码出来的调性不经过 init，主音可能是负数或 ≥ 12：音级仍然要落在 0...11
    func testKeyWithUnnormalizedTonic() throws {
        let json = #"{"tonic":-13,"scale":"minor"}"#.data(using: .utf8)!
        let k = try JSONDecoder().decode(MusicalKey.self, from: json)
        XCTAssertTrue(k.pitchClasses.allSatisfy { (0..<12).contains($0) }, "\(k.pitchClasses)")
        XCTAssertTrue(k.nearestScaleMidi(60).isFinite)
        XCTAssertFalse(k.displayName.isEmpty)
        let k2 = try JSONDecoder().decode(MusicalKey.self, from: #"{"tonic":29,"scale":"major"}"#.data(using: .utf8)!)
        XCTAssertTrue(k2.pitchClasses.allSatisfy { (0..<12).contains($0) })
        var s = PitchCorrectionSettings()
        s.key = k
        XCTAssertEqual(s.sanitized().key, MusicalKey(tonic: -13, scale: .minor))
        XCTAssertEqual(s.sanitized().key.tonic, 11)
    }

    // MARK: 帧号换算

    func testFrameConversionsClampNonFinite() {
        let t = PitchTrack(sampleRate: 44100, hopSize: 256, frequencies: [Float](repeating: 220, count: 100),
                           confidence: [Float](repeating: 1, count: 100), rmsDb: [Float](repeating: -20, count: 100))
        XCTAssertEqual(t.frame(atTime: .nan), 0)
        XCTAssertEqual(t.frame(atTime: .infinity), 99)
        XCTAssertEqual(t.frame(atTime: -.infinity), 0)
        XCTAssertEqual(t.frame(atTime: 1e300), 99)
        XCTAssertEqual(t.frame(atTime: -5), 0)
        XCTAssertEqual(t.frame(atSample: Int.max), 99)
        XCTAssertEqual(t.frame(atSample: Int.min), 0)
        XCTAssertEqual(t.frame(atTime: t.time(ofFrame: 42)), 42)
        XCTAssertTrue(t.time(ofFrame: Int.max).isFinite)
        let empty = PitchTrack(sampleRate: 44100, hopSize: 256, frequencies: [], confidence: [], rmsDb: [])
        XCTAssertEqual(empty.frame(atTime: 3), 0)
        XCTAssertEqual(empty.frame(atTime: .nan), 0)
        XCTAssertNil(empty.midi(atFrame: 0))
        XCTAssertNil(t.midi(atFrame: -1))
        XCTAssertNil(t.midi(atFrame: 100))
    }

    func testReversedNoteFrameRangeIsEmpty() {
        XCTAssertEqual(Note(id: 0, startFrame: 10, endFrame: 5, detectedMidi: 60).frameRange.count, 0)
        XCTAssertEqual(Note(id: 0, startFrame: 3, endFrame: 7, detectedMidi: 60).frameRange, 3..<7)
    }

    // MARK: 设置夹到合法范围

    func testNoteEditSanitized() {
        let e = NoteEdit(targetMidi: 300, centerAmount: -1, driftAmount: .nan, bypass: true).sanitized()
        XCTAssertEqual(e.targetMidi, 127)
        XCTAssertEqual(e.centerAmount, 0)
        XCTAssertNil(e.driftAmount)
        XCTAssertTrue(e.bypass)
        XCTAssertNil(NoteEdit(targetMidi: .infinity).sanitized().targetMidi)
        XCTAssertEqual(NoteEdit(targetMidi: -4).sanitized().targetMidi, 0)
        XCTAssertTrue(NoteEdit(targetMidi: .nan).sanitized().isEmpty)
        let ok = NoteEdit(targetMidi: 63.25, centerAmount: 0.3, driftAmount: 0.7, bypass: false)
        XCTAssertEqual(ok.sanitized(), ok)
    }

    // MARK: 损坏的音符（超出曲线、首尾颠倒、负数帧号）+ A4 ≠ 440：以前会构造 a..<b（a > b）崩溃

    private func steadyTrack(frames n: Int, midi: Double = 60.3) -> PitchTrack {
        let hz = Float(PitchMath.midiToHz(midi))
        return PitchTrack(sampleRate: 44100, hopSize: 256, frequencies: [Float](repeating: hz, count: n),
                          confidence: [Float](repeating: 1, count: n), rmsDb: [Float](repeating: -20, count: n))
    }

    func testCorruptNotesWithNon440ReferenceDoNotCrash() {
        let n = 200
        let track = steadyTrack(frames: n)
        let notes = [
            Note(id: 0, startFrame: 10, endFrame: 60, detectedMidi: 60.3),
            Note(id: 1, startFrame: 150, endFrame: 120, detectedMidi: 60.3),    // 首尾颠倒
            Note(id: 2, startFrame: 180, endFrame: 400, detectedMidi: 60.3),    // 超出曲线末尾
            Note(id: 3, startFrame: -50, endFrame: 5, detectedMidi: 60.3),      // 负数起点
            Note(id: 4, startFrame: 500, endFrame: 600, detectedMidi: 60.3),    // 完全在曲线之外
            Note(id: 5, startFrame: 70, endFrame: 110, detectedMidi: .nan),     // 音高是 NaN
        ]
        let a = VocalAnalysis(track: track, notes: notes, detectedKey: MusicalKey(tonic: 0, scale: .major), breaths: [],
                              activeRMSDb: -20, peakDb: -6)
        for a4 in [400.0, 432, 442, 480] {
            var s = PitchCorrectionSettings()
            s.referenceA4 = a4
            let edits: [Int: NoteEdit] = [0: NoteEdit(targetMidi: 62), 1: NoteEdit(targetMidi: 127), 4: NoteEdit(targetMidi: 0),
                                          99: NoteEdit(targetMidi: 70)]
            let c = PitchCorrector.correctedMidiCurve(analysis: a, settings: s, edits: edits)
            XCTAssertEqual(c.count, n)
            // 直接调内部的基准判断（损坏音符的范围要先夹住）
            let p = (0..<n).map { track.midi(atFrame: $0, referenceA4: a4) ?? .nan }
            XCTAssertTrue(PitchCorrector.noteBasisOffset(p: p, notes: notes, a4: a4).isFinite)
            let samples = (0..<(n * 256)).map { Float(0.3 * sin(2 * .pi * PitchMath.midiToHz(60.3) * Double($0) / 44100)) }
            let out = VocalTuner.render(samples, sampleRate: 44100, analysis: a, settings: s, edits: edits)
            XCTAssertEqual(out.count, samples.count)
            XCTAssertFalse(out.contains { !$0.isFinite }, "A4 = \(a4)")
        }
    }

    // MARK: 极短输入、0 个音符、1 帧

    func testTinyInputsThroughWholePipeline() {
        let sr = 44100.0
        let inputs: [(String, [Float])] = [
            ("空", []),
            ("1 个样本", [0.5]),
            ("100 个样本", (0..<100).map { Float(sin(Double($0) * 0.2)) }),
            ("1 帧", (0..<256).map { Float(0.3 * sin(Double($0) * 0.06)) }),
            ("300 个样本", (0..<300).map { Float(0.3 * sin(Double($0) * 0.06)) }),
            ("1 秒静音", [Float](repeating: 0, count: 44100)),
            ("0.5 秒正弦", (0..<22050).map { Float(0.3 * sin(2 * .pi * 220 * Double($0) / sr)) }),
            ("含 NaN", (0..<4096).map { $0 % 97 == 0 ? Float.nan : Float(0.2 * sin(Double($0) * 0.05)) }),
        ]
        for (name, x) in inputs {
            let a = VocalAnalyzer.analyze(x, sampleRate: sr)
            XCTAssertEqual(a.track.frequencies.count, a.track.frameCount, name)
            for s in [PitchCorrectionSettings(), { var p = PitchCorrectionSettings(); p.style = .hard; p.referenceA4 = 400; return p }(),
                      { var p = PitchCorrectionSettings(); p.referenceA4 = 480; p.key = .chromatic; return p }()] {
                let edits = Dictionary(uniqueKeysWithValues: a.notes.map { ($0.id, NoteEdit(targetMidi: 127)) })
                let c = PitchCorrector.correctedMidiCurve(analysis: a, settings: s, edits: edits)
                XCTAssertEqual(c.count, a.track.frameCount, name)
                let out = VocalTuner.render(x, sampleRate: sr, analysis: a, settings: s, edits: edits)
                XCTAssertEqual(out.count, x.count, name)
                if !x.contains(where: { $0.isNaN }) {
                    XCTAssertFalse(out.contains { !$0.isFinite }, "\(name)：修音输出有 NaN")
                }
            }
            _ = KeyDetector.detect(notes: a.notes, track: a.track)
        }
    }

    /// 0 个音符（整段都是无声/清音）：修音就是原样输出
    func testZeroNotesRendersUnchanged() {
        let n = 50
        let track = PitchTrack(sampleRate: 44100, hopSize: 256, frequencies: [Float](repeating: 0, count: n),
                               confidence: [Float](repeating: 0, count: n), rmsDb: [Float](repeating: -120, count: n))
        let a = VocalAnalysis(track: track, notes: [], detectedKey: .chromatic, breaths: [], activeRMSDb: -120, peakDb: -120)
        let x = (0..<(n * 256)).map { Float(0.01 * sin(Double($0) * 0.3)) }
        let c = PitchCorrector.correctedMidiCurve(analysis: a, settings: PitchCorrectionSettings(), edits: [3: NoteEdit(targetMidi: 60)])
        XCTAssertEqual(c.count, n)
        XCTAssertTrue(c.allSatisfy { $0.isNaN })
        var s = PitchCorrectionSettings()
        s.breathReductionDb = 0
        let out = VocalTuner.render(x, sampleRate: 44100, analysis: a, settings: s, edits: [:])
        XCTAssertEqual(out.count, x.count)
        XCTAssertFalse(out.contains { !$0.isFinite })
    }
}
