import Foundation
import VocalCore
import VocalDSP
import VocalPitch

// 命令行参数解析（手写）：--name value / --flag / 位置参数

struct CLIError: Error, CustomStringConvertible {
    var message: String
    var showUsage: Bool = false
    init(_ message: String, usage: Bool = false) { self.message = message; self.showUsage = usage }
    var description: String { message }
}

struct Args {
    var positional: [String] = []
    var options: [String: String] = [:]          // 同一个选项写多次时取最后一次
    var multiOptions: [String: [String]] = [:]   // 同一个选项的所有值（按出现顺序），例如多个 --edit
    var flags: Set<String> = []

    /// valueOptions：需要跟一个值的选项名（不带 --）
    init(_ raw: [String], valueOptions: Set<String>, flagOptions: Set<String>) throws {
        var i = 0
        while i < raw.count {
            let a = raw[i]
            if a.hasPrefix("--") && a.count > 2 {
                var name = String(a.dropFirst(2))
                var inlineValue: String?
                if let eq = name.firstIndex(of: "=") {
                    inlineValue = String(name[name.index(after: eq)...])
                    name = String(name[..<eq])
                }
                if valueOptions.contains(name) {
                    let v: String
                    if let iv = inlineValue {
                        v = iv
                    } else {
                        guard i + 1 < raw.count else { throw CLIError("选项 --\(name) 需要一个值", usage: true) }
                        v = raw[i + 1]
                        i += 1
                    }
                    options[name] = v
                    multiOptions[name, default: []].append(v)
                } else if flagOptions.contains(name) {
                    flags.insert(name)
                } else {
                    throw CLIError("不认识的选项 --\(name)", usage: true)
                }
            } else {
                positional.append(a)
            }
            i += 1
        }
    }

    func double(_ name: String) throws -> Double? {
        guard let s = options[name] else { return nil }
        guard let v = Double(s), v.isFinite else { throw CLIError("--\(name) 的值不是数字：\(s)") }
        return v
    }

    func int(_ name: String) throws -> Int? {
        guard let s = options[name] else { return nil }
        guard let v = Int(s) else { throw CLIError("--\(name) 的值不是整数：\(s)") }
        return v
    }

    func has(_ flag: String) -> Bool { flags.contains(flag) }

    /// 一个选项的所有值（写了几次就有几个）
    func all(_ name: String) -> [String] { multiOptions[name] ?? [] }
}

// MARK: - 小工具

enum Fmt {
    static func f(_ v: Double, _ digits: Int = 2) -> String { String(format: "%.\(digits)f", v) }
    static func db(_ v: Double) -> String { v <= -119.9 ? "-inf" : String(format: "%.2f", v) }
    static func secs(_ v: Double) -> String { String(format: "%.2f s", v) }
}

func now() -> Double { CFAbsoluteTimeGetCurrent() }

func fileURL(_ path: String) -> URL {
    let expanded = (path as NSString).expandingTildeInPath
    return URL(fileURLWithPath: expanded).standardizedFileURL
}

func requireFile(_ path: String) throws -> URL {
    let url = fileURL(path)
    guard FileManager.default.fileExists(atPath: url.path) else { throw CLIError("找不到文件：\(path)") }
    return url
}

/// 解析调性：auto / Ab:major / G#:minor / C:chromatic / chromatic
func parseKey(_ s: String) throws -> MusicalKey? {
    let lower = s.lowercased()
    if lower == "auto" { return nil }
    if lower == "chromatic" { return .chromatic }
    let parts = s.split(separator: ":", maxSplits: 1).map(String.init)
    let notePart = parts[0].replacingOccurrences(of: "♭", with: "b").replacingOccurrences(of: "♯", with: "#")
    let scalePart = parts.count > 1 ? parts[1].lowercased() : "major"
    let names: [String: Int] = ["c": 0, "d": 2, "e": 4, "f": 5, "g": 7, "a": 9, "b": 11]
    guard let first = notePart.first, var pc = names[String(first).lowercased()] else {
        throw CLIError("看不懂的调性：\(s)（例如 Ab:major、F#:minor、auto）")
    }
    for ch in notePart.dropFirst() {
        if ch == "#" { pc += 1 } else if ch == "b" { pc -= 1 } else {
            throw CLIError("看不懂的调性：\(s)（例如 Ab:major、F#:minor、auto）")
        }
    }
    let scale: ScaleKind
    switch scalePart {
    case "major", "maj", "大调": scale = .major
    case "minor", "min", "小调": scale = .minor
    case "chromatic", "chrom": scale = .chromatic
    default: throw CLIError("看不懂的音阶：\(scalePart)（major / minor / chromatic）")
    }
    return MusicalKey(tonic: pc, scale: scale)
}

/// 解析音高：MIDI 数字（可带小数，例如 63、62.5）或音名（例如 Eb4、E♭4、C#5、A4；C4 = 60）
func parseMidi(_ s: String) -> Double? {
    let t = s.trimmingCharacters(in: .whitespaces)
    if let v = Double(t) { return v.isFinite ? v : nil }
    let names: [String: Int] = ["c": 0, "d": 2, "e": 4, "f": 5, "g": 7, "a": 9, "b": 11]
    let chars = Array(t.replacingOccurrences(of: "♭", with: "b").replacingOccurrences(of: "♯", with: "#"))
    guard let first = chars.first, var pc = names[String(first).lowercased()] else { return nil }
    var k = 1
    while k < chars.count, chars[k] == "#" || chars[k] == "b" {
        pc += chars[k] == "#" ? 1 : -1
        k += 1
    }
    guard k < chars.count, let octave = Int(String(chars[k...])), (-1...9).contains(octave) else { return nil }
    return Double((octave + 1) * 12 + pc)
}

/// 解析 --edit 音符编号:目标（目标是 MIDI 数字或音名），按应用里“拖动音块改目标音”的方式生成逐音修改。
/// 编号必须是这次分析里存在的音符（见 vocalcli analyze --notes）；目标必须在 0...127 之间。
func parseNoteEdits(_ values: [String], notes: [Note]) throws -> [Int: NoteEdit] {
    var edits: [Int: NoteEdit] = [:]
    let ids = Set(notes.map(\.id))
    for v in values {
        let parts = v.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let id = Int(parts[0].trimmingCharacters(in: .whitespaces)) else {
            throw CLIError("看不懂的 --edit \(v)（格式：音符编号:目标MIDI，例如 --edit 12:63 或 --edit 12:Eb4）")
        }
        guard ids.contains(id) else {
            let range = notes.isEmpty ? "这段录音里没有找到音符" : "共 \(notes.count) 个音符，编号 \(notes.map(\.id).min()!)–\(notes.map(\.id).max()!)"
            throw CLIError("--edit \(v)：没有编号为 \(id) 的音符（\(range)；编号见 vocalcli analyze --notes）")
        }
        guard let m = parseMidi(parts[1]), m >= 0, m <= 127 else {
            throw CLIError("--edit \(v)：目标音要是 0–127 的 MIDI 数字（可带小数）或音名（例如 Eb4）")
        }
        edits[id] = NoteEdit(targetMidi: m)
    }
    return edits
}

func parseContent(_ s: String) throws -> ExportContent {
    switch s.lowercased() {
    case "full", "fullmix", "mix": return .fullMix
    case "vocal", "vocals": return .vocalWithEffects
    case "dry", "tuned": return .tunedDryVocal
    case "backing", "inst", "accompaniment": return .backing
    default: throw CLIError("--content 只能是 full / vocal / dry / backing")
    }
}

func parseFormat(_ s: String?, url: URL) throws -> ExportFormat {
    guard let s else { return AudioFileIO.exportFormat(forExtension: url.pathExtension) }
    switch s.lowercased() {
    case "wav24", "24": return .wav24
    case "wav16", "16": return .wav16
    case "wav32f", "wav32", "32", "float": return .wav32f
    case "m4a", "aac": return .m4a
    default: throw CLIError("--format 只能是 wav24 / wav16 / wav32f / m4a")
    }
}

/// 预设：--preset-file 指定的 JSON 文件优先，其次 --preset 的 id 或名字，都没有用默认预设
func findPreset(_ id: String?, file: String? = nil) throws -> Preset {
    if let file {
        let url = try requireFile(file)
        do {
            return try JSONDecoder().decode(Preset.self, from: Data(contentsOf: url))
        } catch {
            throw CLIError("预设文件读不出来：\(file)（\(error.localizedDescription)）")
        }
    }
    guard let id else { return PresetLibrary.defaultPreset }
    if let p = PresetLibrary.preset(id: id) { return p }
    if let p = PresetLibrary.all().first(where: { $0.name == id }) { return p }
    let ids = PresetLibrary.all().map(\.id).joined(separator: ", ")
    throw CLIError("没有这个预设：\(id)。可用：\(ids)")
}

/// 终端进度打印：每增加 step 打一行
final class ProgressPrinter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastBucket = -1
    private let label: String
    private let step: Double
    init(_ label: String, step: Double = 0.05) { self.label = label; self.step = step }
    func update(_ p: Double) {
        let bucket = Int((min(max(p, 0), 1) / step).rounded(.down))
        lock.lock()
        let shouldPrint = bucket > lastBucket
        if shouldPrint { lastBucket = bucket }
        lock.unlock()
        if shouldPrint { print("\(label) \(Int((Double(bucket) * step * 100).rounded()))%") }
    }
}
