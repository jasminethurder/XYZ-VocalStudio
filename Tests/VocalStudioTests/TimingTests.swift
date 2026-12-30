import XCTest
import VocalPitch
import VocalCore
@testable import VocalStudio

final class TimingTests: R3TestCase {
    let sr = 48000.0
    let original = [0.38, 1.38, 2.28, 3.02, 3.85, 4.66]
    let target = [0.50, 1.30, 2.10, 2.90, 3.70, 4.50]
    let pitches = [57.0, 62, 60, 65, 57, 64]

    func vocal(_ starts: [Double], length: Double = 0.36) -> AudioData {
        var samples = [Float](repeating: 0, count: Int(6 * sr))
        for (i, start) in starts.enumerated() {
            let f = PitchMath.midiToHz(pitches[i])
            let n = Int(sr * length)
            for j in 0..<n {
                let a = 2 * Double.pi * f * Double(j) / sr
                let fade = min(1, Double(min(j, n - j - 1)) / (0.01 * sr))
                samples[Int(start * sr) + j] = Float(fade * (0.42 * sin(a) + 0.12 * sin(2*a) + 0.07 * sin(3*a)))
            }
        }
        return AudioData(mono: samples, sampleRate: sr)
    }

    func times(_ samples: [Float]) -> [Double] {
        target.map { t in
            let low = Int((t - 0.26) * sr), high = Int((t + 0.26) * sr)
            let first = (low..<high).first { abs(samples[$0]) > 0.09 } ?? 0
            return Double(first) / sr
        }
    }

    func testAlignEarlyLateAndDifferentDurations() throws {
        let voice = vocal(original), reference = vocal(target, length: 0.46)
        let analysis = VocalAnalyzer.analyze(voice.mono(), sampleRate: sr)
        let guide = TimingReference.analyze(reference, name: "节奏")
        var timing = TimingSettings()
        timing.align(analysis, to: guide)
        XCTAssertEqual(timing.matches.count, 6)
        let pitch = PitchCorrectionSettings(enabled: false, breathReductionDb: 0)
        let input = voice.mono()
        func tuned() -> [Float] {
            VocalTuner.render(input, sampleRate: sr, analysis: analysis, settings: pitch, edits: [:], timing: timing)
        }
        let partial = times(tuned())
        timing.strength = 1
        let result = tuned()
        let actual = times(result)
        print("合成六音", original, "60%", partial, "100%", actual)
        for i in target.indices {
            XCTAssertEqual(partial[i], original[i] + (target[i] - original[i]) * 0.6, accuracy: 0.025)
            XCTAssertEqual(actual[i], target[i], accuracy: 0.025)
            let tail = (Int((target[i]+0.2)*sr)..<Int((target[i]+0.59)*sr)).last { abs(result[$0]) > 0.09 } ?? 0
            XCTAssertEqual(Double(tail)/sr, target[i]+0.46, accuracy: 0.025)
        }
        XCTAssertEqual(result.count, input.count)
        XCTAssertTrue(result.allSatisfy(\.isFinite))
        let range = Int(0.55 * sr)..<Int(0.86 * sr)
        let cycles = range.filter { result[$0-1] <= 0 && result[$0] > 0 }.count
        XCTAssertEqual(Double(cycles)/0.31, 220, accuracy: 4)
        timing.strength = 0
        XCTAssertEqual(tuned(), input)
        timing.strength = 1
        timing.enabled = false
        XCTAssertEqual(tuned(), input)
    }

    func testManualMovesClampedWithoutReordering() {
        let analysis = VocalAnalyzer.analyze(vocal(original).mono(), sampleRate: sr)
        var timing = TimingSettings()
        for (i,note) in analysis.notes.enumerated() {
            timing.manual[note.id] = TimingEdit(start: i.isMultiple(of: 2) ? 5.0 : 0.01, end: 5.6)
        }
        let map = TimingMap(analysis: analysis, settings: timing, duration: 6)
        XCTAssertFalse(map.isIdentity)
        for (a,b) in zip(map.points, map.points.dropFirst()) {
            XCTAssertGreaterThan(b.source, a.source)
            XCTAssertGreaterThan(b.target, a.target)
        }
        for i in 0...600 {
            let x = Double(i) / 100
            XCTAssertEqual(map.source(map.target(x)), x, accuracy: 1e-8)
        }
    }

    @MainActor func testMixRecordingGuideUndoReopenAndExport() async throws {
        let state = R3.makeState(dir: tmp)
        defer { state.prepareForQuit() }
        let song = vocal(target)
        let guide = TimingReference.analyze(song, name: "自动参考")
        let backing = try writeWAV(song.stereo(), "song.wav")
        let take = try writeWAV(vocal(original), "take.wav")
        state.importSeparateTracks(vocalURL: take, backingURL: backing, guide: guide)
        let ready = await R3.wait(12) { state.busy == nil }
        XCTAssertTrue(ready)
        XCTAssertEqual(state.timing.strength, 0.6)
        XCTAssertEqual(state.timing.matches.count, 6)
        let note = try XCTUnwrap(state.analysis?.notes.first)
        let first = state.noteTime(note)
        state.selectedNoteIDs = [note.id]
        let initial = state.selectedTimes()
        state.beginEditGesture()
        state.adjustTiming(initial, by: 0.02, handle: .move)
        state.adjustTiming(initial, by: 0.05, handle: .move)
        state.endEditGesture()
        XCTAssertEqual(state.noteTime(note).start, first.start + 0.05, accuracy: 0.0001)
        state.undo()
        XCTAssertEqual(state.noteTime(note), first)
        state.redo()
        let moved = state.noteTime(note)
        state.adjustTiming(state.selectedTimes(), by: 0.075, handle: .end)
        XCTAssertEqual(state.noteTime(note).start, moved.start, accuracy: 0.0001)
        XCTAssertEqual(state.noteTime(note).end, moved.end + 0.075, accuracy: 0.0001)
        let export = tmp.appendingPathComponent("out.wav")
        state.export(to: export, format: .wav32f, content: .tunedDryVocal)
        let exported = await R3.wait(12) { state.busy == nil }
        XCTAssertTrue(exported)
        let output = try AudioFileIO.read(export).mono()
        let tuned = await R3.waitTune(state)
        XCTAssertTrue(tuned)
        XCTAssertLessThan(R3.maxAbsDiff(output,state.vocalTuned), 1e-5)
        XCTAssertEqual(state.backing?.frameCount, song.frameCount)
        state.saveProject()
        let project = try XCTUnwrap(state.projectURL)
        let saved = state.timing
        state.closeProject()
        let opened = await R3.openAndWait(state, project)
        XCTAssertTrue(opened)
        XCTAssertEqual(state.timing, saved)
        XCTAssertLessThan(R3.maxAbsDiff(state.vocalTuned, output), 1e-5)
        state.selectedNoteIDs = [note.id]
        state.resetTiming(selectedOnly: true)
        XCTAssertEqual(state.noteTime(note), first)
    }
}

extension TimingTests {
    @MainActor func testImportReferenceOnOldProjectAndKeepManualTiming() async throws {
        let state = R3.makeState(dir: tmp)
        defer { state.prepareForQuit() }
        let url = try writeWAV(vocal(original), "old.wav")
        let melody = try writeWAV(vocal(target), "reference.wav")
        state.importSeparateTracks(vocalURL: url, backingURL: nil)
        let ready = await R3.wait(12) { state.busy == nil }
        XCTAssertTrue(ready)
        XCTAssertNil(state.project?.timing)
        let note = try XCTUnwrap(state.analysis?.notes.first)
        state.selectedNoteIDs = [note.id]
        state.adjustTiming(state.selectedTimes(), by: 0.04, handle: .move)
        let manual = state.noteTime(note)
        state.importTimingGuide(melody, separate: false)
        let loaded = await R3.wait(12) { state.busy == nil }
        XCTAssertTrue(loaded)
        XCTAssertEqual(state.timing.guide?.name, "reference")
        XCTAssertEqual(state.noteTime(note), manual)
        state.updateTiming { $0.strength = 1 }
        XCTAssertEqual(state.noteTime(note), manual)
        state.updateTiming { $0.enabled = false }
        XCTAssertTrue(state.timingMap.isIdentity)
        state.undo()
        XCTAssertEqual(state.noteTime(note), manual)
    }

    @MainActor func testLibraryToRecordingToMixWithGuide() async throws {
        let state = R3.makeState(dir: tmp)
        defer { state.prepareForQuit() }
        let root = state.projectsDirectory.appendingPathComponent("本地曲库")
        let song = vocal(target).stereo()
        let backing = AudioData(mono: song.mono().map { $0 * 0.3 }, sampleRate: sr).stereo()
        let file = try writeWAV(backing, "backing.wav")
        let guide = try XCTUnwrap(TimingReference.write(mix: song, backing: backing, title: "样例", folder: tmp))
        let item = LocalBacking(id: UUID(), created: Date(), mode: .instrumental, title: "样例", song: nil,
                                duration: song.duration, waveform: [], lrc: "", lyricTitle: "", offset: 0)
        try item.save(from: file, in: root)
        state.openSingingRoom()
        let room = try XCTUnwrap(state.singing)
        room.openLocal(item)
        let ready = await R3.wait(12) { room.idle }
        XCTAssertTrue(ready)
        let folder = try XCTUnwrap(room.folder)
        XCTAssertEqual(TimingReference.read(folder), guide)
        let draft = try XCTUnwrap(room.draft)
        let (_, saved) = try SingingRoom.save(captured: vocal(original), origin: 0, range: 0..<song.duration,
                                             advanceMS: 0, draft: draft, folder: folder, root: room.root)
        room.restore(saved)
        state.mixRecording()
        let mixed = await R3.wait(12) { state.busy == nil && state.hasProject }
        XCTAssertTrue(mixed)
        XCTAssertEqual(state.timing.guide, guide)
        XCTAssertEqual(state.timing.matches.count, 6)
        XCTAssertTrue(state.timing.enabled)
    }
}
