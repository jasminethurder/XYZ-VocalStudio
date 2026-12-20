import XCTest
import Foundation
import AVFoundation
@testable import VocalStudio
import VocalCore
import VocalDSP
import VocalPitch

// 【R3】工程生命周期：修改 → 自动保存 → 关闭 → 重新打开；同一工程打开两次；工程被改名/删除；导出与取消。
final class R3_LifecycleTests: R3TestCase {

    @MainActor
    private func importClip(_ state: AppState, seconds: Double = 6, name: String = "生命周期.wav", backing: Bool = false) async throws -> URL {
        let v = try vocalClip(seconds: seconds)
        let url = try writeWAV(v, name)
        if backing {
            let b: AudioData
            if FileManager.default.fileExists(atPath: R3.work + "rest.wav") {
                b = try R3.clip("rest.wav", from: 30, seconds: seconds)
            } else {
                b = R3.synthVocal(seconds: seconds).stereo()
            }
            let bURL = try writeWAV(b, "伴奏.wav")
            state.importSeparateTracks(vocalURL: url, backingURL: bURL)
            let ok = await R3.wait(300) { (state.project != nil && state.busy == nil) || state.errorMessage != nil }
            XCTAssertTrue(ok)
        } else {
            let ok = await R3.importAndWait(state, url)
            XCTAssertTrue(ok)
        }
        XCTAssertNil(state.errorMessage)
        return try XCTUnwrap(state.projectURL)
    }

    @MainActor
    private func editSomething(_ state: AppState) throws -> (noteID: Int, target: Double) {
        let note = try XCTUnwrap(state.analysis?.notes.first { $0.endFrame - $0.startFrame >= 10 })
        let target = state.targetMidi(of: note) + 2
        state.setNoteTarget(note.id, midi: target)
        var m = state.mixSettings
        m.vocal.reverb.levelDb -= 3
        m.vocal.volumeDb += 1.5
        state.mixSettings = m
        var p = state.pitchSettings
        p.centerAmount = 0.9
        state.pitchSettings = p
        return (note.id, target)
    }

    /// 新建 → 改音符/参数/预设/音色匹配 → 自动保存 → 关闭 → 重新打开：全部都在
    @MainActor
    func testAutosaveCloseReopenKeepsEverything() async throws {
        let state = R3.makeState(dir: tmp)
        let pkg = try await importClip(state)
        let pop = try XCTUnwrap(state.presets.first { $0.id == "pop-smooth" })
        state.applyPreset(pop)
        _ = try editSomething(state)
        state.setToneMatchEnabled(false)
        XCTAssertTrue(state.hasUnsavedChanges)
        // 自动保存（防抖 2 秒）
        let saved = await R3.wait(10) { !state.hasUnsavedChanges }
        XCTAssertTrue(saved, "2 秒后应自动保存")
        let onDisk = try ProjectPackage.load(pkg).project
        let mem = try XCTUnwrap(state.project)
        XCTAssertEqual(onDisk.pitch, mem.pitch)
        XCTAssertEqual(onDisk.mix, mem.mix)
        XCTAssertEqual(onDisk.noteEdits, mem.noteEdits)
        XCTAssertEqual(onDisk.presetID, "pop-smooth")
        XCTAssertEqual(onDisk.toneMatch, mem.toneMatch)

        state.closeProject()
        XCTAssertNil(state.project)
        let ok = await R3.openAndWait(state, pkg)
        XCTAssertTrue(ok)
        XCTAssertNil(state.errorMessage)
        let back = try XCTUnwrap(state.project)
        XCTAssertEqual(back.pitch, mem.pitch)
        XCTAssertEqual(back.mix, mem.mix)
        XCTAssertEqual(back.noteEdits, mem.noteEdits)
        XCTAssertEqual(back.presetID, mem.presetID)
        XCTAssertEqual(back.toneMatch?.enabled, false)
        XCTAssertEqual(back.toneMatch?.compensationDb, mem.toneMatch?.compensationDb)
        XCTAssertFalse(state.canUndo, "重新打开的工程撤销栈应为空")
        // 重新打开后修音按保存的音符修改渲染
        XCTAssertEqual(state.vocalTuned.count, state.vocalOriginal.count)
        state.closeProject()
    }

    /// 打开同一个工程两次不会重新加载；工程包被改名后从“最近工程”打开给出清楚的说明
    @MainActor
    func testOpenSameProjectTwiceAndMissingRecent() async throws {
        let state = R3.makeState(dir: tmp)
        let pkg = try await importClip(state)
        let (id, target) = try editSomething(state)
        state.openProject(url: pkg)
        XCTAssertNil(state.busy, "已经打开的工程再打开一次不应重新加载")
        XCTAssertEqual(state.noteEdits[id]?.targetMidi, target, "未保存的修改不应丢")
        state.closeProject()

        let renamed = pkg.deletingLastPathComponent().appendingPathComponent("改了名.vocalstudio", isDirectory: true)
        try FileManager.default.moveItem(at: pkg, to: renamed)
        state.openProject(url: pkg)
        XCTAssertNil(state.project)
        let msg = state.errorMessage ?? ""
        XCTAssertTrue(msg.contains("找不到工程") && msg.contains("移动、改名或删除"), msg)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pkg.path), "打开失败不应在旧位置造出文件夹")

        let ok = await R3.openAndWait(state, renamed)
        XCTAssertTrue(ok && state.project != nil)
        XCTAssertEqual(state.noteEdits[id]?.targetMidi, target, "关闭时应已保存修改")
        state.closeProject()
    }

    /// 工程打开期间在 Finder 里被改名：自动保存跟到新位置，不在旧位置造出一个只有 project.json 的空壳
    @MainActor
    func testRenamedWhileOpenSavesToNewLocation() async throws {
        let state = R3.makeState(dir: tmp)
        let pkg = try await importClip(state)
        let renamed = pkg.deletingLastPathComponent().appendingPathComponent("新名字.vocalstudio", isDirectory: true)
        try FileManager.default.moveItem(at: pkg, to: renamed)
        let (id, target) = try editSomething(state)
        state.saveProject()
        XCTAssertFalse(FileManager.default.fileExists(atPath: pkg.path), "不应在旧位置重建空壳工程")
        XCTAssertEqual(state.projectURL?.standardizedFileURL.path, renamed.standardizedFileURL.path)
        XCTAssertNil(state.errorMessage)
        let onDisk = try ProjectPackage.load(renamed).project
        XCTAssertEqual(onDisk.noteEdits[id]?.targetMidi, target)
        state.closeProject()
    }

    /// 工程打开期间被删掉：有没保存的修改时在原位置重建完整工程包（能重新打开），并告诉用户
    @MainActor
    func testDeletedWhileOpenRecreatesFullPackage() async throws {
        let state = R3.makeState(dir: tmp)
        let pkg = try await importClip(state, backing: true)
        try FileManager.default.removeItem(at: pkg)
        let (id, target) = try editSomething(state)
        state.saveProject()
        XCTAssertTrue(ProjectPackage.isIntact(pkg), "应在原位置重建完整工程包")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ProjectPackage.backingURL(in: pkg).path), "伴奏也要写回")
        XCTAssertTrue(state.errorMessage?.contains("重新保存") == true, state.errorMessage ?? "没有提示")
        state.errorMessage = nil
        let original = state.vocalOriginal
        state.closeProject()

        let ok = await R3.openAndWait(state, pkg)
        XCTAssertTrue(ok)
        XCTAssertNil(state.errorMessage)
        XCTAssertEqual(state.noteEdits[id]?.targetMidi, target)
        XCTAssertEqual(state.vocalOriginal, original, "重建的人声应与原来一致")
        XCTAssertNotNil(state.backing)
        state.closeProject()
    }

    /// 没有修改时工程被删：关闭不应把它“复活”
    @MainActor
    func testDeletedWithoutChangesIsNotResurrected() async throws {
        let state = R3.makeState(dir: tmp)
        let pkg = try await importClip(state)
        XCTAssertFalse(state.hasUnsavedChanges)
        try FileManager.default.removeItem(at: pkg)
        state.closeProject()
        XCTAssertFalse(FileManager.default.fileExists(atPath: pkg.path))
        XCTAssertNil(state.errorMessage)
    }

    /// 导出四种内容 × 四种格式：文件能读回、长度对、格式对、没有 NaN；导出中途取消不报错、不弹完成提示
    @MainActor
    func testExportAllContentsAndFormatsAndCancel() async throws {
        let state = R3.makeState(dir: tmp)
        _ = try await importClip(state, seconds: 4, backing: true)
        let frames = state.vocalOriginal.count
        let sr = try XCTUnwrap(state.project?.sampleRate)
        let outDir = tmp.appendingPathComponent("导出 结果", isDirectory: true)
        for content in ExportContent.allCases {
            for format in ExportFormat.allCases {
                let url = outDir.appendingPathComponent("\(content.rawValue)-\(format.rawValue).\(format.fileExtension)")
                state.exportResult = nil
                state.export(to: url, format: format, content: content)
                let done = await R3.wait(300) { state.busy == nil && (state.exportResult != nil || state.errorMessage != nil) }
                XCTAssertTrue(done, "\(content) \(format) 超时")
                XCTAssertNil(state.errorMessage, "\(content) \(format)：\(state.errorMessage ?? "")")
                XCTAssertEqual(state.exportResult?.url, url)
                let back = try AudioFileIO.read(url)
                XCTAssertEqual(back.sampleRate, sr)
                // 带效果的导出在结尾多留混响/延迟尾巴（最多 3 秒，见 MixRenderer）；干声与人声等长
                if content == .tunedDryVocal {
                    XCTAssertEqual(Double(back.frameCount), Double(frames), accuracy: sr * 0.01, "\(content) \(format) 长度")
                } else {
                    XCTAssertGreaterThanOrEqual(Double(back.frameCount), Double(frames) - sr * 0.01, "\(content) \(format) 长度")
                    XCTAssertLessThanOrEqual(Double(back.frameCount), Double(frames) + sr * 3.01, "\(content) \(format) 长度")
                }
                if content == .tunedDryVocal {
                    XCTAssertTrue((1...2).contains(back.channelCount), "\(content) \(format) 声道")
                } else {
                    XCTAssertEqual(back.channelCount, 2, "\(content) \(format) 声道")
                }
                XCTAssertFalse(back.channels.contains { $0.contains { !$0.isFinite } })
                let peak = back.channels.flatMap { $0 }.reduce(Float(0)) { max($0, abs($1)) }
                XCTAssertGreaterThan(peak, 0.01, "\(content) \(format) 不应是静音")
                XCTAssertLessThanOrEqual(peak, 1.0, "\(content) \(format) 削波")
                let file = try AVAudioFile(forReading: url)
                let bits = file.fileFormat.settings[AVLinearPCMBitDepthKey] as? Int
                let isFloat = file.fileFormat.settings[AVLinearPCMIsFloatKey] as? Bool
                switch format {
                case .wav16: XCTAssertEqual(bits, 16)
                case .wav24: XCTAssertEqual(bits, 24)
                case .wav32f: XCTAssertEqual(bits, 32); XCTAssertEqual(isFloat, true)
                case .m4a: XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
                }
            }
        }

        // 取消：导出面板上有“取消”按钮，按下后不报错、不提示完成
        let cancelURL = outDir.appendingPathComponent("取消.wav")
        state.exportResult = nil
        state.export(to: cancelURL, format: .wav24, content: .fullMix)
        XCTAssertEqual(state.busy?.cancellable, true, "导出应该可以取消")
        state.cancelBusy()
        _ = await R3.wait(30) { false }
        XCTAssertNil(state.busy)
        XCTAssertNil(state.exportResult)
        XCTAssertNil(state.errorMessage)
        XCTAssertNotNil(state.project, "取消导出不影响工程")
        state.closeProject()
    }

    /// 导出到没有写权限的地方：中文说明，不崩溃
    @MainActor
    func testExportToReadOnlyFolderExplains() async throws {
        let state = R3.makeState(dir: tmp)
        _ = try await importClip(state, seconds: 3)
        let ro = tmp.appendingPathComponent("只读", isDirectory: true)
        try FileManager.default.createDirectory(at: ro, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ro.path)
        state.export(to: ro.appendingPathComponent("x.wav"), format: .wav24, content: .fullMix)
        let done = await R3.wait(120) { state.busy == nil && (state.exportResult != nil || state.errorMessage != nil) }
        XCTAssertTrue(done)
        let msg = state.errorMessage ?? ""
        XCTAssertTrue(msg.contains("没有权限"), msg)
        XCTAssertNil(state.exportResult)
        state.closeProject()
    }
}
