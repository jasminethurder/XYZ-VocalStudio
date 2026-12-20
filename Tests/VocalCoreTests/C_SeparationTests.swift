import XCTest
@testable import VocalCore
import VocalDSP

final class C_SeparationTests: XCTestCase {
    let work = LocalTestAudio.workDir

    func runtimeOrSkip() throws -> SeparationRuntime {
        guard let rt = SeparationEngine.locateRuntime() else { throw XCTSkip("本机没有 Demucs 运行环境") }
        return rt
    }

    func testLocateRuntime() throws {
        let rt = try runtimeOrSkip()
        let fm = FileManager.default
        XCTAssertTrue(fm.isExecutableFile(atPath: rt.pythonPath))
        XCTAssertTrue(rt.modelPath.hasSuffix(".th"))
        XCTAssertTrue(fm.fileExists(atPath: rt.modelPath))
        XCTAssertFalse(rt.pythonPaths.isEmpty)
        // 某个 PYTHONPATH 目录里有 demucs 包
        XCTAssertTrue(rt.pythonPaths.contains { fm.fileExists(atPath: $0 + "/demucs") }, "\(rt.pythonPaths)")
        XCTAssertTrue(SeparationEngine.isValid(rt))
        // 缓存的结果一致
        XCTAssertEqual(SeparationEngine.locateRuntime(), rt)
        // 坏的运行环境
        XCTAssertFalse(SeparationEngine.isValid(SeparationRuntime(pythonPath: "/nope/python", pythonPaths: [], modelPath: rt.modelPath)))
        XCTAssertNil(SeparationEngine.runtime(inWorkDir: URL(fileURLWithPath: "/tmp/nope-\(UUID().uuidString)")))
    }

    /// 没有 runtime.json 时的自动搜索：Codex 工作目录里的 env/bin/python + demsep + 模型
    func testCodexWorkDirDetection() throws {
        let workURL = URL(fileURLWithPath: work, isDirectory: true)
        guard FileManager.default.fileExists(atPath: workURL.appendingPathComponent("env/bin/python").path) else {
            throw XCTSkip("没有 Codex 工作目录")
        }
        let rt = try XCTUnwrap(SeparationEngine.runtime(inWorkDir: workURL))
        XCTAssertTrue(rt.pythonPath.hasSuffix("work/env/bin/python"))
        XCTAssertEqual(rt.pythonPaths, [work + "demsep"])
        XCTAssertTrue(rt.modelPath.hasSuffix("models/hub/checkpoints/955717e8-8726e21a.th"))
        XCTAssertTrue(SeparationEngine.isValid(rt))
    }

    func testRuntimeJSONRoundTrip() throws {
        let rt = SeparationRuntime(pythonPath: "/a/python", pythonPaths: ["/a/demsep"], modelPath: "/a/m.th")
        let back = try JSONDecoder().decode(SeparationRuntime.self, from: JSONEncoder().encode(rt))
        XCTAssertEqual(back, rt)
    }

    func testScriptLooksRight() {
        let s = SeparationEngine.script
        XCTAssertTrue(s.contains("PROGRESS"))
        XCTAssertTrue(s.contains("DONE"))
        XCTAssertTrue(s.contains("apply_model"))
        XCTAssertTrue(s.contains("mps"))
        XCTAssertTrue(s.contains("split=True"))
        XCTAssertGreaterThan(SeparationEngine.performanceCoreCount(), 0)
    }

    func testMissingRuntimeFails() async {
        let mix = AudioData(channels: [[Float](repeating: 0.1, count: 1000)], sampleRate: 44100)
        do {
            _ = try await SeparationEngine.separate(mix, runtime: SeparationRuntime(pythonPath: "/nope", pythonPaths: [], modelPath: "/nope"),
                                                    quality: .fast, progress: { _ in })
            XCTFail("应该失败")
        } catch SeparationError.runtimeNotFound {
        } catch {
            XCTFail("错误类型不对：\(error)")
        }
    }

    /// 真实分离一小段（约 8 秒），检查：人声 + 伴奏 = 原混音、长度一致、与之前 Demucs 结果高度相似
    func testRealSeparationExcerpt() async throws {
        let rt = try runtimeOrSkip()
        let fullURL = URL(fileURLWithPath: work + "full32.wav")
        let refURL = URL(fileURLWithPath: work + "vocals.wav")
        guard FileManager.default.fileExists(atPath: fullURL.path), FileManager.default.fileExists(atPath: refURL.path) else {
            throw XCTSkip("没有测试素材")
        }
        let full = try AudioFileIO.read(fullURL)
        let ref = try AudioFileIO.read(refURL)
        let start = 44100 * 70, n = 44100 * 8
        let mix = AudioData(channels: full.channels.map { Array($0[start..<(start + n)]) }, sampleRate: 44100)
        let refV = AudioData(channels: ref.channels.map { Array($0[start..<(start + n)]) }, sampleRate: 44100)

        let progress = ProgressLog()
        let (vocals, backing) = try await SeparationEngine.separate(mix, runtime: rt, quality: .fast, progress: { progress.add($0) })
        XCTAssertEqual(vocals.frameCount, n)
        XCTAssertEqual(backing.frameCount, n)
        XCTAssertEqual(vocals.channelCount, 2)
        var maxErr: Float = 0
        for c in 0..<2 {
            for i in 0..<n { maxErr = max(maxErr, abs(vocals.channels[c][i] + backing.channels[c][i] - mix.channels[c][i])) }
        }
        XCTAssertLessThan(maxErr, 1e-6, "人声 + 伴奏 应精确等于原混音")
        let values = progress.values
        XCTAssertGreaterThan(values.count, 3)
        XCTAssertEqual(values.last ?? 0, 1, accuracy: 1e-9)
        XCTAssertEqual(values, values.sorted(), "进度应单调")
        // 与之前（shifts=2）的分离结果相关性（中段，避开边缘）
        let corr = correlation(vocals.mono(), refV.mono(), range: 22050..<(n - 22050))
        XCTAssertGreaterThan(corr, 0.95, "与参照人声的相关系数 \(corr)")
    }

    /// 48 kHz 输入：内部转 44.1 kHz 再转回，长度和还原都要对
    func testRealSeparationResamplePath() async throws {
        let rt = try runtimeOrSkip()
        let fullURL = URL(fileURLWithPath: work + "full32.wav")
        guard FileManager.default.fileExists(atPath: fullURL.path) else { throw XCTSkip("没有测试素材") }
        let full = try AudioFileIO.read(fullURL)
        let start = 44100 * 40, n = 44100 * 5
        let mix44 = AudioData(channels: full.channels.map { Array($0[start..<(start + n)]) }, sampleRate: 44100)
        let mix48 = mix44.resampled(to: 48000)
        let (vocals, backing) = try await SeparationEngine.separate(mix48, runtime: rt, quality: .fast, progress: { _ in })
        XCTAssertEqual(vocals.sampleRate, 48000)
        XCTAssertEqual(vocals.frameCount, mix48.frameCount)
        XCTAssertEqual(backing.frameCount, mix48.frameCount)
        var maxErr: Float = 0
        for c in 0..<2 {
            for i in 0..<mix48.frameCount { maxErr = max(maxErr, abs(vocals.channels[c][i] + backing.channels[c][i] - mix48.channels[c][i])) }
        }
        XCTAssertLessThan(maxErr, 1e-6)
        // 人声不是全零，也不是原混音
        let vr = vocals.channels[0].reduce(0) { $0 + Double($1 * $1) }
        let mr = mix48.channels[0].reduce(0) { $0 + Double($1 * $1) }
        XCTAssertGreaterThan(vr, mr * 0.05)
        XCTAssertLessThan(vr, mr * 1.5)
    }

    /// 取消：子进程要被结束，抛出 cancelled
    func testCancellationTerminatesProcess() async throws {
        let rt = try runtimeOrSkip()
        // 60 秒的噪声，足够跑一阵子
        var rng = Dither(seed: 3)
        let n = 44100 * 60
        let noise = (0..<n).map { _ in Float(rng.tpdf() * 0.1) }
        let mix = AudioData(channels: [noise, noise], sampleRate: 44100)
        let started = Date()
        let task = Task {
            try await SeparationEngine.separate(mix, runtime: rt, quality: .best, progress: { _ in })
        }
        try await Task.sleep(nanoseconds: 3_000_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("应该被取消")
        } catch SeparationError.cancelled {
        } catch is CancellationError {
        } catch {
            XCTFail("错误类型不对：\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 20, "取消后应很快结束")
    }

    func correlation(_ a: [Float], _ b: [Float], range: Range<Int>) -> Double {
        var sxy = 0.0, sxx = 0.0, syy = 0.0
        for i in range { let x = Double(a[i]), y = Double(b[i]); sxy += x * y; sxx += x * x; syy += y * y }
        return sxy / sqrt(max(sxx * syy, 1e-30))
    }
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var v: [Double] = []
    func add(_ x: Double) { lock.lock(); v.append(x); lock.unlock() }
    var values: [Double] { lock.lock(); defer { lock.unlock() }; return v }
}
