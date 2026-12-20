import XCTest
import Foundation
@testable import VocalStudio
import VocalCore
import VocalDSP
import VocalPitch

// 【R3】各种输入的导入：格式、位深、采样率、中文/空格文件名、只读目录；不能用的录音要给清楚的中文说明，
// 而且不能留下半成品工程。
final class R3_ImportTests: R3TestCase {

    @MainActor
    func testImportsVariousFormatsAndNames() async throws {
        let v = try vocalClip(seconds: 6)
        let ro = tmp.appendingPathComponent("只读 文件夹", isDirectory: true)
        try FileManager.default.createDirectory(at: ro, withIntermediateDirectories: true)
        let roFile = try writeWAV(v, "只读 录音.wav", in: ro)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ro.path)

        let v48 = AudioData(channels: v.channels.map { Resampler.resample($0, from: v.sampleRate, to: 48000) }, sampleRate: 48000)
        let m4a = tmp.appendingPathComponent("立体声 录音.m4a")
        try AudioFileIO.writeM4A(v.stereo(), to: m4a)
        let inputs: [(URL, Double)] = [
            (try writeWAV(v48, "mono48k.wav", bitDepth: .int24), 48000),
            (try writeWAV(v, "v16.wav", bitDepth: .int16), v.sampleRate),
            (try writeWAV(v, "vfloat.wav", bitDepth: .float32), v.sampleRate),
            (try writeWAV(v, "我的 唱歌 录音 (第1版).wav"), v.sampleRate),
            (m4a, v.sampleRate),
            (roFile, v.sampleRate),
        ]
        let state = R3.makeState(dir: tmp)
        for (url, sr) in inputs {
            let done = await R3.importAndWait(state, url)
            XCTAssertTrue(done, "\(url.lastPathComponent) 导入超时")
            XCTAssertNil(state.errorMessage, "\(url.lastPathComponent)：\(state.errorMessage ?? "")")
            guard let p = state.project, let pkg = state.projectURL else { XCTFail("\(url.lastPathComponent) 没有工程"); continue }
            XCTAssertEqual(p.sampleRate, sr, "\(url.lastPathComponent) 采样率")
            XCTAssertEqual(Double(state.vocalOriginal.count) / sr, 6, accuracy: 0.05, "\(url.lastPathComponent) 时长")
            XCTAssertEqual(state.vocalTuned.count, state.vocalOriginal.count)
            XCTAssertTrue(ProjectPackage.isIntact(pkg))
            XCTAssertEqual(p.presetID, PresetLibrary.defaultPresetID)
            XCTAssertNotNil(p.toneMatch, "导入时应测量音色差异")
            XCTAssertFalse(state.presetModified, "刚导入的工程不应显示“已改动”")
            XCTAssertTrue(pkg.path.hasPrefix(tmp.path), "工程应建在测试目录里，不能写到用户目录")
        }
        // 中文文件名的工程名保持原样（括号、空格都可以用在文件名里）
        XCTAssertTrue(R3.projectPackages(in: tmp).contains { $0.lastPathComponent == "我的 唱歌 录音 (第1版).vocalstudio" })
        state.closeProject()
    }

    @MainActor
    func testRejectsSilentTooShortAndBrokenFilesWithChineseMessage() async throws {
        let state = R3.makeState(dir: tmp)
        let silent = try writeWAV(AudioData(mono: [Float](repeating: 0, count: 44100 * 3), sampleRate: 44100), "静音.wav", bitDepth: .int16)
        let short = try writeWAV(try vocalClip(seconds: 0.4), "太短.wav")
        let empty = tmp.appendingPathComponent("空文件.wav")
        FileManager.default.createFile(atPath: empty.path, contents: Data())
        let fake = tmp.appendingPathComponent("不是音频.m4a")
        try Data("hello, this is not audio".utf8).write(to: fake)

        let cases: [(URL, String)] = [(silent, "几乎没有声音"), (short, "太短"), (empty, "损坏"), (fake, "格式")]
        for (url, keyword) in cases {
            let done = await R3.importAndWait(state, url)
            XCTAssertTrue(done)
            let msg = state.errorMessage ?? ""
            XCTAssertTrue(msg.contains(keyword), "\(url.lastPathComponent) 的提示应说明原因（含“\(keyword)”）：\(msg)")
            XCTAssertFalse(msg.contains("operation couldn"), "提示里不应出现英文系统错误：\(msg)")
            XCTAssertNil(state.project)
            XCTAssertNil(state.busy)
        }
        XCTAssertTrue(R3.projectPackages(in: tmp).isEmpty, "不能用的录音不应留下工程包")
    }

    /// 导入后分析中途取消：工程包要删掉，不能在“最近工程”里留下一个没套预设、没分析的半成品
    @MainActor
    func testCancelDuringAnalysisLeavesNoHalfMadeProject() async throws {
        let v = try vocalClip(seconds: 40, from: 10)
        let url = try writeWAV(v, "取消测试.wav")
        let state = R3.makeState(dir: tmp)
        state.importAudio(url: url, containsBacking: false)
        let reached = await R3.wait(60) { state.busy?.title == "正在分析音高…" || state.project != nil }
        XCTAssertTrue(reached)
        guard state.project == nil else { throw XCTSkip("机器太快，分析阶段没来得及取消") }
        XCTAssertEqual(R3.projectPackages(in: tmp).count, 1, "分析开始前工程包应已建好")
        state.cancelBusy()
        // 后台分析算完、任务走完取消流程后删掉工程包
        _ = await R3.wait(60) { R3.projectPackages(in: self.tmp).isEmpty }
        _ = await R3.wait(1) { false }
        XCTAssertNil(state.project)
        XCTAssertNil(state.busy)
        XCTAssertNil(state.errorMessage, "取消不应报错")
        XCTAssertTrue(R3.projectPackages(in: tmp).isEmpty, "取消后半成品工程包应被删除：\(R3.projectPackages(in: tmp))")
    }

    /// 分离引擎不可用：带伴奏导入直接给出中文说明，当前工程不被关掉
    @MainActor
    func testSeparationUnavailableExplainsAndKeepsCurrentProject() async throws {
        let state = R3.makeState(dir: tmp)
        _ = await R3.wait(10) { state.separationChecked }
        XCTAssertTrue(state.separationChecked)
        XCTAssertFalse(state.separationAvailable)
        let url = try writeWAV(try vocalClip(seconds: 4), "人声.wav")
        let ok = await R3.importAndWait(state, url)
        XCTAssertTrue(ok && state.project != nil)
        let pkg = state.projectURL

        state.importAudio(url: url, containsBacking: true)
        XCTAssertEqual(state.errorMessage, SeparationError.runtimeNotFound.errorDescription)
        XCTAssertTrue(state.errorMessage?.contains("只有人声") == true, "要引导用户改用“只有人声”")
        XCTAssertNotNil(state.project, "引擎不可用时不应关掉当前工程")
        XCTAssertEqual(state.projectURL, pkg)
        XCTAssertNil(state.busy)
        state.closeProject()
    }

    /// 带伴奏导入、分离中途取消：面板关闭、不报错、没有半成品工程，分离子进程被结束并回收。
    /// 用假的“Python”（shell 脚本）当分离引擎，不碰用户真实的分离引擎目录。
    @MainActor
    func testCancelSeparationFromAppStopsChild() async throws {
        let pidFile = tmp.appendingPathComponent("pid.txt")
        let script = tmp.appendingPathComponent("fake-python")
        try "#!/bin/sh\necho $$ > '\(pidFile.path)'\necho 'PROGRESS 0.2'\nexec /bin/sleep 60\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let model = tmp.appendingPathComponent("model.th")
        try Data(count: 8).write(to: model)
        let rt = SeparationRuntime(pythonPath: script.path, pythonPaths: [], modelPath: model.path)

        let state = R3.makeState(dir: tmp)
        state.separationLocator = { rt }
        state.refreshSeparationRuntime()
        _ = await R3.wait(10) { state.separationAvailable }
        let mixURL = try writeWAV(try vocalClip(seconds: 4).stereo(), "带伴奏.wav")
        state.importAudio(url: mixURL, containsBacking: true)
        let running = await R3.wait(30) { FileManager.default.fileExists(atPath: pidFile.path) && state.busy?.cancellable == true }
        XCTAssertTrue(running, "分离没有开始")
        XCTAssertEqual(state.busy?.title, "正在分离人声和伴奏…")
        _ = await R3.wait(3) { (state.busy?.progress ?? 0) > 0.1 }
        XCTAssertGreaterThan(state.busy?.progress ?? 0, 0.1, "进度应从子进程传到界面")
        let pid = try XCTUnwrap(pid_t(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        state.cancelBusy()
        XCTAssertNil(state.busy)
        let gone = await R3.wait(10) {
            if kill(pid, 0) == 0 { return false }
            return errno == ESRCH
        }
        XCTAssertTrue(gone, "分离子进程应被结束并回收")
        XCTAssertNil(state.errorMessage)
        XCTAssertNil(state.project)
        XCTAssertTrue(R3.projectPackages(in: tmp).isEmpty)
    }

    /// 分离进行中退出应用：分离子进程要马上结束（以前会在退出后继续跑几分钟）
    @MainActor
    func testQuitDuringSeparationStopsChild() async throws {
        let pidFile = tmp.appendingPathComponent("pid.txt")
        let script = tmp.appendingPathComponent("fake-python")
        try "#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec /bin/sleep 60\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let model = tmp.appendingPathComponent("model.th")
        try Data(count: 8).write(to: model)
        let rt = SeparationRuntime(pythonPath: script.path, pythonPaths: [], modelPath: model.path)
        let state = R3.makeState(dir: tmp)
        state.separationLocator = { rt }
        state.refreshSeparationRuntime()
        _ = await R3.wait(10) { state.separationAvailable }
        state.importAudio(url: try writeWAV(try vocalClip(seconds: 3).stereo(), "mix.wav"), containsBacking: true)
        let running = await R3.wait(30) { FileManager.default.fileExists(atPath: pidFile.path) }
        XCTAssertTrue(running)
        let pid = try XCTUnwrap(pid_t(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        state.prepareForQuit()
        let gone = await R3.wait(5) {
            if kill(pid, 0) == 0 { return false }
            return errno == ESRCH
        }
        XCTAssertTrue(gone, "退出时分离子进程应被结束")
        XCTAssertTrue(R3.projectPackages(in: tmp).isEmpty)
    }

    /// 分离引擎可以注入：换成能找到的配置后，refreshSeparationRuntime 能更新状态
    @MainActor
    func testSeparationLocatorInjection() async throws {
        let state = R3.makeState(dir: tmp)
        _ = await R3.wait(10) { state.separationChecked }
        XCTAssertFalse(state.separationAvailable)
        let fake = SeparationRuntime(pythonPath: "/usr/bin/true", pythonPaths: [], modelPath: "/dev/null")
        state.separationLocator = { fake }
        state.refreshSeparationRuntime()
        let ok = await R3.wait(10) { state.separationAvailable }
        XCTAssertTrue(ok)
    }
}
