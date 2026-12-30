import Foundation
import VocalDSP
import VocalPitch

/// 工程（存为 project.json，放在 .vocalstudio 工程包里）
public struct Project: Codable, Equatable, Sendable {
    public static let currentFormatVersion = 1

    public var formatVersion: Int
    public var name: String
    public var createdAt: Date
    public var modifiedAt: Date
    public var sourceFileName: String?       // 导入的原始文件名（只作记录）
    public var hasBacking: Bool
    public var separated: Bool               // 人声/伴奏是否由本软件分离得到
    public var sampleRate: Double
    public var pitch: PitchCorrectionSettings
    public var noteEdits: [Int: NoteEdit]
    public var timing: TimingSettings?
    public var mix: MixSettings
    public var presetID: String?
    /// 按录音匹配音色（导入时测量；nil = 旧工程或未测量）。启用时，应用预设会自动按补偿曲线修正 EQ。
    public var toneMatch: ToneMatchState?
    /// 时间轴剪辑：保留哪些片段（原始录音里的时间，秒；见 TimelineEdit）。nil = 整段（旧工程没有这个字段，也是整段）。
    /// 非破坏：原始音频、音符分析、修音都不动，播放和导出时只用这些片段。
    public var clips: [TimelineClip]?

    public init(name: String, sampleRate: Double, hasBacking: Bool, separated: Bool = false, sourceFileName: String? = nil,
                pitch: PitchCorrectionSettings = .init(), noteEdits: [Int: NoteEdit] = [:], mix: MixSettings = .init(),
                presetID: String? = nil, createdAt: Date = Date()) {
        self.formatVersion = Project.currentFormatVersion
        self.name = name
        self.createdAt = createdAt
        self.modifiedAt = createdAt
        self.sourceFileName = sourceFileName
        self.hasBacking = hasBacking
        self.separated = separated
        self.sampleRate = sampleRate
        self.pitch = pitch
        self.noteEdits = noteEdits
        self.mix = mix
        self.presetID = presetID
    }
}

public enum ExportFormat: String, Codable, CaseIterable, Sendable, Identifiable {
    case wav24, wav16, wav32f, m4a
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .wav24: return "WAV 24 位（推荐）"
        case .wav16: return "WAV 16 位"
        case .wav32f: return "WAV 32 位浮点"
        case .m4a: return "M4A（AAC 256 kbps，体积小）"
        }
    }
    public var fileExtension: String { self == .m4a ? "m4a" : "wav" }
}

public enum ExportContent: String, Codable, CaseIterable, Sendable, Identifiable {
    case fullMix, vocalWithEffects, tunedDryVocal, backing
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .fullMix: return "完整混音（人声 + 伴奏）"
        case .vocalWithEffects: return "只要人声（带效果）"
        case .tunedDryVocal: return "只要修音后的干声"
        case .backing: return "只要伴奏"
        }
    }
}
