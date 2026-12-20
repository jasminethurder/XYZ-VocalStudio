import XCTest
import Foundation
@testable import VocalStudio
import VocalCore
import VocalDSP
import VocalPitch

// 【R3】应用层测试的公共工具：临时目录、素材剪辑、等待条件、建一个不碰用户目录的 AppState。

enum R3 {
    static let work = LocalTestAudio.workDir

    /// 读真实素材的一段（秒）。没有素材时跳过测试。
    static func clip(_ name: String, from start: Double, seconds: Double) throws -> AudioData {
        let path = work + name
        guard FileManager.default.fileExists(atPath: path) else { throw XCTSkip("没有测试素材 \(path)") }
        let a = try AudioFileIO.read(URL(fileURLWithPath: path))
        let s = min(a.frameCount, Int(start * a.sampleRate))
        let n = min(a.frameCount - s, Int(seconds * a.sampleRate))
        return AudioData(channels: a.channels.map { Array($0[s..<(s + n)]) }, sampleRate: a.sampleRate)
    }

    /// 合成的“唱歌”：几段带颤音的谐波音（没有素材时也能跑的流程测试用）
    static func synthVocal(seconds: Double, sampleRate: Double = 44100) -> AudioData {
        let n = Int(seconds * sampleRate)
        var x = [Float](repeating: 0, count: n)
        let notes: [Double] = [57, 59, 60, 62, 64, 62, 60, 59]
        let noteLen = 0.5
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let k = Int(t / noteLen) % notes.count
            let local = t.truncatingRemainder(dividingBy: noteLen)
            guard local > 0.06 else { continue }   // 音与音之间留一点空隙
            let f0 = 440 * pow(2, (notes[k] - 69 + 0.3 * sin(2 * .pi * 5.5 * t) * 0.3) / 12)
            var v = 0.0
            for h in 1...6 { v += sin(2 * .pi * f0 * Double(h) * t) / Double(h * h) }
            let env = min(1, (local - 0.06) / 0.03) * min(1, (noteLen - local) / 0.05)
            x[i] = Float(0.3 * v * env)
        }
        return AudioData(mono: x, sampleRate: sampleRate)
    }

    @MainActor
    static func makeState(dir: URL) -> AppState {
        let s = AppState()
        s.projectsDirectoryOverride = dir.appendingPathComponent("projects", isDirectory: true)
        s.userPresetsDirectoryOverride = dir.appendingPathComponent("presets", isDirectory: true)
        s.recordsRecentProjects = false
        s.separationLocator = { nil }
        s.refreshSeparationRuntime()
        s.playback.outputVolume = 0
        return s
    }

    /// 轮询等待（主线程让出给后台任务的回调）
    @MainActor
    static func wait(_ timeout: Double = 120, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return cond()
    }

    /// 导入一个文件并等到装载完成（或出错）
    @MainActor
    static func importAndWait(_ state: AppState, _ url: URL, containsBacking: Bool = false, timeout: Double = 300) async -> Bool {
        state.errorMessage = nil
        state.importAudio(url: url, containsBacking: containsBacking)
        return await wait(timeout) { (state.project != nil && state.busy == nil) || (state.busy == nil && state.errorMessage != nil) }
    }

    @MainActor
    static func openAndWait(_ state: AppState, _ url: URL, timeout: Double = 300) async -> Bool {
        state.errorMessage = nil
        state.openProject(url: url)
        return await wait(timeout) { (state.project != nil && state.busy == nil) || (state.busy == nil && state.errorMessage != nil) }
    }

    /// 修音后台渲染结束
    @MainActor
    static func waitTune(_ state: AppState, timeout: Double = 120) async -> Bool {
        await wait(timeout) { state.isTuneUpToDate && !state.isRenderingTune }
    }

    static func projectPackages(in dir: URL) -> [URL] {
        let d = dir.appendingPathComponent("projects", isDirectory: true)
        let items = (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.pathExtension == ProjectPackage.fileExtension }
    }

    static func maxAbsDiff(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return .infinity }
        var m: Float = 0
        for i in a.indices { m = max(m, abs(a[i] - b[i])) }
        return m
    }
}

/// 每个测试一个临时目录，测试结束删掉
class R3TestCase: XCTestCase {
    var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("R3-\(type(of: self))-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tmp {
            // 只读目录要先恢复权限才能删
            if let e = FileManager.default.enumerator(at: tmp, includingPropertiesForKeys: nil) {
                for case let u as URL in e { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path) }
            }
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    /// 写一个测试用 WAV
    @discardableResult
    func writeWAV(_ audio: AudioData, _ name: String, bitDepth: WAVBitDepth = .int24, in dir: URL? = nil) throws -> URL {
        let url = (dir ?? tmp).appendingPathComponent(name)
        try AudioFileIO.writeWAV(audio, to: url, bitDepth: bitDepth)
        return url
    }

    /// 唱歌素材（有真实素材用真实素材，没有就用合成的）
    func vocalClip(seconds: Double, from start: Double = 30) throws -> AudioData {
        if FileManager.default.fileExists(atPath: R3.work + "Vocal.wav") {
            return try R3.clip("Vocal.wav", from: start, seconds: seconds)
        }
        return R3.synthVocal(seconds: seconds)
    }
}
