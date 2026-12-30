import Foundation
import VocalDSP
import VocalPitch

// 【C 负责】工程包（文件夹，扩展名 .vocalstudio，Info.plist 里声明为 package）：
//   project.json         Project（JSON，带缩进，键排序）
//   audio/vocal.wav      人声（单声道 32 位浮点，未修音）
//   audio/backing.wav    伴奏（立体声 32 位浮点，可无）
//   audio/source.<ext>   导入的原始文件拷贝（可无）
//   cache/analysis.json  VocalAnalysis 缓存（可删，删了重新分析）
// save() 原子写入（先写临时文件再替换）。

public struct LoadedProject: Sendable {
    public var url: URL
    public var project: Project
    public var vocal: AudioData          // 单声道
    public var backing: AudioData?       // 立体声
    public var analysis: VocalAnalysis?  // 有缓存才有
}

/// 工程包读写错误（中文说明，直接给用户看）
public enum ProjectPackageError: LocalizedError {
    case notAProject(String)
    case damaged(String)
    case cannotWrite(String)
    public var errorDescription: String? {
        switch self {
        case .notAProject(let s): return "这不是一个工程：\(s)"
        case .damaged(let s): return "工程文件损坏，无法读取：\(s)"
        case .cannotWrite(let s): return "无法保存工程：\(s)"
        }
    }
}

public enum ProjectPackage {
    public static let fileExtension = "vocalstudio"

    public static func vocalURL(in pkg: URL) -> URL { pkg.appendingPathComponent("audio/vocal.wav") }
    public static func backingURL(in pkg: URL) -> URL { pkg.appendingPathComponent("audio/backing.wav") }
    public static func projectURL(in pkg: URL) -> URL { pkg.appendingPathComponent("project.json") }
    public static func analysisURL(in pkg: URL) -> URL { pkg.appendingPathComponent("cache/analysis.json") }

    /// 工程包是否完整在位（project.json 和人声文件都在）。工程打开期间被移动/改名/删除时用来判断，
    /// 避免自动保存在旧位置“重建”出一个只有 project.json、打不开的空壳。
    public static func isIntact(_ pkg: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: projectURL(in: pkg).path) && fm.fileExists(atPath: vocalURL(in: pkg).path)
    }

    /// 导入原始文件的拷贝（没有则为 nil）
    public static func sourceURL(in pkg: URL) -> URL? {
        let dir = pkg.appendingPathComponent("audio", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        guard let name = items.sorted().first(where: { $0.hasPrefix("source.") }) else { return nil }
        return dir.appendingPathComponent(name)
    }

    /// 新建工程包并写入音频。vocal 会被混成单声道；backing 会被转成立体声、转到 vocal 的采样率；
    /// 工程长度取两者中较长的（伴奏短就补零，伴奏长就给人声补静音，不截掉伴奏的尾奏）。
    public static func create(at url: URL, project: Project, vocal: AudioData, backing: AudioData?, sourceFile: URL?) throws -> LoadedProject {
        guard vocal.frameCount > 0, vocal.sampleRate > 0 else { throw AudioFileError.empty }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: url.appendingPathComponent("audio", isDirectory: true), withIntermediateDirectories: true)
            try fm.createDirectory(at: url.appendingPathComponent("cache", isDirectory: true), withIntermediateDirectories: true)
        } catch {
            throw ProjectPackageError.cannotWrite("\(url.path)（\(AudioFileIO.describe(error))）")
        }

        let sr = vocal.sampleRate
        var vocalSamples = vocal.mono()
        var alignedBacking: AudioData?
        if let b = backing {
            let resampled = b.stereo().resampled(to: sr)
            // 伴奏比人声长（例如“分别导入”时伴奏还有尾奏）：人声在结尾补静音到伴奏的长度，不截掉尾奏
            if resampled.frameCount > vocalSamples.count {
                vocalSamples += [Float](repeating: 0, count: resampled.frameCount - vocalSamples.count)
            }
            alignedBacking = resampled.padded(to: vocalSamples.count)
        }
        let monoVocal = AudioData(mono: vocalSamples, sampleRate: sr)

        var p = project
        p.sampleRate = sr
        p.hasBacking = alignedBacking != nil
        if p.sourceFileName == nil, let s = sourceFile { p.sourceFileName = s.lastPathComponent }
        p.modifiedAt = Date()

        try AudioFileIO.writeWAV(monoVocal, to: vocalURL(in: url), bitDepth: .float32)
        if let b = alignedBacking {
            try AudioFileIO.writeWAV(b, to: backingURL(in: url), bitDepth: .float32)
        } else {
            try? fm.removeItem(at: backingURL(in: url))
        }
        // 旧的分析缓存（重名覆盖时）已经不对应新音频
        try? fm.removeItem(at: analysisURL(in: url))

        if let src = sourceFile, fm.fileExists(atPath: src.path) {
            if let old = sourceURL(in: url) { try? fm.removeItem(at: old) }
            let ext = src.pathExtension.isEmpty ? "audio" : src.pathExtension.lowercased()
            let dst = url.appendingPathComponent("audio/source.\(ext)")
            // 拷贝失败不影响工程本身
            try? fm.copyItem(at: src, to: dst)
        }

        try save(p, to: url)
        return LoadedProject(url: url, project: p, vocal: monoVocal, backing: alignedBacking, analysis: nil)
    }

    public static func load(_ url: URL) throws -> LoadedProject {
        let fm = FileManager.default
        let pURL = projectURL(in: url)
        guard fm.fileExists(atPath: pURL.path) else {
            throw ProjectPackageError.notAProject("\(url.lastPathComponent) 里没有 project.json")
        }
        var project: Project
        do {
            let data = try Data(contentsOf: pURL)
            project = try makeDecoder().decode(Project.self, from: data)
        } catch {
            throw ProjectPackageError.damaged("project.json（\(error is DecodingError ? "内容格式不对，可能被别的程序改坏了" : AudioFileIO.describe(error))）")
        }

        let vURL = vocalURL(in: url)
        guard fm.fileExists(atPath: vURL.path) else {
            throw ProjectPackageError.damaged("缺少人声文件 audio/vocal.wav")
        }
        let vocalFile = try AudioFileIO.read(vURL)
        let vocal = AudioData(mono: vocalFile.mono(), sampleRate: vocalFile.sampleRate)
        project.sampleRate = vocal.sampleRate

        var backing: AudioData?
        let bURL = backingURL(in: url)
        if fm.fileExists(atPath: bURL.path) {
            let b = try AudioFileIO.read(bURL)
            backing = align(b, sampleRate: vocal.sampleRate, frames: vocal.frameCount)
        }
        project.hasBacking = backing != nil

        var analysis: VocalAnalysis?
        let aURL = analysisURL(in: url)
        if let data = try? Data(contentsOf: aURL),
           let a = try? makeDecoder().decode(VocalAnalysis.self, from: data),
           a.track.sampleRate > 0, a.track.hopSize > 0,
           abs(Double(a.track.frameCount) * a.track.frameDuration - vocal.duration) < 0.25 {
            // 缓存的时长要和人声一致，否则说明音频换过了，丢掉缓存重新分析
            analysis = a
        }
        return LoadedProject(url: url, project: project, vocal: vocal, backing: backing, analysis: analysis)
    }

    /// 原子写入 project.json
    public static func save(_ project: Project, to url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let data = try makeEncoder(pretty: true).encode(project)
            try data.write(to: projectURL(in: url), options: .atomic)
        } catch {
            throw ProjectPackageError.cannotWrite("\(url.lastPathComponent)（\(AudioFileIO.describe(error))）")
        }
    }

    public static func saveAnalysis(_ analysis: VocalAnalysis, to url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url.appendingPathComponent("cache", isDirectory: true), withIntermediateDirectories: true)
            let data = try makeEncoder(pretty: false).encode(analysis)
            try data.write(to: analysisURL(in: url), options: .atomic)
        } catch {
            throw ProjectPackageError.cannotWrite("分析缓存（\(AudioFileIO.describe(error))）")
        }
    }

    /// 默认工程位置：~/Music/XYZ VocalStudio/<name>.vocalstudio（重名自动加序号）
    public static func defaultLocation(forName name: String) -> URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music/XYZ VocalStudio", isDirectory: true)
        return uniqueLocation(in: dir, name: name)
    }

    /// 在指定文件夹里找一个不重名的工程包位置（“名字”“名字 2”“名字 3”…）
    public static func uniqueLocation(in dir: URL, name: String) -> URL {
        let base = sanitizedName(name)
        let fm = FileManager.default
        var candidate = dir.appendingPathComponent("\(base).\(fileExtension)", isDirectory: true)
        var n = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(base) \(n).\(fileExtension)", isDirectory: true)
            n += 1
        }
        return candidate
    }

    // MARK: - 内部

    /// 文件名里不能用的字符换掉；空名字用“未命名”
    static func sanitizedName(_ name: String) -> String {
        var s = name.trimmingCharacters(in: .whitespacesAndNewlines)
        for ch in ["/", ":", "\\", "\0"] { s = s.replacingOccurrences(of: ch, with: "-") }
        while s.hasPrefix(".") { s.removeFirst() }
        if s.isEmpty { s = "未命名" }
        if s.count > 120 { s = String(s.prefix(120)) }
        return s
    }

    /// 转成立体声，重采样到 sampleRate，补零/截断到 frames
    static func align(_ audio: AudioData, sampleRate: Double, frames: Int) -> AudioData {
        audio.alignedStereo(sampleRate: sampleRate, frames: frames)
    }

    static func makeEncoder(pretty: Bool) -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys]
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(isoFormatter().string(from: date))
        }
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return e
    }

    static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self) {
                if let date = isoFormatter().date(from: s) { return date }
                let plain = ISO8601DateFormatter()
                if let date = plain.date(from: s) { return date }
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "日期格式不对：\(s)")
            }
            // 兼容数字时间戳
            return Date(timeIntervalSinceReferenceDate: try c.decode(Double.self))
        }
        d.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return d
    }

    /// ISO8601（带毫秒）。ISO8601DateFormatter 不是线程安全的 Sendable，每次新建
    static func isoFormatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }
}

// MARK: - AudioData 小工具（C 新增）

public extension AudioData {
    /// 重采样到指定采样率（各声道分别用高质量重采样）；采样率相同则原样返回
    func resampled(to rate: Double) -> AudioData {
        guard rate > 0, sampleRate > 0, rate != sampleRate else { return self }
        return AudioData(channels: channels.map { Resampler.resample($0, from: sampleRate, to: rate) }, sampleRate: rate)
    }

    /// 低于这个采样率的录音（电话录音等 8/16/22 kHz）导入时先转成 44.1 kHz 再处理：
    /// 预设里的高频 EQ、混响都按正常采样率设计，在 8 kHz 下会超出奈奎斯特频率；AAC 在低采样率下也只能用很低的码率。
    static let minimumProcessingSampleRate: Double = 32000

    /// 导入用：采样率太低时转成 44.1 kHz，其余原样返回
    func upsampledForProcessing() -> AudioData {
        sampleRate > 0 && sampleRate < AudioData.minimumProcessingSampleRate ? resampled(to: 44100) : self
    }

    /// 转成立体声、重采样到 sampleRate、补零/截断到 frames（伴奏对齐人声用）
    func alignedStereo(sampleRate rate: Double, frames: Int) -> AudioData {
        stereo().resampled(to: rate).padded(to: frames)
    }
}

// MARK: - 导入后的自动设置（C 新增，应用和命令行共用）

public extension Project {
    /// 自动输入电平：让歌唱段平均电平约为 −20 dBFS，限制在 ±24 dB
    static func autoInputTrimDb(activeRMSDb: Double) -> Double {
        guard activeRMSDb.isFinite, activeRMSDb > -100 else { return 0 }
        return min(max(-20 - activeRMSDb, -24), 24)
    }

    /// 先按人声设置调性和共同输入电平。独立双轨会在应用预设后再用 balanceImportedTracks 校准伴奏。
    mutating func applyAutoSettings(from analysis: VocalAnalysis) {
        pitch.key = analysis.detectedKey
        let trim = Project.autoInputTrimDb(activeRMSDb: analysis.activeRMSDb)
        mix.vocal.inputTrimDb = trim
        mix.backing.inputTrimDb = trim
    }
}
