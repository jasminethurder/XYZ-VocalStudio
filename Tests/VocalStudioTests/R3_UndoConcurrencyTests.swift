import XCTest
import Foundation
@testable import VocalStudio
import VocalCore
import VocalDSP
import VocalPitch

// 【R3】撤销/重做（预设、音色匹配开关、拖动手势、滑杆连续拖动、上限）和并发一致性（只采用最新修音、换工程不串）。
final class R3_UndoConcurrencyTests: R3TestCase {

    @MainActor
    private func loadedState(seconds: Double = 5, name: String = "撤销.wav", from: Double = 30) async throws -> AppState {
        let state = R3.makeState(dir: tmp)
        let url = try writeWAV(try vocalClip(seconds: seconds, from: from), name)
        let ok = await R3.importAndWait(state, url)
        XCTAssertTrue(ok)
        XCTAssertNil(state.errorMessage)
        XCTAssertNotNil(state.project)
        _ = await R3.waitTune(state)
        return state
    }

    /// 修音结果应等于按当前设置重新渲染的结果（撤销/重做/连续修改后修音和设置同步）
    @MainActor
    private func assertTunedMatchesSettings(_ state: AppState, _ what: String, file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await R3.waitTune(state)
        XCTAssertTrue(ok, "\(what)：修音渲染超时", file: file, line: line)
        guard let a = state.analysis, let p = state.project else { return }
        var expected = VocalTuner.render(state.vocalOriginal, sampleRate: p.sampleRate, analysis: a, settings: p.pitch, edits: p.noteEdits)
        if expected.count != state.vocalOriginal.count {
            expected = Array(expected.prefix(state.vocalOriginal.count)) + [Float](repeating: 0, count: max(0, state.vocalOriginal.count - expected.count))
        }
        XCTAssertLessThan(R3.maxAbsDiff(state.vocalTuned, expected), 1e-5, "\(what)：修音结果和当前设置不一致", file: file, line: line)
        let curve = PitchCorrector.correctedMidiCurve(analysis: a, settings: p.pitch, edits: p.noteEdits)
        XCTAssertEqual(state.correctedCurve.count, curve.count, file: file, line: line)
        let curveSame = zip(state.correctedCurve, curve).allSatisfy { ($0.isNaN && $1.isNaN) || abs($0 - $1) < 1e-4 }
        XCTAssertTrue(curveSame, "\(what)：修音曲线和当前设置不一致", file: file, line: line)
    }

    /// 切换预设 → 撤销 → 重做：设置、预设名、修音全部回到对应状态
    @MainActor
    func testUndoRedoPresetSwitch() async throws {
        let state = try await loadedState()
        let before = try XCTUnwrap(state.project)
        let hard = try XCTUnwrap(state.presets.first { $0.id == "hard-tune" } ?? state.presets.first { $0.id != before.presetID })
        state.applyPreset(hard)
        let after = try XCTUnwrap(state.project)
        XCTAssertNotEqual(after.pitch, before.pitch)
        XCTAssertEqual(after.presetID, hard.id)
        await assertTunedMatchesSettings(state, "切换预设")

        state.undo()
        XCTAssertEqual(state.project?.pitch, before.pitch)
        XCTAssertEqual(state.project?.mix, before.mix)
        XCTAssertEqual(state.project?.presetID, before.presetID)
        XCTAssertFalse(state.presetModified)
        await assertTunedMatchesSettings(state, "撤销预设")

        state.redo()
        XCTAssertEqual(state.project?.pitch, after.pitch)
        XCTAssertEqual(state.project?.mix, after.mix)
        XCTAssertEqual(state.project?.presetID, hard.id)
        await assertTunedMatchesSettings(state, "重做预设")
        state.closeProject()
    }

    /// 音色匹配开关能撤销：开关状态和 EQ 一起回来（以前只回 EQ，开关显示和实际 EQ 对不上）
    @MainActor
    func testUndoToneMatchToggle() async throws {
        let state = try await loadedState()
        let eqOn = state.mixSettings.vocal.eq
        XCTAssertEqual(state.toneMatch?.enabled, true)
        state.setToneMatchEnabled(false)
        XCTAssertEqual(state.toneMatch?.enabled, false)
        let eqOff = state.mixSettings.vocal.eq
        XCTAssertFalse(state.presetModified)

        state.undo()
        XCTAssertEqual(state.toneMatch?.enabled, true, "撤销后开关应回到“开”")
        XCTAssertEqual(state.mixSettings.vocal.eq, eqOn)
        XCTAssertFalse(state.presetModified)
        state.redo()
        XCTAssertEqual(state.toneMatch?.enabled, false)
        XCTAssertEqual(state.mixSettings.vocal.eq, eqOff)
        // 再切预设：开关关着时预设 EQ 不加补偿
        let preset = try XCTUnwrap(state.presets.first { $0.id == PresetLibrary.defaultPresetID })
        state.applyPreset(preset)
        XCTAssertEqual(state.mixSettings.vocal.eq, preset.mix.vocal.eq)
        state.closeProject()
    }

    /// 一次拖动（begin/endEditGesture）= 一步撤销，即使中途停顿超过合并时间；拖完的下一次修改是新的一步
    @MainActor
    func testNoteDragGestureIsOneUndoStep() async throws {
        let state = try await loadedState()
        let note = try XCTUnwrap(state.analysis?.notes.first { $0.endFrame - $0.startFrame >= 10 })
        let base = state.targetMidi(of: note)
        XCTAssertFalse(state.canUndo)
        state.beginEditGesture()
        for step in 1...4 {
            state.setNoteTarget(note.id, midi: base + Double(step) * 0.5)
            try await Task.sleep(nanoseconds: 250_000_000)   // 合计超过 0.6 秒的合并窗口
        }
        state.endEditGesture()
        XCTAssertFalse(state.isInEditGesture)
        XCTAssertEqual(state.noteEdits[note.id]?.targetMidi, base + 2)
        state.setNoteTarget(note.id, midi: base - 1)
        state.undo()
        XCTAssertEqual(state.noteEdits[note.id]?.targetMidi, base + 2, "拖完后的修改应是单独一步")
        state.undo()
        XCTAssertNil(state.noteEdits[note.id], "整次拖动应一步撤销")
        XCTAssertFalse(state.canUndo)
        await assertTunedMatchesSettings(state, "撤销拖动")
        state.closeProject()
    }

    /// 视图在拖动中途消失、没调 endEditGesture：过一段时间后的修改不再被并进那次拖动；撤销也会结束手势
    @MainActor
    func testStaleGestureDoesNotSwallowLaterEdits() async throws {
        let state = try await loadedState()
        let saved = AppState.staleGestureSeconds
        AppState.staleGestureSeconds = 0.3
        defer { AppState.staleGestureSeconds = saved }
        var m = state.mixSettings
        state.beginEditGesture()
        m.vocal.volumeDb += 1; state.mixSettings = m
        // 忘了 endEditGesture
        try await Task.sleep(nanoseconds: 700_000_000)
        m.vocal.volumeDb += 1; state.mixSettings = m
        try await Task.sleep(nanoseconds: 700_000_000)
        m.vocal.volumeDb += 1; state.mixSettings = m
        state.undo(); state.undo(); state.undo()
        XCTAssertFalse(state.canUndo, "三次间隔较长的修改应是三步")
        XCTAssertFalse(state.isInEditGesture, "撤销应结束遗留的手势")
        state.closeProject()
    }

    /// 滑杆连续拖动（快速连续写入同一参数）合并为一步
    @MainActor
    func testSliderDragCoalescesIntoOneStep() async throws {
        let state = try await loadedState()
        let start = state.mixSettings.vocal.reverb.levelDb
        for i in 1...30 {
            var m = state.mixSettings
            m.vocal.reverb.levelDb = start + Double(i) * 0.1
            state.mixSettings = m
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(state.canUndo)
        state.undo()
        XCTAssertEqual(state.mixSettings.vocal.reverb.levelDb, start, accuracy: 1e-9)
        XCTAssertFalse(state.canUndo, "连续拖动应只占一步")
        state.redo()
        XCTAssertEqual(state.mixSettings.vocal.reverb.levelDb, start + 3, accuracy: 1e-9)
        state.closeProject()
    }

    /// 撤销栈有上限（200 步），超出时丢最早的
    @MainActor
    func testUndoStackLimit() async throws {
        let state = try await loadedState(seconds: 3)
        let note = try XCTUnwrap(state.analysis?.notes.first)
        state.selectedNoteIDs = [note.id]
        let n = AppState.maxUndoSteps + 25
        for _ in 0..<n { state.toggleBypassSelectedNotes() }
        var undos = 0
        while state.canUndo && undos < n + 5 { state.undo(); undos += 1 }
        XCTAssertEqual(undos, AppState.maxUndoSteps)
        // 25 步之前的状态已经丢掉：n 是奇数次切换 → 撤销到底后是“第 25 次切换之后”的状态（= 不修）
        XCTAssertEqual(state.noteEdits[note.id]?.bypass, true)
        state.closeProject()
    }

    /// 快速连续改修音参数：最后装上的修音一定是最后一次设置的结果
    @MainActor
    func testRapidEditsApplyOnlyLatestTuneRender() async throws {
        let state = try await loadedState()
        for v in stride(from: 0.1, through: 1.0, by: 0.1) {
            var p = state.pitchSettings
            p.centerAmount = v
            state.pitchSettings = p
            try await Task.sleep(nanoseconds: UInt64.random(in: 20_000_000...200_000_000))
        }
        var p = state.pitchSettings
        p.driftAmount = 0.8
        state.pitchSettings = p
        await assertTunedMatchesSettings(state, "连续修改后")
        state.closeProject()
    }

    /// 修音渲染进行中关闭工程 / 打开另一个工程：旧结果不能装到新工程上
    @MainActor
    func testTuneRenderInFlightDoesNotLeakIntoNextProject() async throws {
        let state = R3.makeState(dir: tmp)
        let urlA = try writeWAV(try vocalClip(seconds: 12, from: 20), "A.wav")
        let urlB = try writeWAV(try vocalClip(seconds: 5, from: 50), "B.wav")
        var ok = await R3.importAndWait(state, urlA)
        XCTAssertTrue(ok)
        let pkgA = try XCTUnwrap(state.projectURL)
        ok = await R3.importAndWait(state, urlB)
        XCTAssertTrue(ok)
        let pkgB = try XCTUnwrap(state.projectURL)

        // A：改参数后马上（修音还在后台算）换到 B
        ok = await R3.openAndWait(state, pkgA)
        XCTAssertTrue(ok)
        var p = state.pitchSettings
        p.centerAmount = 1
        p.driftAmount = 1
        state.pitchSettings = p
        _ = await R3.wait(1) { false }   // 防抖过后、渲染进行中
        ok = await R3.openAndWait(state, pkgB)
        XCTAssertTrue(ok)
        XCTAssertEqual(state.projectURL?.standardizedFileURL, pkgB.standardizedFileURL)
        _ = await R3.wait(3) { false }   // A 的渲染早就算完了
        XCTAssertEqual(state.vocalTuned.count, state.vocalOriginal.count, "B 的修音长度应与 B 的人声一致")
        await assertTunedMatchesSettings(state, "换工程后")

        // 再试：渲染中直接关闭工程
        var q = state.pitchSettings
        q.centerAmount = 0.2
        state.pitchSettings = q
        state.closeProject()
        _ = await R3.wait(3) { false }
        XCTAssertNil(state.project)
        XCTAssertTrue(state.vocalTuned.isEmpty, "关闭后不应再装上旧工程的修音")
        XCTAssertNil(state.tunedOverview)
        // A 关闭前的修改已保存
        let savedA = try ProjectPackage.load(pkgA).project
        XCTAssertEqual(savedA.pitch.centerAmount, 1)
    }

    /// “存为我的预设”：开着音色匹配时不能把补偿存进预设；存完不应马上显示“已改动”；不写用户目录
    @MainActor
    func testSaveUserPresetDoesNotDoubleCompensate() async throws {
        let state = try await loadedState()
        let p0 = try XCTUnwrap(state.project)
        let tm = try XCTUnwrap(p0.toneMatch)
        XCTAssertTrue(tm.enabled)
        state.saveCurrentAsPreset(name: "我的 测试预设")
        XCTAssertNil(state.errorMessage)
        let saved = try XCTUnwrap(state.presets.first { $0.name == "我的 测试预设" })
        XCTAssertFalse(saved.isBuiltIn)
        XCTAssertEqual(state.currentPresetID, saved.id)
        XCTAssertFalse(state.presetModified, "刚存的预设不应显示“已改动”")
        let dir = tmp.appendingPathComponent("presets")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(saved.id).json").path), "预设应存到测试目录")

        // 工程 EQ 只有取整级别的变化
        let eq1 = state.mixSettings.vocal.eq
        for (a, b) in zip(p0.mix.vocal.eq.bands, eq1.bands) {
            XCTAssertEqual(a.gainDb, b.gainDb, accuracy: 0.35, "存预设不应明显改变当前音色")
        }
        // 再应用一次这个预设：EQ 不变（以前会再叠一次补偿）
        state.applyPreset(saved)
        XCTAssertEqual(state.mixSettings.vocal.eq, eq1)
        // 预设里存的是去掉补偿的 EQ：关掉音色匹配时，EQ 就是预设里存的
        if !ToneMatch.isNegligible(tm.compensationDb) {
            XCTAssertNotEqual(saved.mix.vocal.eq, eq1)
        }
        state.setToneMatchEnabled(false)
        XCTAssertEqual(state.mixSettings.vocal.eq, saved.mix.vocal.eq)

        state.deleteUserPreset(saved)
        XCTAssertFalse(state.presets.contains { $0.id == saved.id })
        state.closeProject()
    }
}
