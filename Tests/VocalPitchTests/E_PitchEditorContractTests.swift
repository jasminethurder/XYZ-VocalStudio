import XCTest
@testable import VocalPitch

/// 【E】音高编辑器依赖的约定：音块画在 correctedCenter 的位置、红色曲线来自 correctedMidiCurve，
/// 两者必须一致（拖动音块后曲线跟着走）；手动目标默认完全对准；bypass / 总开关关闭时音块停在原位。
final class E_PitchEditorContractTests: XCTestCase {
    private let hopSize = 256
    private let sr = 44100.0

    /// 三个平直的音（中间有无声间隙），音高带一点点抖动
    private func makeAnalysis(_ pitches: [Double] = [60.3, 63.8, 66.6]) -> VocalAnalysis {
        let hop = Double(hopSize) / sr
        let noteFrames = Int(0.6 / hop), gapFrames = Int(0.25 / hop)
        var freqs: [Float] = Array(repeating: 0, count: gapFrames)
        var notes: [Note] = []
        for (k, m) in pitches.enumerated() {
            let start = freqs.count
            for i in 0..<noteFrames {
                let jitter = 0.01 * sin(Double(i) * 0.7)
                freqs.append(Float(PitchMath.midiToHz(m + jitter)))
            }
            notes.append(Note(id: k, startFrame: start, endFrame: start + noteFrames, detectedMidi: m))
            freqs.append(contentsOf: Array(repeating: 0, count: gapFrames))
        }
        let n = freqs.count
        let track = PitchTrack(sampleRate: sr, hopSize: hopSize, frequencies: freqs,
                               confidence: freqs.map { $0 > 0 ? 0.9 : 0 }, rmsDb: freqs.map { $0 > 0 ? -20 : -80 })
        XCTAssertEqual(track.frameCount, n)
        return VocalAnalysis(track: track, notes: notes, detectedKey: MusicalKey(tonic: 8, scale: .major),
                             breaths: [], activeRMSDb: -20, peakDb: -6)
    }

    private var abMajor: PitchCorrectionSettings {
        var s = PitchCorrectionSettings()
        s.key = MusicalKey(tonic: 8, scale: .major)
        s.centerAmount = 0.5
        s.driftAmount = 0.15
        return s
    }

    func testAutoTargetIsNearestNoteInKey() {
        let a = makeAnalysis()
        let s = abMajor
        // 60.3 → C(60)；63.8 → E♭(63) 还是 F(65)？E♭ 更近；66.6 → G(67)（G♭ 不在降 A 大调里）
        XCTAssertEqual(PitchCorrector.noteTarget(a.notes[0], settings: s, edit: nil), 60)
        XCTAssertEqual(PitchCorrector.noteTarget(a.notes[1], settings: s, edit: nil), 63)
        XCTAssertEqual(PitchCorrector.noteTarget(a.notes[2], settings: s, edit: nil), 67)
        XCTAssertEqual(PitchCorrector.correctedCenter(a.notes[0], settings: s, edit: nil), 60.15, accuracy: 1e-9)
    }

    func testManualTargetCentersFullyByDefault() {
        let a = makeAnalysis()
        let s = abMajor
        let e = NoteEdit(targetMidi: 62)
        XCTAssertEqual(PitchCorrector.noteTarget(a.notes[0], settings: s, edit: e), 62)
        XCTAssertEqual(PitchCorrector.correctedCenter(a.notes[0], settings: s, edit: e), 62, accuracy: 1e-9,
                       "拖动音块后音块应该正好落在新目标上")
        let e2 = NoteEdit(targetMidi: 62, centerAmount: 0.5)
        XCTAssertEqual(PitchCorrector.correctedCenter(a.notes[0], settings: s, edit: e2), 61.15, accuracy: 1e-9)
    }

    func testBypassAndDisabledStayAtDetected() {
        let a = makeAnalysis()
        var s = abMajor
        XCTAssertEqual(PitchCorrector.correctedCenter(a.notes[1], settings: s, edit: NoteEdit(targetMidi: 70, bypass: true)), 63.8, accuracy: 1e-9)
        s.enabled = false
        XCTAssertEqual(PitchCorrector.correctedCenter(a.notes[1], settings: s, edit: nil), 63.8, accuracy: 1e-9)
    }

    func testHardModeCentersFully() {
        let a = makeAnalysis()
        var s = abMajor
        s.style = .hard
        XCTAssertEqual(PitchCorrector.correctedCenter(a.notes[2], settings: s, edit: nil), 67, accuracy: 1e-9)
    }

    func testCurveAlignedWithTrackAndSilentWhereUnvoiced() {
        let a = makeAnalysis()
        let curve = PitchCorrector.correctedMidiCurve(analysis: a, settings: abMajor, edits: [:])
        XCTAssertEqual(curve.count, a.track.frameCount, "曲线要和分析帧一一对应")
        for i in 0..<curve.count {
            if a.track.isVoiced(i) {
                XCTAssertTrue(curve[i].isFinite, "有声帧 \(i) 应该有值")
            } else {
                XCTAssertTrue(curve[i].isNaN, "无声帧 \(i) 应该是 .nan（编辑器在这里断开曲线）")
            }
        }
    }

    /// 音块位置（correctedCenter）和红色曲线在音符中段的平均值要一致，拖动后也一样
    func testBlockAndCurveAgree() {
        let a = makeAnalysis()
        let s = abMajor
        for edits in [[Int: NoteEdit](), [1: NoteEdit(targetMidi: 65)], [2: NoteEdit(targetMidi: 68.3)]] {
            let curve = PitchCorrector.correctedMidiCurve(analysis: a, settings: s, edits: edits)
            for n in a.notes {
                let len = n.endFrame - n.startFrame
                let mid = (n.startFrame + len / 3)..<(n.endFrame - len / 3)
                let vals = mid.map { Double(curve[$0]) }.filter(\.isFinite)
                XCTAssertFalse(vals.isEmpty)
                let mean = vals.reduce(0, +) / Double(vals.count)
                let block = PitchCorrector.correctedCenter(n, settings: s, edit: edits[n.id])
                XCTAssertEqual(mean, block, accuracy: 0.1,
                               "音 \(n.id)（修改 \(String(describing: edits[n.id]))）：曲线中段 \(mean)，音块 \(block)")
            }
        }
    }
}
