import Foundation
import AppKit
import VocalCore
import VocalDSP
import VocalPitch

// 【D 负责】应用自检：VocalStudio --selftest <人声音频> [--selftest-dir <临时目录>]
// 走一遍真实的界面流程：按“只有人声”导入 → 等分析和修音完成 → 改参数和一个音符 → 撤销/重做 →
// 静音播放 1 秒 → 导出 WAV → 保存后重新打开工程 → 打印每一步的结果和耗时 → 退出（全部通过退出码 0）。

@MainActor
enum SelfTestRunner {
    private static var started = false

    static var requestedPath: String? {
        let args = CommandLine.arguments
        guard !args.contains("--snapshot"), let i = args.firstIndex(of: "--selftest"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static func runIfRequested(state: AppState) async {
        guard let path = requestedPath, !started else { return }
        started = true
        let ok = await run(state: state, path: path)
        exit(ok ? 0 : 1)
    }

    private static func log(_ s: String) {
        FileHandle.standardOutput.write(("[自检] " + s + "\n").data(using: .utf8)!)
    }

    private static func sleep(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }

    /// 轮询等待条件成立，返回是否在超时前成立
    private static func wait(timeout: Double, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            await sleep(0.05)
        }
        return cond()
    }

    static func run(state: AppState, path: String) async -> Bool {
        var failures: [String] = []
        func check(_ ok: Bool, _ what: String) {
            log((ok ? "  ✓ " : "  ✗ ") + what)
            if !ok { failures.append(what) }
        }
        let args = CommandLine.arguments
        let baseDir: URL
        if let i = args.firstIndex(of: "--selftest-dir"), i + 1 < args.count {
            baseDir = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        } else {
            baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("VocalStudio-selftest-\(getpid())", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        state.projectsDirectoryOverride = baseDir
        state.recordsRecentProjects = false
        let input = URL(fileURLWithPath: path)
        log("输入：\(input.path)")
        log("临时目录：\(baseDir.path)")
        guard FileManager.default.fileExists(atPath: input.path) else {
            log("找不到输入文件")
            return false
        }
        let total = Date()

        // 1. 导入（默认按“只有人声”；带 --selftest-mix 时按“有伴奏”走人声分离，并先测一次取消）
        let withBacking = args.contains("--selftest-mix")
        var t0 = Date()
        if withBacking {
            _ = await wait(timeout: 30) { state.separationChecked }
            check(state.separationAvailable, "找到人声分离引擎")
            state.importAudio(url: input, containsBacking: true)
            _ = await wait(timeout: 60) { state.busy?.cancellable == true }
            await sleep(3)
            state.cancelBusy()
            await sleep(1.5)
            check(state.busy == nil && state.project == nil && state.errorMessage == nil, "分离中途取消：面板关闭、没有报错、没有半成品工程")
            t0 = Date()
            state.importAudio(url: input, containsBacking: true)
        } else {
            state.importAudio(url: input, containsBacking: false)
        }
        var lastLogged = -1.0
        var lastTitle = ""
        let imported = await wait(timeout: 1800) {
            if let b = state.busy {
                if b.title != lastTitle { lastTitle = b.title; lastLogged = -1; log(String(format: "  [%.1f 秒] %@", Date().timeIntervalSince(t0), b.title)) }
                if let p = b.progress, p - lastLogged >= 0.2 { lastLogged = p; log(String(format: "    进度 %.0f%%", p * 100)) }
            }
            return (state.project != nil && state.busy == nil) || state.errorMessage != nil
        }
        let importTime = Date().timeIntervalSince(t0)
        if let err = state.errorMessage { log("导入出错：\(err)") }
        check(imported && state.project != nil && state.errorMessage == nil,
              String(format: withBacking ? "导入 + 人声分离 + 分析 + 首次修音（%.2f 秒）" : "导入 + 分析 + 首次修音（%.2f 秒）", importTime))
        if withBacking {
            check(state.backing?.channelCount == 2 && state.backing?.frameCount == state.vocalOriginal.count, "分离出立体声伴奏，长度与人声一致")
        }
        guard let project = state.project, let analysis = state.analysis else {
            log("没有工程，自检中止")
            return false
        }
        log(String(format: "  时长 %.2f 秒，采样率 %.0f，%d 帧，%d 个音符，调性 %@，换气 %d 处，输入电平 %+.1f dB，预设 %@",
                   state.transport.duration, project.sampleRate, analysis.track.frameCount, analysis.notes.count,
                   project.pitch.key.displayName, analysis.breaths.count, project.mix.vocal.inputTrimDb, project.presetID ?? "无"))
        check(state.vocalTuned.count == state.vocalOriginal.count && !state.vocalOriginal.isEmpty, "修音后人声与原声等长（\(state.vocalTuned.count) 样本）")
        check(state.correctedCurve.count == analysis.track.frameCount, "修音曲线帧数与分析一致")
        check(state.projectURL.map { FileManager.default.fileExists(atPath: ProjectPackage.projectURL(in: $0).path) } ?? false, "工程包已写盘")

        // 2. 响度补偿
        t0 = Date()
        let measured = await wait(timeout: 600) { !state.isMeasuringLoudness }
        check(measured, String(format: "响度补偿测量（%.2f 秒）：补偿 %+.2f dB，原声对齐 %+.2f dB",
                               Date().timeIntervalSince(t0), state.makeupGainDb, state.bypassGainDb))

        // 3. 改参数（每步间隔 0.7 秒，成为独立的撤销步骤）
        let curveBefore = state.correctedCurve
        let undoBase = state.canUndo
        t0 = Date()
        var p = state.pitchSettings
        p.centerAmount = min(1, p.centerAmount + 0.3)
        state.pitchSettings = p
        let curveTime = Date().timeIntervalSince(t0)
        let changedFrames = zip(curveBefore, state.correctedCurve).filter { a, b in a.isFinite && b.isFinite && abs(a - b) > 1e-4 }.count
        log(String(format: "  音准居中 → %.0f%%，修音曲线同步重算 %.1f ms，%d 帧变化", p.centerAmount * 100, curveTime * 1000, changedFrames))
        check(!undoBase && state.canUndo, "改参数后可以撤销")
        await sleep(0.7)

        let reverbBefore = state.mixSettings.vocal.reverb.levelDb
        var m = state.mixSettings
        m.vocal.reverb.levelDb = min(0, reverbBefore + 3)
        state.mixSettings = m
        await sleep(0.7)

        // 找一个中间位置、够长的音，往上移一个半音
        let notes = analysis.notes
        let candidate = notes.filter { $0.endFrame - $0.startFrame >= 20 }.dropFirst(notes.count / 3).first ?? notes.first
        var noteOK = true
        var tunedBefore = state.vocalTuned
        if let note = candidate {
            _ = await wait(timeout: 300) { !state.isRenderingTune }
            tunedBefore = state.vocalTuned
            let before = state.correctedCurve
            let target = state.targetMidi(of: note) + 1
            t0 = Date()
            state.setNoteTarget(note.id, midi: target)
            let rendered = await wait(timeout: 300) { !state.isRenderingTune }
            let renderTime = Date().timeIntervalSince(t0)
            let mid = (note.startFrame + note.endFrame) / 2
            let shift = mid < state.correctedCurve.count && mid < before.count ? Double(state.correctedCurve[mid] - before[mid]) : .nan
            log(String(format: "  音符 #%d（%@，%.2f–%.2f 秒）目标 → %@：中间帧移动 %.2f 半音；后台修音渲染 %.2f 秒",
                       note.id, PitchMath.noteName(Int(note.detectedMidi.rounded())),
                       analysis.track.time(ofFrame: note.startFrame), analysis.track.time(ofFrame: note.endFrame),
                       PitchMath.noteName(Int(target.rounded())), shift, renderTime))
            check(state.noteEdits[note.id]?.targetMidi == target, "音符修改已记录")
            check(rendered, "修音后台渲染完成")
            let hop = analysis.track.hopSize
            let s0 = note.startFrame * hop, s1 = min(note.endFrame * hop, state.vocalTuned.count, tunedBefore.count)
            var diff = 0.0
            if s1 > s0 { for i in s0..<s1 { diff += Double(abs(state.vocalTuned[i] - tunedBefore[i])) } }
            log(String(format: "  该音符区间修音后波形平均变化 %.5f", s1 > s0 ? diff / Double(s1 - s0) : 0))
            noteOK = state.noteEdits[note.id] != nil

            // 4. 撤销 / 重做
            state.undo()
            check(state.noteEdits[note.id] == nil, "撤销：音符修改被撤掉")
            check(abs(state.mixSettings.vocal.reverb.levelDb - m.vocal.reverb.levelDb) < 1e-9, "撤销一步不影响更早的混响修改")
            state.undo()
            check(abs(state.mixSettings.vocal.reverb.levelDb - reverbBefore) < 1e-9, "再撤销：混响电平恢复")
            state.redo()
            check(abs(state.mixSettings.vocal.reverb.levelDb - m.vocal.reverb.levelDb) < 1e-9, "重做：混响电平回来")
            state.redo()
            check(state.noteEdits[note.id]?.targetMidi == target, "重做：音符修改回来")
            check(!state.canRedo, "重做到底后不能再重做")
            _ = await wait(timeout: 300) { !state.isRenderingTune }
        } else {
            check(false, "没有可编辑的音符")
            noteOK = false
        }
        _ = noteOK

        // 4b. 切换预设、音色匹配开关都能撤销（开关和 EQ 一起回来）
        if let before = state.project,
           let other = state.presets.first(where: { $0.isBuiltIn && $0.id != before.presetID }) {
            state.applyPreset(other)
            let switched = state.currentPresetID == other.id
            state.undo()
            let p1 = state.project
            check(switched && p1?.mix == before.mix && p1?.pitch == before.pitch && p1?.presetID == before.presetID,
                  "切换预设（\(other.name)）后撤销：设置和预设名都恢复")
        }
        if let tm = state.toneMatch {
            let eq = state.mixSettings.vocal.eq
            state.setToneMatchEnabled(!tm.enabled)
            let toggled = state.toneMatch?.enabled == !tm.enabled
            state.undo()
            check(toggled && state.toneMatch?.enabled == tm.enabled && state.mixSettings.vocal.eq == eq,
                  "“按录音匹配音色”开关撤销：开关和 EQ 一起恢复")
        }
        _ = await wait(timeout: 300) { !state.isRenderingTune }

        // 5. 静音播放 1 秒
        state.playback.outputVolume = 0
        state.seek(to: min(5, state.transport.duration * 0.2))
        let startTime = state.transport.currentTime
        state.errorMessage = nil
        state.play()
        if let err = state.errorMessage {
            log("  播放跳过：\(err)")
        } else {
            await sleep(1.0)
            let meters = state.playback.meters()
            state.pause()
            let advanced = state.transport.currentTime - startTime
            check(advanced > 0.5 && advanced < 1.8, String(format: "静音播放 1 秒，播放头前进 %.2f 秒（输出峰值 L %.1f dB）", advanced, meters.outputPeakLDb))
            // A/B 切换和跳转在播放中也要正常
            state.play()
            state.setABMode(.original)
            await sleep(0.3)
            state.seek(to: 1)
            await sleep(0.3)
            state.setABMode(.processed)
            state.pause()
            check(state.transport.currentTime >= 1 && state.transport.currentTime < 2.5, String(format: "播放中 A/B 切换 + 跳转后位置 %.2f 秒", state.transport.currentTime))

            // 播放中改音符：后台重算修音后热替换缓冲（交叉淡化），播放不中断、输出没有异常值
            if let note = analysis.notes.filter({ $0.endFrame - $0.startFrame >= 30 }).dropFirst(notes.count / 2).first {
                let start = analysis.track.time(ofFrame: note.startFrame)
                state.seek(to: max(0, start - 0.25))
                state.playback.startCapture()
                state.play()
                t0 = Date()
                state.setNoteTarget(note.id, midi: state.targetMidi(of: note) - 1)
                let swapped = await wait(timeout: 60) { !state.isRenderingTune }
                let swapTime = Date().timeIntervalSince(t0)
                await sleep(0.4)
                let stillPlaying = state.transport.isPlaying
                state.pause()
                let captured = state.playback.stopCapture()
                var maxJump: Float = 0, peak: Float = 0, bad = 0
                for i in 1..<max(1, captured.count) {
                    let a = captured[i], b = captured[i - 1]
                    if !a.isFinite { bad += 1; continue }
                    maxJump = max(maxJump, abs(a - b))
                    peak = max(peak, abs(a))
                }
                check(swapped && stillPlaying && bad == 0 && !captured.isEmpty,
                      String(format: "播放中改音符：%.2f 秒后换上新修音，播放未中断；截取 %d 样本，峰值 %.3f，相邻样本最大跳变 %.3f",
                             swapTime, captured.count, peak, maxJump))
                state.undo()
                _ = await wait(timeout: 60) { !state.isRenderingTune }
            }
        }

        // 6. 导出：先测一次中途取消，再正式导出 WAV
        let cancelURL = baseDir.appendingPathComponent("selftest-cancelled.wav")
        state.errorMessage = nil
        state.exportResult = nil
        state.export(to: cancelURL, format: .wav24, content: .fullMix)
        let cancellable = state.busy?.cancellable == true
        state.cancelBusy()
        await sleep(0.3)
        check(cancellable && state.busy == nil && state.exportResult == nil && state.errorMessage == nil,
              "导出中途取消：面板关闭、不报错、不提示完成")
        let exportURL = baseDir.appendingPathComponent("selftest-export.wav")
        t0 = Date()
        state.exportResult = nil
        state.export(to: exportURL, format: .wav24, content: .fullMix)
        let exported = await wait(timeout: 900) { state.busy == nil && (state.exportResult != nil || state.errorMessage != nil) }
        if let err = state.errorMessage { log("  导出出错：\(err)") }
        let exportTime = Date().timeIntervalSince(t0)
        if let r = state.exportResult {
            log(String(format: "  导出 %@：%.2f 秒，综合响度 %.2f LUFS，真峰值 %.2f dBTP，时长 %.2f 秒",
                       r.url.lastPathComponent, exportTime, r.integratedLUFS, r.truePeakDb, r.duration))
        }
        let readBack = try? AudioFileIO.read(exportURL)
        check(exported && state.exportResult != nil && readBack != nil, "导出 WAV 并能读回")
        if let rb = readBack {
            // 完整混音结尾会多留混响/延迟尾巴（最多 3 秒，见 MixRenderer），不能比人声短
            let expected = state.vocalOriginal.count
            let tol = Int(project.sampleRate * 0.01)
            check(rb.frameCount >= expected - tol && rb.frameCount <= expected + Int(project.sampleRate * 3) + tol,
                  String(format: "导出长度 %d 样本（人声 %d，结尾尾巴 %.2f 秒），%d 声道",
                         rb.frameCount, expected, Double(rb.frameCount - expected) / project.sampleRate, rb.channelCount))
            var bad = 0
            for ch in rb.channels { for v in ch where !v.isFinite { bad += 1 } }
            check(bad == 0, "导出文件没有 NaN/Inf")
        }
        check(!FileManager.default.fileExists(atPath: cancelURL.path), "取消的导出没有留下文件")

        // 7. 保存、关闭、重新打开
        guard let url = state.projectURL else { return false }
        let editsBefore = state.noteEdits
        let pitchBefore = state.pitchSettings
        state.saveProject()
        state.closeProject()
        check(!state.hasProject, "关闭工程")
        t0 = Date()
        state.openProject(url: url)
        let reopened = await wait(timeout: 900) { (state.project != nil && state.busy == nil) || state.errorMessage != nil }
        check(reopened && state.noteEdits == editsBefore && state.pitchSettings == pitchBefore,
              String(format: "重新打开工程，设置和音符修改都在（%.2f 秒）", Date().timeIntervalSince(t0)))
        state.closeProject()

        log(String(format: "总耗时 %.1f 秒", Date().timeIntervalSince(total)))
        if failures.isEmpty {
            log("全部通过")
            return true
        }
        log("失败 \(failures.count) 项：")
        for f in failures { log("  - " + f) }
        return false
    }
}
