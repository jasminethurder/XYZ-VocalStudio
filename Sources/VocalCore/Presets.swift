import Foundation
import VocalDSP
import VocalPitch

// 【C 负责】预设。内置预设按用户之前的偏好（docs/偏好参考-*.md，本机资料，不在仓库里）设计；用户预设存在
// ~/Library/Application Support/XYZ VocalStudio/Presets/*.json。
// apply 时保留：调性（key）、referenceA4、inputTrimDb（人声和伴奏）、每个音的手动修改。
//
// 设计依据（详见本机的 docs/偏好参考-*.md）。下面提到的 vocal.wav、mellow-vox.wav 等校准录音也只在本机。第二轮（R5）用真实录音逐项重新校准：输入是软件自己从原始手机录音分离出的
// vocal.wav / backing.wav，用 vocalcli render 渲染，再用独立的 numpy/scipy 脚本测量（不信软件自带的表）。
// - 用户的录音（手机录音 + Demucs 分离）原声偏暗。用户最喜欢的“温润贴耳版”人声（mellow-vox.wav）不是简单地
//   整体提亮：按 20 ms 一帧分类对比，元音帧的高频（5–16 kHz）比原声高约 +13～+16 dB，而“丝、是、轻”这类齿音帧
//   几乎不提（甚至略降）。上一版只在长期平均上对齐，元音高频比参照暗 6～9 dB（听起来发闷），齿音反而和参照一样响。
//   这里用“很强的高频提亮（高架 + 9 kHz 钟形）+ 最多 12 dB 的齿音控制”近似：齿音控制在 EQ 之前，最多压 12 dB，
//   阈值 −38 dBFS（压缩补偿增益 +4 dB 之后），演唱时约 28% 的时间在动；元音高频比上一版亮约 +5～+6 dB，
//   齿音帧与上一版持平（≤ +0.8 dB），长期频带与 mellow-vox 在 140 Hz–15.4 kHz 各段相差 ≤ 0.5 dB。
// - 动态：参照版几乎没有整体压缩（只在最响处收 1～2 dB），而上一版压缩平均 3 dB，把换气、字头字尾和齿音相对
//   抬高了 4～7 dB。现在压缩阈值 −18、比例 1.5（平均约 1 dB），补偿 +4 dB；换气减弱 4.5 dB（温润贴耳、流行柔润 8 dB，见下）。
//   （inputTrim 把歌唱段平均电平定在约 −20 dBFS；轻声提升阈值约 −25 dBFS；刺耳控制阈值 −27.5 dBFS 左右。）
// - EQ 每段增益不超过 ±12 dB：给音色匹配（ToneMatch.adjustedEQ，结果夹在 EQ 的 ±18 dB 范围内）留出至少 6 dB 的修正余量。
// - 空间效果按“湿声比干声低多少 dB（整首 RMS）”校准：温润贴耳 −23.5 dB、流行柔润 −16.7 dB（与文档实测一致），
//   清透抒情 −20、贴耳清晰 −28、KTV −12.5、电音 −17.5。混响输入有高低切，所以 levelDb 要比目标高几 dB。
// - 人声/伴奏比例：把成品拆成“a × 参照人声 + 伴奏”实测，两版成品“人声 − 伴奏”分别约 5.7 LU（温润贴耳）和
//   5.3 LU（流行柔润），原录音约 6.6 LU。预设按约 6.0 / 5.6 LU 设（略偏人声），贴耳清晰和 KTV 约 6.9 LU（人声更靠前），
//   原声自然保持原录音比例。人声推子的绝对值看起来偏低（−3～−2 dB），是因为压缩补偿增益放在了前面。
// - 成品响度 −12 LUFS、真峰值 −1.5 dBTP（两版成品实测 −12.1 LUFS / −1.5～−1.6 dBTP）。
// 第三轮（P1）：
// - 底噪压低（noiseGate，见 noiseGate(...)）：分离出来的人声在停顿处有分离残留、底噪、口水声，参照版做过手动处理；
//   而预设在 6–10 kHz 提亮很多，会把这些嘶嘶声一起抬上去。除“原声自然”外都开（阈值 −50 dBFS，比歌唱段低 30 dB）。
//   实测（温润贴耳，100 ms 块，按能量平均）：歌中停顿处的残留比 mellow-vox 响 5.7 → 3.4 dB，开头 3 s 串音 +16.5 → +10.6 dB；
//   歌唱帧衰减中位 0、95 分位 0 dB；响度、真峰值、各频段、湿声比、“人声 − 伴奏”变化都 ≤ 0.16 dB。
//   注意：参照版开头 3 s 被手动切成了数字静音（比原声低约 60 dB），向下扩展器最多压 20～24 dB，不追这一项。
// - 换气减弱：温润贴耳、流行柔润从 4.5 改成 8 dB。参照版的换气比原声低得多；开着底噪压低，24 处换气平均比参照响
//   +5.2 dB（4.5）→ +2.2 dB（8），更接近。换气最轻的一处减弱 8 dB 后约 −54 dBFS，所以底噪压低阈值取 −50 而不是 −46，
//   否则这口气的收尾会再被压 7～8 dB。
// - EQ 频段名字按这一段在这个预设里实际做的事起（见 eq(...)）：第 5 段在 7 kHz 以上提升时叫“明亮度”，不再叫“齿音区”。

public struct Preset: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var summary: String          // 一句话说明听感
    public var isBuiltIn: Bool
    public var pitch: PitchCorrectionSettings
    public var mix: MixSettings

    public init(id: String, name: String, summary: String, isBuiltIn: Bool, pitch: PitchCorrectionSettings, mix: MixSettings) {
        self.id = id
        self.name = name
        self.summary = summary
        self.isBuiltIn = isBuiltIn
        self.pitch = pitch
        self.mix = mix
    }

    public func apply(to project: inout Project) {
        var p = pitch
        p.key = project.pitch.key
        p.referenceA4 = project.pitch.referenceA4
        var m = mix
        m.vocal.inputTrimDb = project.mix.vocal.inputTrimDb
        m.backing.inputTrimDb = project.mix.backing.inputTrimDb
        // 预设的 EQ 是按校准录音调的；按这条录音的音色差异修正（见 ToneMatch）
        if let tm = project.toneMatch, tm.enabled {
            m.vocal.eq = ToneMatch.adjustedEQ(m.vocal.eq, compensation: tm.compensationDb, sampleRate: project.sampleRate)
        }
        project.pitch = p
        project.mix = m
        project.presetID = id
    }
}

public enum PresetLibrary {
    public static let defaultPresetID = "warm-intimate"
    public static var builtIn: [Preset] { BuiltInPresets.all }
    public static var defaultPreset: Preset {
        builtIn.first { $0.id == defaultPresetID } ?? Preset(id: defaultPresetID, name: "温润贴耳", summary: "", isBuiltIn: true, pitch: .init(), mix: .init())
    }
    public static var userPresetsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XYZ VocalStudio/Presets", isDirectory: true)
    }
    public static func userPresets() -> [Preset] { userPresets(in: userPresetsDirectory) }
    public static func saveUserPreset(_ preset: Preset) throws { _ = try saveUserPreset(preset, in: userPresetsDirectory) }
    public static func deleteUserPreset(id: String) throws { try deleteUserPreset(id: id, in: userPresetsDirectory) }
    public static func all() -> [Preset] { builtIn + userPresets() }

    // MARK: - 新增的便捷方法

    /// 按 id 找预设（内置优先，再找用户预设）
    public static func preset(id: String) -> Preset? {
        builtIn.first { $0.id == id } ?? userPresets().first { $0.id == id }
    }

    /// 新的用户预设 id
    public static func newUserPresetID() -> String { "user-" + UUID().uuidString.lowercased() }

    /// 用当前工程的设置生成一个“我的预设”（不保存；保存用 saveUserPreset）
    public static func makeUserPreset(name: String, from project: Project, summary: String = "") -> Preset {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var mix = project.mix
        // 输入电平是跟录音走的，不存进预设
        mix.vocal.inputTrimDb = 0
        mix.backing.inputTrimDb = 0
        var pitch = project.pitch
        pitch.key = .chromatic
        return Preset(id: newUserPresetID(), name: trimmed.isEmpty ? "我的预设" : trimmed,
                      summary: summary.isEmpty ? "我自己保存的设置" : summary,
                      isBuiltIn: false, pitch: pitch, mix: mix)
    }

    /// 读取指定文件夹里的用户预设（按名字排序；坏文件跳过）
    public static func userPresets(in dir: URL) -> [Preset] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        let decoder = JSONDecoder()
        var result: [Preset] = []
        for name in names where name.hasSuffix(".json") && !name.hasPrefix(".") {
            let url = dir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url), var p = try? decoder.decode(Preset.self, from: data) else { continue }
            p.isBuiltIn = false
            result.append(p)
        }
        return result.sorted { a, b in
            let c = a.name.localizedStandardCompare(b.name)
            return c == .orderedSame ? a.id < b.id : c == .orderedAscending
        }
    }

    /// 保存用户预设到指定文件夹，返回实际保存的预设（必要时生成新 id）
    @discardableResult
    public static func saveUserPreset(_ preset: Preset, in dir: URL) throws -> Preset {
        var p = preset
        p.isBuiltIn = false
        let builtInIDs = Set(BuiltInPresets.all.map(\.id))
        if p.id.isEmpty || builtInIDs.contains(p.id) || !isSafeFileName(p.id) {
            p.id = newUserPresetID()
        }
        if p.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { p.name = "我的预设" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try encoder.encode(p)
            try data.write(to: dir.appendingPathComponent("\(p.id).json"), options: .atomic)
        } catch {
            throw PresetError.cannotSave(error.localizedDescription)
        }
        return p
    }

    public static func deleteUserPreset(id: String, in dir: URL) throws {
        guard isSafeFileName(id), !BuiltInPresets.all.contains(where: { $0.id == id }) else { return }
        let url = dir.appendingPathComponent("\(id).json")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw PresetError.cannotDelete(error.localizedDescription)
        }
    }

    private static func isSafeFileName(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 100 && !s.hasPrefix(".") && !s.contains("/") && !s.contains(":") && !s.contains("\\")
    }
}

public enum PresetError: LocalizedError {
    case cannotSave(String)
    case cannotDelete(String)
    public var errorDescription: String? {
        switch self {
        case .cannotSave(let s): return "无法保存预设：\(s)"
        case .cannotDelete(let s): return "无法删除预设：\(s)"
        }
    }
}

// MARK: - 内置预设

enum BuiltInPresets {
    /// 计算一次，之后复用（EQ 频段的 id 固定，保证每次取到的预设完全相等）
    static let all: [Preset] = [warmIntimate, popSmooth, clearBallad, closeClear, fineGrain, natural, ktvHall, hardTune]

    /// 由字符串得到固定的 UUID（FNV-1a 128 位折叠），保证内置预设的 EQ 频段 id 每次都一样
    static func stableUUID(_ key: String) -> UUID {
        var h1: UInt64 = 0xcbf2_9ce4_8422_2325
        var h2: UInt64 = 0x84222325_cbf29ce4
        for b in key.utf8 {
            h1 = (h1 ^ UInt64(b)) &* 0x0000_0100_0000_01B3
            h2 = (h2 ^ UInt64(b)) &* 0x0000_0100_0000_01B3 &+ 0x9E37_79B9
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { bytes[i] = UInt8((h1 >> (8 * UInt64(i))) & 0xFF); bytes[8 + i] = UInt8((h2 >> (8 * UInt64(i))) & 0xFF) }
        bytes[6] = (bytes[6] & 0x0F) | 0x40   // version 4 样式
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// 6 段 EQ（与 EQSettings.defaultBands 的结构一致）：低架、钟形 ×4、高架。每段给 (频率, 增益, Q)。
    /// 中文用途名按这一段在预设里实际做的事起（P1）：界面上看到“齿音区 +7 dB”会让人以为在加齿音，
    /// 其实 9 kHz 钟形提升是在加亮度（齿音由齿音控制另外压住）。
    /// - 第 3 段（闷/箱声区）：衰减或不动叫“闷/箱声”，提升叫“中频饱满”；
    /// - 第 4 段（清晰区）：明显提升（≥ 3 dB）叫“清晰度”，否则叫“清晰/刺耳”；
    /// - 第 5 段：7 kHz 以上的提升叫“明亮度”，否则（在齿音区附近、不动或衰减）叫“齿音区”；
    /// - 第 1、2、6 段固定为“低频”“厚度”“空气感”。全平的 EQ（原声自然）和默认 EQ 的名字完全一样。
    static func eq(_ preset: String,
                   low: (Double, Double, Double),
                   body: (Double, Double, Double),
                   box: (Double, Double, Double),
                   presence: (Double, Double, Double),
                   sibilance: (Double, Double, Double),
                   air: (Double, Double, Double),
                   enabled: Bool = true) -> EQSettings {
        func band(_ i: Int, _ kind: EQBandKind, _ v: (Double, Double, Double), _ label: String) -> EQBand {
            EQBand(id: stableUUID("\(preset)#eq\(i)"), kind: kind, enabled: true, frequency: v.0, gainDb: v.1, q: v.2, label: label)
        }
        return EQSettings(enabled: enabled, bands: [
            band(0, .lowShelf, low, "低频"),
            band(1, .peak, body, "厚度"),
            band(2, .peak, box, box.1 > 0 ? "中频饱满" : "闷/箱声"),
            band(3, .peak, presence, presence.1 >= 3 ? "清晰度" : "清晰/刺耳"),
            band(4, .peak, sibilance, sibilance.0 >= 7000 && sibilance.1 > 0 ? "明亮度" : "齿音区"),
            band(5, .highShelf, air, "空气感"),
        ])
    }

    /// 底噪压低（P1）：把人声停顿处的分离残留、底噪、口水声压下去，唱的地方不动。
    /// 阈值 −50 dBFS：inputTrim 把歌唱段平均电平定在约 −20 dBFS，阈值比它低 30 dB。用户真实录音里，歌中停顿的
    /// 残留约 −56～−60 dBFS（偶尔冒到 −46），最轻的换气减弱 8 dB 之后约 −54 dBFS，两者很接近：阈值 −46 时能多压
    /// 约 1 dB 残留，但会把最轻的那口气再压 7～8 dB（“吃掉”换气收尾）；−50 时换气收尾最多只少 0.3 dB。
    /// 实测（温润贴耳）：歌唱帧（高于 activeRMS − 20 dB，或活动度高）衰减中位 0、95 分位 0 dB；
    /// 歌中停顿处的残留（按能量平均）从比参照 mellow-vox 响 5.7 dB 降到约 3 dB，开头 3 s 的串音从 +16.5 dB 降到约 +10 dB。
    static func noiseGate(ratio: Double = 3, rangeDb: Double = 20, holdMs: Double = 80, releaseMs: Double = 150) -> NoiseGateSettings {
        NoiseGateSettings(enabled: true, thresholdDb: -50, ratio: ratio, rangeDb: rangeDb, attackMs: 2, holdMs: holdMs, releaseMs: releaseMs)
    }

    // MARK: 1. 温润贴耳（默认）

    /// 新的“音色基础”：轻压缩（阈值 −18、比例 1.5、补偿 +4 dB）+ 齿音控制（4.3 kHz 起、−38 dBFS、最多 12 dB）。
    /// 补偿增益放在压缩器里，齿音/刺耳控制看到的电平因此高约 2.5 dB；人声推子相应调低。其他预设在此基础上改。
    static func baseCompressor(thresholdDb: Double = -18, ratio: Double = 1.5, attackMs: Double = 10, releaseMs: Double = 140,
                               makeupDb: Double = 4.0) -> CompressorSettings {
        CompressorSettings(enabled: true, thresholdDb: thresholdDb, ratio: ratio, attackMs: attackMs, releaseMs: releaseMs,
                           kneeDb: 6, makeupDb: makeupDb)
    }

    static let baseDeEsser = DeEsserSettings(enabled: true, frequency: 4300, thresholdDb: -38, maxReductionDb: 12)

    static var warmIntimate: Preset {
        let vocal = VocalChainSettings(
            highPassEnabled: true, highPassHz: 90,
            noiseGate: noiseGate(),
            leveler: LevelerSettings(enabled: true, thresholdDb: -25, maxBoostDb: 1.5, gateDb: -40),
            compressor: baseCompressor(),
            deEsser: baseDeEsser,
            harshness: HarshnessSettings(enabled: true, lowHz: 1500, highHz: 4600, thresholdDb: -27.5, maxReductionDb: 1.8),
            eq: eq("warm-intimate",
                   low: (165, -4.0, 0.8), body: (270, 0.3, 1.0), box: (650, -0.5, 1.4),
                   presence: (1750, 7.6, 0.55), sibilance: (9000, 7.0, 0.8), air: (6000, 10.0, 0.707)),
            saturation: SaturationSettings(enabled: true, drive: 0.22, mix: 0.2, lowHz: 200, highHz: 3000, warmth: 0.6),
            room: ReverbSettings.defaultRoom,
            reverb: ReverbSettings(enabled: true, preDelayMs: 62, decaySeconds: 1.15, highDecayRatio: 0.56, size: 0.5,
                                   diffusion: 0.8, lowCutHz: 350, highCutHz: 5700, width: 0.9, levelDb: -16.8, duckingDb: 3),
            delay: DelaySettings(enabled: false),
            volumeDb: -2.6, pan: 0)
        let backing = BackingSettings(volumeDb: -1.0, duckingEnabled: true, duckLowMidDb: 1.25, duckPresenceDb: 1.95,
                                      duckBroadbandDb: 0, highShelfDb: -0.6)
        let pitch = PitchCorrectionSettings(enabled: true, centerAmount: 0.55, driftAmount: 0.14, vibratoAmount: 1.0,
                                            transitionMs: 60, preserveAttackMs: 60, style: .natural, hardRetuneMs: 15,
                                            breathReductionDb: 8)
        return Preset(id: "warm-intimate", name: "温润贴耳",
                      summary: "温柔、像在耳边轻唱：声音有厚度又清楚，齿音和换气声收得柔和，混响很轻，伴奏稍退。适合抒情慢歌。",
                      isBuiltIn: true, pitch: pitch,
                      mix: MixSettings(vocal: vocal, backing: backing, master: master()))
    }

    // MARK: 2. 流行柔润

    static var popSmooth: Preset {
        let vocal = VocalChainSettings(
            highPassEnabled: true, highPassHz: 90,
            noiseGate: noiseGate(),
            leveler: LevelerSettings(enabled: true, thresholdDb: -24, maxBoostDb: 1.9, gateDb: -50),
            compressor: baseCompressor(),
            deEsser: baseDeEsser,
            harshness: HarshnessSettings(enabled: true, lowHz: 2220, highHz: 3940, thresholdDb: -29.5, maxReductionDb: 2.9),
            eq: eq("pop-smooth",
                   low: (165, -4.0, 0.8), body: (270, 0.3, 1.0), box: (650, -0.5, 1.4),
                   presence: (1750, 7.6, 0.55), sibilance: (9000, 7.0, 0.8), air: (6000, 10.0, 0.707)),
            saturation: SaturationSettings(enabled: true, drive: 0.3, mix: 0.28, lowHz: 165, highHz: 1850, warmth: 0.6),
            room: ReverbSettings(enabled: true, preDelayMs: 24, decaySeconds: 0.46, highDecayRatio: 0.63, size: 0.25, diffusion: 0.8,
                                 lowCutHz: 300, highCutHz: 8000, width: 0.8, levelDb: -17, duckingDb: 0),
            reverb: ReverbSettings(enabled: true, preDelayMs: 61, decaySeconds: 1.78, highDecayRatio: 0.52, size: 0.65,
                                   diffusion: 0.8, lowCutHz: 300, highCutHz: 6500, width: 1.0, levelDb: -13, duckingDb: 4),
            delay: DelaySettings(enabled: true, leftMs: 217, rightMs: 326, feedback: 0.22, lowCutHz: 450, highCutHz: 4500,
                                 levelDb: -19, duckingDb: 7),
            volumeDb: -3.0, pan: 0)
        let backing = BackingSettings(volumeDb: -1.0, duckingEnabled: true, duckLowMidDb: 1.25, duckPresenceDb: 1.95,
                                      duckBroadbandDb: 0, highShelfDb: -0.6)
        let pitch = PitchCorrectionSettings(enabled: true, centerAmount: 0.55, driftAmount: 0.14, vibratoAmount: 1.0,
                                            transitionMs: 60, preserveAttackMs: 60, style: .natural, hardRetuneMs: 15,
                                            breathReductionDb: 8)
        return Preset(id: "pop-smooth", name: "流行柔润",
                      summary: "和温润贴耳一样温柔清楚，轻声更饱满；唱字时混响让开，句尾带着混响和回声自然散开。适合流行情歌。",
                      isBuiltIn: true, pitch: pitch,
                      mix: MixSettings(vocal: vocal, backing: backing, master: master()))
    }

    // MARK: 3. 清透抒情

    static var clearBallad: Preset {
        let vocal = VocalChainSettings(
            highPassEnabled: true, highPassHz: 90,
            noiseGate: noiseGate(),
            leveler: LevelerSettings(enabled: true, thresholdDb: -25, maxBoostDb: 1.5, gateDb: -50),
            compressor: baseCompressor(),
            deEsser: baseDeEsser,
            harshness: HarshnessSettings(enabled: true, lowHz: 1800, highHz: 4500, thresholdDb: -27.5, maxReductionDb: 2.0),
            eq: eq("clear-ballad",
                   low: (165, -4.5, 0.8), body: (260, 0.0, 1.0), box: (600, -1.0, 1.4),
                   presence: (1850, 8.0, 0.55), sibilance: (9000, 8.0, 0.8), air: (6000, 12.0, 0.707)),
            saturation: SaturationSettings(enabled: false, drive: 0.15, mix: 0.15, lowHz: 200, highHz: 2500, warmth: 0.5),
            room: ReverbSettings(enabled: true, preDelayMs: 18, decaySeconds: 0.5, highDecayRatio: 0.6, size: 0.25, diffusion: 0.8,
                                 lowCutHz: 300, highCutHz: 8000, width: 0.8, levelDb: -23.5, duckingDb: 0),
            reverb: ReverbSettings(enabled: true, preDelayMs: 50, decaySeconds: 2.2, highDecayRatio: 0.6, size: 0.75,
                                   diffusion: 0.82, lowCutHz: 300, highCutHz: 7000, width: 1.0, levelDb: -15.5, duckingDb: 3),
            delay: DelaySettings(enabled: true, leftMs: 320, rightMs: 480, feedback: 0.2, lowCutHz: 500, highCutHz: 4500,
                                 levelDb: -24.5, duckingDb: 8),
            volumeDb: -2.5, pan: 0)
        let backing = BackingSettings(volumeDb: -1.0, duckingEnabled: true, duckLowMidDb: 1.0, duckPresenceDb: 2.0,
                                      duckBroadbandDb: 0, highShelfDb: -0.8)
        let pitch = PitchCorrectionSettings(enabled: true, centerAmount: 0.65, driftAmount: 0.2, vibratoAmount: 1.0,
                                            transitionMs: 55, preserveAttackMs: 50, style: .natural, hardRetuneMs: 15,
                                            breathReductionDb: 4.5)
        return Preset(id: "clear-ballad", name: "清透抒情",
                      summary: "比温润贴耳更亮、更通透，高处多一点空气感；混响长一些，音准修得稍多。适合安静、长音多的慢歌。",
                      isBuiltIn: true, pitch: pitch,
                      mix: MixSettings(vocal: vocal, backing: backing, master: master()))
    }

    // MARK: 4. 贴耳清晰

    static var closeClear: Preset {
        let vocal = VocalChainSettings(
            highPassEnabled: true, highPassHz: 95,
            noiseGate: noiseGate(ratio: 3.5, rangeDb: 22),
            leveler: LevelerSettings(enabled: true, thresholdDb: -25, maxBoostDb: 1.5, gateDb: -50),
            compressor: baseCompressor(ratio: 2.0, attackMs: 8, releaseMs: 120, makeupDb: 4.5),
            deEsser: baseDeEsser,
            harshness: HarshnessSettings(enabled: true, lowHz: 2500, highHz: 4500, thresholdDb: -26.5, maxReductionDb: 1.2),
            eq: eq("close-clear",
                   low: (170, -5.0, 0.8), body: (300, -0.3, 1.0), box: (650, 0.0, 1.4),
                   presence: (2000, 9.5, 0.6), sibilance: (9000, 7.0, 0.8), air: (6000, 10.0, 0.707)),
            saturation: SaturationSettings(enabled: false, drive: 0.15, mix: 0.15, lowHz: 200, highHz: 2500, warmth: 0.5),
            room: ReverbSettings(enabled: true, preDelayMs: 15, decaySeconds: 0.4, highDecayRatio: 0.6, size: 0.2, diffusion: 0.8,
                                 lowCutHz: 300, highCutHz: 8000, width: 0.7, levelDb: -27, duckingDb: 0),
            reverb: ReverbSettings(enabled: true, preDelayMs: 45, decaySeconds: 0.9, highDecayRatio: 0.55, size: 0.4,
                                   diffusion: 0.8, lowCutHz: 350, highCutHz: 6000, width: 0.85, levelDb: -27, duckingDb: 3),
            delay: DelaySettings(enabled: false),
            volumeDb: -1.6, pan: 0)
        let backing = BackingSettings(volumeDb: -1.0, duckingEnabled: true, duckLowMidDb: 1.25, duckPresenceDb: 2.0,
                                      duckBroadbandDb: 0, highShelfDb: -0.6)
        let pitch = PitchCorrectionSettings(enabled: true, centerAmount: 0.55, driftAmount: 0.14, vibratoAmount: 1.0,
                                            transitionMs: 60, preserveAttackMs: 60, style: .natural, hardRetuneMs: 15,
                                            breathReductionDb: 4.5)
        return Preset(id: "close-clear", name: "贴耳清晰",
                      summary: "干、近，咬字最清楚，几乎听不出混响，人声比伴奏更靠前，像贴着麦克风唱。适合字多、节奏快的歌。",
                      isBuiltIn: true, pitch: pitch,
                      mix: MixSettings(vocal: vocal, backing: backing, master: master()))
    }

    // MARK: 5. 细腻颗粒

    static var fineGrain: Preset {
        let vocal = VocalChainSettings(
            highPassEnabled: true, highPassHz: 88,
            noiseGate: noiseGate(),
            leveler: LevelerSettings(enabled: true, thresholdDb: -25, maxBoostDb: 1.5, gateDb: -50),
            compressor: baseCompressor(),
            deEsser: baseDeEsser,
            harshness: HarshnessSettings(enabled: true, lowHz: 1800, highHz: 4200, thresholdDb: -27.5, maxReductionDb: 1.5),
            eq: eq("fine-grain",
                   low: (160, -3.5, 0.8), body: (280, 0.5, 1.0), box: (700, 0.5, 1.2),
                   presence: (1900, 7.6, 0.6), sibilance: (9000, 5.0, 0.8), air: (6000, 8.5, 0.707)),
            saturation: SaturationSettings(enabled: true, drive: 0.45, mix: 0.35, lowHz: 150, highHz: 3500, warmth: 0.35),
            room: ReverbSettings.defaultRoom,
            reverb: ReverbSettings(enabled: true, preDelayMs: 60, decaySeconds: 1.2, highDecayRatio: 0.5, size: 0.5,
                                   diffusion: 0.8, lowCutHz: 350, highCutHz: 5500, width: 0.9, levelDb: -16.2, duckingDb: 3),
            delay: DelaySettings(enabled: false),
            volumeDb: -2.3, pan: 0)
        let backing = BackingSettings(volumeDb: -1.0, duckingEnabled: true, duckLowMidDb: 1.25, duckPresenceDb: 1.95,
                                      duckBroadbandDb: 0, highShelfDb: -0.6)
        let pitch = PitchCorrectionSettings(enabled: true, centerAmount: 0.55, driftAmount: 0.14, vibratoAmount: 1.0,
                                            transitionMs: 60, preserveAttackMs: 60, style: .natural, hardRetuneMs: 15,
                                            breathReductionDb: 4.5)
        return Preset(id: "fine-grain", name: "细腻颗粒",
                      summary: "中低频更厚、带一点沙沙的颗粒感，高处比温润贴耳柔一些，听起来暖、有点复古。适合民谣和老歌。",
                      isBuiltIn: true, pitch: pitch,
                      mix: MixSettings(vocal: vocal, backing: backing, master: master()))
    }

    // MARK: 6. 原声自然

    static var natural: Preset {
        let vocal = VocalChainSettings(
            highPassEnabled: true, highPassHz: 80,
            noiseGate: NoiseGateSettings(enabled: false),
            leveler: LevelerSettings(enabled: false),
            compressor: CompressorSettings(enabled: true, thresholdDb: -18, ratio: 1.5, attackMs: 15, releaseMs: 150, kneeDb: 8, makeupDb: 0.5),
            deEsser: DeEsserSettings(enabled: false, frequency: 5500, thresholdDb: -26, maxReductionDb: 3),
            harshness: HarshnessSettings(enabled: false),
            eq: eq("natural",
                   low: (120, 0, 0.707), body: (250, 0, 0.9), box: (500, 0, 1.2),
                   presence: (2800, 0, 1.0), sibilance: (5500, 0, 1.4), air: (10000, 0, 0.707)),
            saturation: SaturationSettings(enabled: false),
            room: ReverbSettings.defaultRoom,
            reverb: ReverbSettings(enabled: false, preDelayMs: 40, decaySeconds: 1.2, highDecayRatio: 0.55, size: 0.5,
                                   diffusion: 0.8, lowCutHz: 300, highCutHz: 6500, width: 0.9, levelDb: -18, duckingDb: 0),
            delay: DelaySettings(enabled: false),
            volumeDb: 4.0, pan: 0)
        let backing = BackingSettings(volumeDb: 0, duckingEnabled: false, duckLowMidDb: 0, duckPresenceDb: 0,
                                      duckBroadbandDb: 0, highShelfDb: 0)
        let pitch = PitchCorrectionSettings(enabled: true, centerAmount: 0.3, driftAmount: 0, vibratoAmount: 1.0,
                                            transitionMs: 80, preserveAttackMs: 80, style: .natural, hardRetuneMs: 15,
                                            breathReductionDb: 0)
        return Preset(id: "natural", name: "原声自然",
                      summary: "几乎不加工：只切掉低频杂音、轻轻压一下、稍微扶正音准，保留录音本来的音色（手机录音会偏暗）。用来和其他效果对比。",
                      isBuiltIn: true, pitch: pitch,
                      mix: MixSettings(vocal: vocal, backing: backing, master: master()))
    }

    // MARK: 7. KTV 大混响

    static var ktvHall: Preset {
        let vocal = VocalChainSettings(
            highPassEnabled: true, highPassHz: 95,
            noiseGate: noiseGate(rangeDb: 18),
            leveler: LevelerSettings(enabled: true, thresholdDb: -25, maxBoostDb: 2.0, gateDb: -50),
            compressor: baseCompressor(ratio: 2.0, attackMs: 8, releaseMs: 120, makeupDb: 4.5),
            deEsser: baseDeEsser,
            harshness: HarshnessSettings(enabled: true, lowHz: 2000, highHz: 4500, thresholdDb: -27.5, maxReductionDb: 2.0),
            eq: eq("ktv-hall",
                   low: (165, -4.0, 0.8), body: (260, 0.3, 1.0), box: (650, -1.0, 1.4),
                   presence: (1800, 8.0, 0.55), sibilance: (9000, 7.0, 0.8), air: (6000, 10.0, 0.707)),
            saturation: SaturationSettings(enabled: false),
            room: ReverbSettings(enabled: true, preDelayMs: 20, decaySeconds: 0.6, highDecayRatio: 0.6, size: 0.35, diffusion: 0.8,
                                 lowCutHz: 300, highCutHz: 8000, width: 0.9, levelDb: -19, duckingDb: 0),
            reverb: ReverbSettings(enabled: true, preDelayMs: 35, decaySeconds: 2.8, highDecayRatio: 0.6, size: 0.9,
                                   diffusion: 0.85, lowCutHz: 250, highCutHz: 7500, width: 1.0, levelDb: -9, duckingDb: 2),
            delay: DelaySettings(enabled: true, leftMs: 280, rightMs: 420, feedback: 0.3, lowCutHz: 400, highCutHz: 5000,
                                 levelDb: -15, duckingDb: 4),
            volumeDb: -1.8, pan: 0)
        let backing = BackingSettings(volumeDb: -1.0, duckingEnabled: true, duckLowMidDb: 1.5, duckPresenceDb: 2.0,
                                      duckBroadbandDb: 0, highShelfDb: 0)
        let pitch = PitchCorrectionSettings(enabled: true, centerAmount: 0.8, driftAmount: 0.3, vibratoAmount: 1.0,
                                            transitionMs: 50, preserveAttackMs: 40, style: .natural, hardRetuneMs: 15,
                                            breathReductionDb: 4.5)
        return Preset(id: "ktv-hall", name: "KTV 大混响",
                      summary: "像在 KTV 包厢里唱：混响和回声很明显，声音被“包住”，人声更靠前，音准也修得更多。适合热闹、想要气氛的歌。",
                      isBuiltIn: true, pitch: pitch,
                      mix: MixSettings(vocal: vocal, backing: backing, master: master()))
    }

    // MARK: 8. 电音效果

    static var hardTune: Preset {
        let vocal = VocalChainSettings(
            highPassEnabled: true, highPassHz: 100,
            noiseGate: noiseGate(ratio: 4, rangeDb: 24),
            leveler: LevelerSettings(enabled: true, thresholdDb: -25, maxBoostDb: 2.0, gateDb: -50),
            compressor: baseCompressor(ratio: 3.0, attackMs: 5, releaseMs: 100, makeupDb: 5.0),
            deEsser: baseDeEsser,
            harshness: HarshnessSettings(enabled: true, lowHz: 2000, highHz: 4500, thresholdDb: -27.5, maxReductionDb: 2.0),
            eq: eq("hard-tune",
                   low: (170, -4.5, 0.8), body: (260, 0.0, 1.0), box: (600, -1.5, 1.4),
                   presence: (1900, 8.6, 0.55), sibilance: (9000, 7.5, 0.8), air: (6000, 10.0, 0.707)),
            saturation: SaturationSettings(enabled: true, drive: 0.35, mix: 0.3, lowHz: 200, highHz: 4000, warmth: 0.3),
            room: ReverbSettings.defaultRoom,
            reverb: ReverbSettings(enabled: true, preDelayMs: 40, decaySeconds: 1.6, highDecayRatio: 0.6, size: 0.6,
                                   diffusion: 0.8, lowCutHz: 300, highCutHz: 7000, width: 1.0, levelDb: -11.5, duckingDb: 4),
            delay: DelaySettings(enabled: true, leftMs: 250, rightMs: 375, feedback: 0.25, lowCutHz: 500, highCutHz: 5000,
                                 levelDb: -13.5, duckingDb: 8),
            volumeDb: -2.0, pan: 0)
        let backing = BackingSettings(volumeDb: -1.0, duckingEnabled: true, duckLowMidDb: 1.5, duckPresenceDb: 2.0,
                                      duckBroadbandDb: 0, highShelfDb: 0)
        let pitch = PitchCorrectionSettings(enabled: true, centerAmount: 1.0, driftAmount: 1.0, vibratoAmount: 0,
                                            transitionMs: 20, preserveAttackMs: 0, style: .hard, hardRetuneMs: 10,
                                            breathReductionDb: 6)
        return Preset(id: "hard-tune", name: "电音效果",
                      summary: "音高直接贴在音阶上，转音会有明显的“电音”跳变，声音更亮更紧。适合做效果或电子流行，不适合抒情歌。",
                      isBuiltIn: true, pitch: pitch,
                      mix: MixSettings(vocal: vocal, backing: backing, master: master()))
    }

    static func master(target: Double = -12, ceiling: Double = -1.5) -> MasterSettings {
        MasterSettings(normalize: true, targetLUFS: target, ceilingDbTP: ceiling, limiterEnabled: true)
    }
}
