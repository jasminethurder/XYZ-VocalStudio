import XCTest
import Foundation
@testable import VocalCore

// 【R3】分离取消：用一个假的“Python”（shell 脚本，记下自己的进程号和工作目录后一直睡），
// 不依赖真实的 Demucs，也不动用户的 ~/Library/Application Support/XYZ VocalStudio/Separator/。
// 取消后：抛出 cancelled、子进程已结束且被回收（不留僵尸）、临时工作目录被删掉。
final class R3_SeparationCancelTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("R3-sep-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tmp { try? FileManager.default.removeItem(at: tmp) }
    }

    /// 假运行环境：python = 记录 pid / 参数后 exec sleep 的脚本
    static func fakeRuntime(in dir: URL, sleepSeconds: Int = 60) throws -> (SeparationRuntime, pidFile: URL, argsFile: URL) {
        let pidFile = dir.appendingPathComponent("pid.txt")
        let argsFile = dir.appendingPathComponent("args.txt")
        let script = dir.appendingPathComponent("fake-python")
        let text = """
        #!/bin/sh
        echo "$3" > '\(argsFile.path)'
        echo $$ > '\(pidFile.path)'
        echo "PROGRESS 0.10"
        exec /bin/sleep \(sleepSeconds)
        """
        try text.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let model = dir.appendingPathComponent("model.th")
        try Data(count: 16).write(to: model)
        return (SeparationRuntime(pythonPath: script.path, pythonPaths: [dir.path], modelPath: model.path), pidFile, argsFile)
    }

    /// 进程是否还存在（僵尸进程也算存在：kill(pid, 0) 对没回收的僵尸也会成功）
    static func processExists(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    static func waitFor(_ timeout: Double, _ cond: @escaping () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return cond()
    }

    func testCancelTerminatesAndReapsChildAndCleansWorkDir() async throws {
        let (rt, pidFile, argsFile) = try Self.fakeRuntime(in: tmp)
        let mix = AudioData(channels: [[Float](repeating: 0.1, count: 44100), [Float](repeating: -0.1, count: 44100)], sampleRate: 44100)
        let progress = ProgressLogR3()
        let task = Task {
            try await SeparationEngine.separate(mix, runtime: rt, quality: .fast, progress: { progress.add($0) })
        }
        let started = await Self.waitFor(20) { FileManager.default.fileExists(atPath: pidFile.path) }
        XCTAssertTrue(started, "假 Python 没有启动")
        _ = await Self.waitFor(5) { progress.values.contains { $0 > 0.05 } }
        XCTAssertTrue(progress.values.contains { $0 > 0.05 }, "应收到子进程报告的进度：\(progress.values)")
        let pidText = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(pid_t(pidText))
        XCTAssertTrue(Self.processExists(pid))

        let t0 = Date()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("应该被取消")
        } catch SeparationError.cancelled {
        } catch is CancellationError {
        } catch {
            XCTFail("错误类型不对：\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 6, "取消后应很快结束")
        let gone = await Self.waitFor(5) { !Self.processExists(pid) }
        XCTAssertTrue(gone, "子进程 \(pid) 应已结束并被回收（不留僵尸）")
        // 临时工作目录（脚本第 3 个参数是输入 wav，在工作目录里）应被删掉
        let inputPath = try String(contentsOf: argsFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(inputPath.hasSuffix("input.wav"), inputPath)
        let workDir = URL(fileURLWithPath: inputPath).deletingLastPathComponent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir.path), "临时工作目录应被删掉：\(workDir.path)")
    }

    /// 子进程自己出错退出：给出中文错误，不卡住
    func testChildFailureReportsChineseError() async throws {
        let script = tmp.appendingPathComponent("bad-python")
        try "#!/bin/sh\necho 'Traceback: 模型坏了' >&2\nexit 3\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let model = tmp.appendingPathComponent("m.th")
        try Data(count: 4).write(to: model)
        let rt = SeparationRuntime(pythonPath: script.path, pythonPaths: [], modelPath: model.path)
        let mix = AudioData(channels: [[Float](repeating: 0.1, count: 4410)], sampleRate: 44100)
        do {
            _ = try await SeparationEngine.separate(mix, runtime: rt, quality: .fast, progress: { _ in })
            XCTFail("应该失败")
        } catch let e as SeparationError {
            let msg = e.errorDescription ?? ""
            XCTAssertTrue(msg.contains("人声分离失败") && msg.contains("模型坏了"), msg)
        }
    }
}

final class ProgressLogR3: @unchecked Sendable {
    private let lock = NSLock()
    private var v: [Double] = []
    func add(_ x: Double) { lock.lock(); v.append(x); lock.unlock() }
    var values: [Double] { lock.lock(); defer { lock.unlock() }; return v }
}
