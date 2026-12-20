import XCTest
import Foundation
import CoreGraphics
@testable import VocalStudio
import VocalCore
import VocalDSP
import VocalPitch

// 【P3】崩溃审计的回归测试：每一条对应一个修之前会让程序直接崩溃（或存进 NaN、丢修改）的真实操作。

@MainActor
final class P3_CrashGuardTests: XCTestCase {
    var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("P3-Guard-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tmp { try? FileManager.default.removeItem(at: tmp) }
    }

    // MARK: 编辑器几何（纯计算）

    /// 窗口缩到 0 高/0 宽时滚动、缩放：以前 0 高的画布换算出 ±∞，clampPitchRange(∞, ∞) 得到 NaN，
    /// visibleSemitoneRows 里 Int(floor(NaN)) 崩溃
    func testGeometryWithZeroSizeAndNonFiniteInputs() {
        let weird: [Double] = [.nan, .infinity, -.infinity, 0, -1e300, 1e300]
        for w in [0.0, 1, 900] {
            for h in [0.0, 1, 500] {
                for v in weird {
                    let g = PitchEditorGeometry(size: CGSize(width: w, height: h), startTime: v, duration: v, lowMidi: v, highMidi: v)
                    XCTAssertTrue(g.startTime.isFinite && g.duration.isFinite && g.lowMidi.isFinite && g.highMidi.isFinite)
                    XCTAssertGreaterThan(g.highMidi, g.lowMidi)
                    _ = g.visibleSemitoneRows
                    XCTAssertFalse(PitchEditorMath.roundedMidi(g.midi(y: CGFloat(h / 2))) == Int.min)
                    _ = PitchEditorMath.curveSegments(values: [60, 61, .nan, 62, 62.5], hopSeconds: 256 / 44100, geometry: g)
                }
            }
        }
        // 0 高画布上，y → MIDI 换算出 ±∞/NaN，取整显示音名不能崩溃
        let g0 = PitchEditorGeometry(size: CGSize(width: 900, height: 0), startTime: 0, duration: 10, lowMidi: 48, highMidi: 80)
        for y in [CGFloat(0), 10, -10, .nan] {
            _ = PitchMath.noteName(PitchEditorMath.roundedMidi(g0.midi(y: y)))
        }
    }

    func testRangeClampingWithNonFiniteValues() {
        let weird: [Double] = [.nan, .infinity, -.infinity, 0, -1, 1e300, -1e300, 5]
        for a in weird {
            for b in weird {
                for total in [0.0, 0.5, 200, .nan, .infinity] {
                    let t = PitchEditorMath.clampTimeRange(start: a, duration: b, total: total)
                    XCTAssertTrue(t.start.isFinite && t.duration.isFinite && t.duration > 0, "\(a) \(b) \(total) → \(t)")
                    let z = PitchEditorMath.zoomTime(start: a, duration: b, anchor: a, factor: b, total: total)
                    XCTAssertTrue(z.start.isFinite && z.duration.isFinite)
                }
                let p = PitchEditorMath.clampPitchRange(low: a, high: b)
                XCTAssertTrue(p.low.isFinite && p.high.isFinite && p.high > p.low, "\(a) \(b) → \(p)")
                XCTAssertTrue(p.low >= PitchEditorMath.lowestMidi - 1e-9 && p.high <= PitchEditorMath.highestMidi + 1e-9)
                let zp = PitchEditorMath.zoomPitch(low: a, high: b, anchorMidi: a, factor: b)
                XCTAssertTrue(zp.low.isFinite && zp.high.isFinite)
                _ = PitchEditorGeometry(size: CGSize(width: 800, height: 400), startTime: t0(a), duration: 10,
                                        lowMidi: p.low, highMidi: p.high).visibleSemitoneRows
            }
        }
    }
    private func t0(_ v: Double) -> Double { v }

    func testTextFormattingWithNonFiniteValues() {
        XCTAssertEqual(PitchEditorMath.roundedMidi(.nan), 60)
        XCTAssertEqual(PitchEditorMath.roundedMidi(.infinity), 1000)
        XCTAssertEqual(PitchEditorMath.roundedMidi(-.infinity), -1000)
        XCTAssertEqual(PitchEditorMath.roundedMidi(63.4), 63)
        XCTAssertEqual(PitchEditorMath.formatTime(.nan, step: 1), "--:--")
        XCTAssertEqual(PitchEditorMath.formatTime(.infinity, step: 0.1), "--:--")
        XCTAssertEqual(PitchEditorMath.formatTime(1e300, step: 1), "--:--")
        XCTAssertEqual(PitchEditorMath.formatTime(65, step: 1), "1:05")
        XCTAssertEqual(PitchInspectorSelection.pitchText(.nan), "—")
        XCTAssertEqual(PitchInspectorSelection.pitchText(-.infinity), "—")
        XCTAssertFalse(PitchInspectorSelection.pitchText(1e300).isEmpty)
        XCTAssertEqual(PitchInspectorSelection.pitchText(69), "A4 正好")
    }

    /// 时间很大 / 帧很短时，曲线降采样里 Int(...) 不能溢出
    func testCurveSegmentsWithExtremeGeometry() {
        let values = [Float](repeating: 60, count: 5000)
        let gs = [
            PitchEditorGeometry(size: CGSize(width: 900, height: 500), startTime: 1e7, duration: 1e-6, lowMidi: 48, highMidi: 80),
            PitchEditorGeometry(size: CGSize(width: 900, height: 500), startTime: -1e7, duration: 1e7, lowMidi: 48, highMidi: 80),
            PitchEditorGeometry(size: CGSize(width: 1e6, height: 500), startTime: 0, duration: 1e-6, lowMidi: 48, highMidi: 80),
        ]
        for g in gs {
            for hop in [256.0 / 44100, 1e-7, 1e-12, .nan, .infinity, 0, -1] {
                _ = PitchEditorMath.curveSegments(values: values, hopSeconds: hop, geometry: g)
            }
        }
    }

    // MARK: AppState：没有工程时的各种操作

    func testOperationsWithoutProjectDoNothing() {
        let s = P3.makeState(dir: tmp)
        s.undo(); s.redo()
        s.selectAllNotes()
        s.nudgeSelectedNotes(semitones: 1)
        s.resetSelectedNotes()
        s.toggleBypassSelectedNotes()
        s.setNoteTarget(0, midi: 60)
        s.setNoteEdit(NoteEdit(targetMidi: 60), for: [0])
        s.autoDetectKey()
        s.autoSetInputLevels()
        s.setToneMatchEnabled(true)
        if let p = s.presets.first { s.applyPreset(p) }
        s.saveCurrentAsPreset(name: "没有工程")
        var p = s.pitchSettings; p.referenceA4 = 446; s.pitchSettings = p
        var m = s.mixSettings; m.vocal.volumeDb = -3; s.mixSettings = m
        s.seek(to: 5); s.seek(to: .nan)
        s.setLoop(start: 1, end: 3)
        s.toggleLoop(); s.toggleAB()
        s.play(); s.pause(); s.stop()
        s.export(to: tmp.appendingPathComponent("x.wav"), format: .wav24, content: .fullMix)
        s.saveProject()
        s.closeProject()
        XCTAssertNil(s.project)
        XCTAssertNil(s.busy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("x.wav").path))
    }

    // MARK: AppState：有工程时写进越界值

    private func loadClip(seconds: Double = 4, from: Double = 30) async throws -> AppState {
        let v = try P3.clip("Vocal.wav", from: from, seconds: seconds)
        let url = tmp.appendingPathComponent("片段-\(UUID().uuidString.prefix(4)).wav")
        try AudioFileIO.writeWAV(v, to: url, bitDepth: .float32)
        let s = P3.makeState(dir: tmp)
        s.importAudio(url: url, containsBacking: false)
        let ok = await P3.waitLoaded(s)
        XCTAssertTrue(ok && s.project != nil, s.errorMessage ?? "导入超时")
        _ = await P3.waitTune(s)
        return s
    }

    func testNonFiniteSettingsAreRejectedOrClamped() async throws {
        let s = try await loadClip()
        guard s.project != nil, let note = s.analysis?.notes.first else { return XCTFail("没有工程或音符") }

        // 修音设置：NaN/∞ 退回默认、越界夹住（A4 400...480）
        var p = s.pitchSettings
        p.centerAmount = .nan
        p.referenceA4 = 1e9
        p.vibratoAmount = -.infinity
        s.pitchSettings = p
        XCTAssertTrue(s.pitchSettings.centerAmount.isFinite)
        XCTAssertEqual(s.pitchSettings.referenceA4, 480)
        XCTAssertEqual(s.pitchSettings, s.pitchSettings.sanitized())
        p = s.pitchSettings; p.referenceA4 = -3; s.pitchSettings = p
        XCTAssertEqual(s.pitchSettings.referenceA4, 400)
        XCTAssertFalse(s.correctedCurve.contains { $0.isInfinite })

        // 混音设置：含 NaN/∞ 的整次修改不收
        let mixBefore = s.mixSettings
        var m = s.mixSettings
        m.vocal.pan = .nan
        s.mixSettings = m
        XCTAssertEqual(s.mixSettings, mixBefore)
        m = s.mixSettings
        m.vocal.eq.bands[0].gainDb = .infinity
        s.mixSettings = m
        XCTAssertEqual(s.mixSettings, mixBefore)
        m = s.mixSettings
        m.vocal.volumeDb = -7
        s.mixSettings = m
        XCTAssertEqual(s.mixSettings.vocal.volumeDb, -7)

        // 音符目标：NaN 不改、越界夹到 0...127、不存在的编号不崩溃
        s.setNoteTarget(note.id, midi: .nan)
        XCTAssertNil(s.noteEdits[note.id]?.targetMidi)
        s.setNoteTarget(note.id, midi: 500)
        XCTAssertEqual(s.noteEdits[note.id]?.targetMidi, 127)
        s.setNoteTarget(note.id, midi: -500)
        XCTAssertEqual(s.noteEdits[note.id]?.targetMidi, 0)
        s.setNoteEdit(NoteEdit(targetMidi: .infinity, centerAmount: 9), for: [note.id])
        XCTAssertEqual(s.noteEdits[note.id], NoteEdit(targetMidi: nil, centerAmount: 1))
        s.setNoteTarget(987_654, midi: 60)
        s.selectedNoteIDs = [note.id, 987_654]
        s.nudgeSelectedNotes(semitones: .nan)
        s.nudgeSelectedNotes(semitones: 1e300)
        XCTAssertEqual(s.noteEdits[note.id]?.targetMidi, 127)
        s.toggleBypassSelectedNotes()
        s.resetSelectedNotes()
        for e in s.noteEdits.values { XCTAssertEqual(e, e.sanitized()) }

        // 手改坏的“我的预设”（越界的修音参数）：套用时夹到合法范围
        var badPitch = s.pitchSettings
        badPitch.referenceA4 = 999
        badPitch.centerAmount = 7
        badPitch.transitionMs = -20
        let bad = Preset(id: "user-bad", name: "坏预设", summary: "", isBuiltIn: false, pitch: badPitch, mix: s.mixSettings)
        let a4Before = s.pitchSettings.referenceA4
        s.applyPreset(bad)
        XCTAssertEqual(s.pitchSettings, s.pitchSettings.sanitized())
        XCTAssertEqual(s.pitchSettings.referenceA4, a4Before, "预设不改 A4 基准")
        XCTAssertEqual(s.pitchSettings.centerAmount, 1)
        XCTAssertEqual(s.pitchSettings.transitionMs, 0)

        // 可视范围：NaN/∞ 退回默认，超大值夹住
        s.visibleStart = .nan; XCTAssertEqual(s.visibleStart, 0)
        s.visibleDuration = 0; XCTAssertEqual(s.visibleDuration, 10)
        s.visibleDuration = -.infinity; XCTAssertEqual(s.visibleDuration, 10)
        s.visibleLowMidi = .infinity; XCTAssertEqual(s.visibleLowMidi, 48)
        s.visibleHighMidi = .nan; XCTAssertEqual(s.visibleHighMidi, 80)
        s.visibleStart = 1e300; XCTAssertEqual(s.visibleStart, 1e7)
        s.visibleLowMidi = -1e300; XCTAssertEqual(s.visibleLowMidi, -1000)

        // 播放头、循环区：拖到界外 / NaN
        let dur = s.transport.duration
        s.seek(to: .nan); XCTAssertEqual(s.transport.currentTime, 0)
        s.seek(to: .infinity); XCTAssertEqual(s.transport.currentTime, 0)
        s.seek(to: dur + 100); XCTAssertEqual(s.transport.currentTime, dur)
        s.setLoop(start: .nan, end: 2)
        s.setLoop(start: 1e300, end: 1e300)    // 以前起点没夹住，播放引擎里 Int(1e300 × 采样率) 崩溃
        XCTAssertLessThanOrEqual(s.transport.loopStart, dur)
        XCTAssertFalse(s.transport.loopEnabled)
        s.setLoop(start: -1e300, end: -5)
        XCTAssertGreaterThanOrEqual(s.transport.loopEnd, 0)
        s.visibleStart = 1e300                  // 可视范围在末尾之外时打开循环（用可视范围做循环区）
        s.setLoopEnabled(true)
        XCTAssertLessThanOrEqual(s.transport.loopStart, dur)
        s.visibleStart = 0
        s.setLoop(start: 0.5, end: 1.5)
        XCTAssertTrue(s.transport.loopEnabled)
        // 播放头在末尾时操作
        s.seek(to: dur)
        s.play(); s.pause()
        s.nudgeSelectedNotes(semitones: 1)

        // 编辑器画图用的东西都还是有限值
        let g = PitchEditorGeometry(size: CGSize(width: 900, height: 500), startTime: s.visibleStart, duration: s.visibleDuration,
                                    lowMidi: s.visibleLowMidi, highMidi: s.visibleHighMidi)
        _ = g.visibleSemitoneRows
        for it in PitchEditorLayout.items(state: s, geometry: g) { XCTAssertTrue(it.center.isFinite && it.target.isFinite) }
        let done = await P3.waitTune(s)
        XCTAssertTrue(done)
        XCTAssertFalse(s.vocalTuned.contains { !$0.isFinite })
        s.closeProject()
    }

    // MARK: 工程文件里存了 NaN/越界值（旧版本或者被改坏）：打开时夹到合法范围，不崩溃

    func testOpeningProjectWithCorruptSettings() async throws {
        let s = try await loadClip()
        guard let url = s.projectURL, let note = s.analysis?.notes.first else { return XCTFail("没有工程") }
        s.closeProject()
        // 直接改 project.json：NaN 修音设置、越界的逐音修改、未规范化的调性
        var loaded = try ProjectPackage.load(url)
        loaded.project.pitch.centerAmount = .nan
        loaded.project.pitch.referenceA4 = .infinity
        loaded.project.pitch.transitionMs = -50
        loaded.project.pitch.key = try JSONDecoder().decode(MusicalKey.self, from: #"{"tonic":-7,"scale":"major"}"#.data(using: .utf8)!)
        loaded.project.noteEdits = [note.id: NoteEdit(targetMidi: .nan, centerAmount: .infinity, driftAmount: 0.5),
                                    note.id + 1: NoteEdit(targetMidi: 400), 99_999: NoteEdit(targetMidi: 60),
                                    note.id + 2: NoteEdit(targetMidi: .nan)]
        try ProjectPackage.save(loaded.project, to: url)

        s.openProject(url: url)
        let ok = await P3.waitLoaded(s)
        XCTAssertTrue(ok && s.project != nil, s.errorMessage ?? "打开超时")
        guard let p = s.project else { return }
        XCTAssertEqual(p.pitch, p.pitch.sanitized())
        XCTAssertEqual(p.pitch.referenceA4, 440)
        XCTAssertTrue((0..<12).contains(p.pitch.key.tonic))
        XCTAssertEqual(p.noteEdits[note.id], NoteEdit(driftAmount: 0.5))
        XCTAssertEqual(p.noteEdits[note.id + 1]?.targetMidi, 127)
        XCTAssertNil(p.noteEdits[note.id + 2], "只有 NaN 的修改等于没改，应该去掉")
        XCTAssertEqual(s.correctedCurve.count, s.analysis?.track.frameCount)
        XCTAssertFalse(s.vocalTuned.contains { !$0.isFinite })
        let g = PitchEditorGeometry(size: CGSize(width: 900, height: 500), startTime: 0, duration: 4, lowMidi: 40, highMidi: 80)
        for it in PitchEditorLayout.items(state: s, geometry: g) { XCTAssertTrue(it.center.isFinite) }
        _ = PitchInspectorSelection.pitchText(s.correctedCenter(of: note))
        // 存回去以后就是干净的
        s.saveProject()
        let again = try ProjectPackage.load(url)
        XCTAssertEqual(again.project.pitch, p.pitch)
        XCTAssertEqual(again.project.noteEdits, p.noteEdits)
        s.closeProject()
    }

    // MARK: A4 ≠ 440 + 手动改过的音：保存、关闭、重新打开后，修音结果和关闭前完全一样（修改没丢）

    func testReopenWithNon440ReferenceKeepsManualEdits() async throws {
        let s = try await loadClip(seconds: 6, from: 40)
        guard let url = s.projectURL, let notes = s.analysis?.notes, notes.count >= 4 else { return XCTFail("没有工程或音符太少") }
        var p = s.pitchSettings
        p.referenceA4 = 446
        s.pitchSettings = p
        let a = notes[1], b = notes[3]
        s.setNoteTarget(a.id, midi: (s.targetMidi(of: a) + 2).rounded())
        s.setNoteTarget(b.id, midi: s.targetMidi(of: b) - 1.5)
        let done = await P3.waitTune(s)
        XCTAssertTrue(done)
        let tunedBefore = s.vocalTuned
        let curveBefore = s.correctedCurve
        let editsBefore = s.noteEdits
        let centerBefore = s.correctedCenter(of: s.analysis!.notes[1])
        s.saveProject()
        s.closeProject()

        s.openProject(url: url)
        let ok = await P3.waitLoaded(s)
        XCTAssertTrue(ok && s.project != nil)
        XCTAssertEqual(s.noteEdits, editsBefore)
        XCTAssertEqual(s.pitchSettings.referenceA4, 446)
        XCTAssertEqual(s.correctedCurve.count, curveBefore.count)
        var curveDiff: Float = 0
        for i in curveBefore.indices where !curveBefore[i].isNaN { curveDiff = max(curveDiff, abs(curveBefore[i] - s.correctedCurve[i])) }
        XCTAssertLessThan(curveDiff, 1e-4, "重新打开后修音曲线变了")
        XCTAssertEqual(s.correctedCenter(of: s.analysis!.notes[1]), centerBefore, accuracy: 1e-6)
        XCTAssertLessThan(P3.maxAbsDiff(s.vocalTuned, tunedBefore), 1e-5, "重新打开后修音结果和关闭前不一样")
        // 重新打开后直接导出（不再改任何东西）也是同样的修音
        if let expected = P3.expectedTuned(s) { XCTAssertLessThan(P3.maxAbsDiff(s.vocalTuned, expected), 1e-6) }
        s.closeProject()
    }

    // MARK: 0 个音符的工程（整段都很轻/没有音高）：各种操作不崩溃，导出正常

    func testProjectWithZeroNotes() async throws {
        let sr = 44100.0
        // 很轻的噪声 + 一点点低频：有声音但识别不出音符
        var rng = P3RNG(seed: 7)
        let x = (0..<Int(3 * sr)).map { i -> Float in Float.random(in: -0.02...0.02, using: &rng) + Float(0.01 * sin(Double(i) * 0.001)) }
        let analysis = VocalAnalyzer.analyze(x, sampleRate: sr)
        let s = P3.makeState(dir: tmp)
        var project = Project(name: "没有音符", sampleRate: sr, hasBacking: false)
        project.presetID = PresetLibrary.defaultPresetID
        s.installInMemory(project: project, analysis: analysis, vocal: x, backing: nil)
        XCTAssertNotNil(s.project)
        s.selectAllNotes()
        s.nudgeSelectedNotes(semitones: 1)
        s.toggleBypassSelectedNotes()
        s.resetSelectedNotes()
        s.autoDetectKey()
        var p = s.pitchSettings; p.referenceA4 = 400; s.pitchSettings = p
        p.referenceA4 = 480; s.pitchSettings = p
        s.undo(); s.undo(); s.redo()
        s.setLoopEnabled(true)
        s.seek(to: 100)
        let g = PitchEditorGeometry(size: CGSize(width: 900, height: 500), startTime: 0, duration: 3, lowMidi: 40, highMidi: 80)
        _ = PitchEditorLayout.items(state: s, geometry: g)
        _ = PitchEditorMath.curveSegments(values: s.correctedCurve, hopSeconds: analysis.track.frameDuration, geometry: g)
        XCTAssertEqual(s.correctedCurve.count, analysis.track.frameCount)
        let out = tmp.appendingPathComponent("没有音符.wav")
        s.export(to: out, format: .wav16, content: .fullMix)
        let ok = await P3.wait(120) { s.busy == nil }
        XCTAssertTrue(ok)
        XCTAssertNotNil(s.exportResult, s.errorMessage ?? "")
        // 没有伴奏的工程也选“只要伴奏”导出：不崩溃
        s.exportResult = nil
        s.export(to: tmp.appendingPathComponent("没有伴奏.wav"), format: .wav16, content: .backing)
        _ = await P3.wait(120) { s.busy == nil }
        s.closeProject()
    }
}
