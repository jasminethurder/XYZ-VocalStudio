import Foundation

// 所有效果器参数。全部是纯数据（Codable / Equatable / Sendable），
// 由界面编辑、存进工程文件，再交给处理器（VocalChainProcessor / MixEngine）。
// 单位约定：频率 Hz，电平 dB（dBFS），时间 ms 或 s（字段名里写明），比例 0...1。

// MARK: - EQ

public enum EQBandKind: String, Codable, CaseIterable, Sendable {
    case lowCut      // 高通（切低频），q 为谐振 Q（0.707 = 巴特沃斯），slope 12/24 dB/oct
    case lowShelf    // 低架
    case peak        // 钟形
    case highShelf   // 高架
    case highCut     // 低通（切高频）

    public var displayName: String {
        switch self {
        case .lowCut: return "低切"
        case .lowShelf: return "低架"
        case .peak: return "钟形"
        case .highShelf: return "高架"
        case .highCut: return "高切"
        }
    }
}

public struct EQBand: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var kind: EQBandKind
    public var enabled: Bool
    public var frequency: Double      // Hz，20...20000
    public var gainDb: Double         // -18...+18；高切/低切忽略
    public var q: Double              // 0.1...10；钟形为带宽 Q，架形为斜率 Q（0.707 为标准），切为谐振 Q
    public var slopeDbPerOct: Int     // 只对 lowCut/highCut 有意义：12 或 24
    public var label: String          // 界面上显示的中文用途，例如“厚度”“清晰”“空气感”

    public init(id: UUID = UUID(), kind: EQBandKind, enabled: Bool = true, frequency: Double,
                gainDb: Double = 0, q: Double = 0.707, slopeDbPerOct: Int = 12, label: String = "") {
        self.id = id
        self.kind = kind
        self.enabled = enabled
        self.frequency = frequency
        self.gainDb = gainDb
        self.q = q
        self.slopeDbPerOct = slopeDbPerOct
        self.label = label
    }
}

public struct EQSettings: Codable, Equatable, Sendable {
    /// 处理器最多支持的频段数（预分配，实时线程不分配内存）
    public static let maxBands = 8
    public var enabled: Bool
    public var bands: [EQBand]

    public init(enabled: Bool = true, bands: [EQBand] = EQSettings.defaultBands) {
        self.enabled = enabled
        self.bands = bands
    }

    /// 默认 6 段：每段都有中文用途名，方便非专业用户理解
    public static var defaultBands: [EQBand] {
        [
            EQBand(kind: .lowShelf, frequency: 120, gainDb: 0, q: 0.707, label: "低频"),
            EQBand(kind: .peak, frequency: 250, gainDb: 0, q: 0.9, label: "厚度"),
            EQBand(kind: .peak, frequency: 500, gainDb: 0, q: 1.2, label: "闷/箱声"),
            EQBand(kind: .peak, frequency: 2800, gainDb: 0, q: 1.0, label: "清晰/刺耳"),
            EQBand(kind: .peak, frequency: 5500, gainDb: 0, q: 1.4, label: "齿音区"),
            EQBand(kind: .highShelf, frequency: 10000, gainDb: 0, q: 0.707, label: "空气感"),
        ]
    }
}

// MARK: - 动态

/// 底噪压低（温和的向下扩展器）：人声停顿处的分离残留、底噪、口水声低于 thresholdDb 时，按 1:ratio 往下压，最多压 rangeDb。
/// 检测电平取低切之后的信号（快起、慢放并带保持时间），不能切掉轻声的字头字尾和换气的自然收尾。
/// 位置：低切之后、轻声提升之前（见 VocalChainSettings 的处理顺序）。
/// 实现（NoiseGate，Dynamics.swift）：5 ms RMS 逐样本检测；打开后要低于阈值 3 dB 才开始压（回差，阈值附近不抖动）；
/// 衰减量按 attackMs / releaseMs 一阶平滑，与块大小无关。enabled = false 时平滑回到 0 dB 后完全不碰信号。
/// 内置预设的取值见 BuiltInPresets.noiseGate（阈值 −50、比例 3、最多 20 dB、保持 80 ms、释放 150 ms）。
public struct NoiseGateSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var thresholdDb: Double    // -75...-30：低于这个电平开始往下压
    public var ratio: Double          // 1...4：向下扩展比例（2 = 低于阈值 1 dB 就再压 1 dB）
    public var rangeDb: Double        // 0...24：最多压低多少
    public var attackMs: Double       // 0.5...20：重新唱起来时打开的速度
    public var holdMs: Double         // 0...300：电平掉下去后先保持多久再开始压
    public var releaseMs: Double      // 20...1000：压下去的速度

    public init(enabled: Bool = false, thresholdDb: Double = -50, ratio: Double = 2, rangeDb: Double = 10,
                attackMs: Double = 2, holdMs: Double = 80, releaseMs: Double = 200) {
        self.enabled = enabled
        self.thresholdDb = thresholdDb
        self.ratio = ratio
        self.rangeDb = rangeDb
        self.attackMs = attackMs
        self.holdMs = holdMs
        self.releaseMs = releaseMs
    }
}

/// 轻声提升（慢速向上压缩）：唱得轻的地方自动抬一点，响的地方不动。低于 gateDb 的底噪/静音不抬。
public struct LevelerSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var thresholdDb: Double    // 低于这个电平的歌声开始被抬升（-40...-10）
    public var maxBoostDb: Double     // 最多抬升（0...8）
    public var gateDb: Double         // 低于这个电平视为静音，不抬升（-70...-35）

    public init(enabled: Bool = false, thresholdDb: Double = -26, maxBoostDb: Double = 2, gateDb: Double = -50) {
        self.enabled = enabled
        self.thresholdDb = thresholdDb
        self.maxBoostDb = maxBoostDb
        self.gateDb = gateDb
    }
}

/// 压缩器（前馈、软拐点）
public struct CompressorSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var thresholdDb: Double    // -50...0
    public var ratio: Double          // 1...20
    public var attackMs: Double       // 0.1...100
    public var releaseMs: Double      // 10...1000
    public var kneeDb: Double         // 0...18
    public var makeupDb: Double       // 0...24

    public init(enabled: Bool = true, thresholdDb: Double = -20, ratio: Double = 2.5, attackMs: Double = 8,
                releaseMs: Double = 120, kneeDb: Double = 6, makeupDb: Double = 0) {
        self.enabled = enabled
        self.thresholdDb = thresholdDb
        self.ratio = ratio
        self.attackMs = attackMs
        self.releaseMs = releaseMs
        self.kneeDb = kneeDb
        self.makeupDb = makeupDb
    }
}

/// 齿音控制：检测 frequency 以上的能量，超过阈值时只压这段高频（“丝、是、轻”的尖响）
public struct DeEsserSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var frequency: Double       // 分界频率 3000...10000
    public var thresholdDb: Double     // 检测阈值 -50...0（高频段电平）
    public var maxReductionDb: Double  // 最多衰减 0...12

    public init(enabled: Bool = true, frequency: Double = 5500, thresholdDb: Double = -28, maxReductionDb: Double = 6) {
        self.enabled = enabled
        self.frequency = frequency
        self.thresholdDb = thresholdDb
        self.maxReductionDb = maxReductionDb
    }
}

/// 刺耳控制（动态 EQ）：lowHz...highHz 这段突出时才压下去，平时不动
public struct HarshnessSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var lowHz: Double
    public var highHz: Double
    public var thresholdDb: Double     // 该频段电平阈值 -50...0
    public var maxReductionDb: Double  // 0...8

    public init(enabled: Bool = false, lowHz: Double = 2000, highHz: Double = 4500, thresholdDb: Double = -26, maxReductionDb: Double = 2.5) {
        self.enabled = enabled
        self.lowHz = lowHz
        self.highHz = highHz
        self.thresholdDb = thresholdDb
        self.maxReductionDb = maxReductionDb
    }
}

/// 颗粒感 / 温暖：对 lowHz...highHz 这段做过采样的柔和饱和，再按 mix 并行混回
public struct SaturationSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var drive: Double           // 0...1（推动量）
    public var mix: Double             // 0...1（并行混合量）
    public var lowHz: Double
    public var highHz: Double
    public var warmth: Double          // 0...1：0 = 对称（奇次谐波，偏颗粒），1 = 非对称（偶次谐波，偏温暖）

    public init(enabled: Bool = false, drive: Double = 0.3, mix: Double = 0.3, lowHz: Double = 150, highHz: Double = 2500, warmth: Double = 0.5) {
        self.enabled = enabled
        self.drive = drive
        self.mix = mix
        self.lowHz = lowHz
        self.highHz = highHz
        self.warmth = warmth
    }
}

// MARK: - 空间

/// 混响（FDN 算法混响，输出 100% 湿声，levelDb 是相对干声的发送电平）
public struct ReverbSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var preDelayMs: Double      // 0...200
    public var decaySeconds: Double    // 0.1...8（低中频 RT60）
    public var highDecayRatio: Double  // 0.1...1：高频衰减时间 = decaySeconds × 该值（越小越暗、越柔）
    public var size: Double            // 0...1：房间大小（延迟线长度）
    public var diffusion: Double       // 0...1：扩散度
    public var lowCutHz: Double        // 混响输入低切 20...1000
    public var highCutHz: Double       // 混响输入高切 1000...20000
    public var width: Double           // 0...1：立体声宽度
    public var levelDb: Double         // -60...0：湿声电平（相对干声）
    public var duckingDb: Double       // 0...12：唱字时混响让开多少 dB，停顿时回升

    public init(enabled: Bool = true, preDelayMs: Double = 40, decaySeconds: Double = 1.4, highDecayRatio: Double = 0.55,
                size: Double = 0.6, diffusion: Double = 0.75, lowCutHz: Double = 250, highCutHz: Double = 7000,
                width: Double = 1.0, levelDb: Double = -20, duckingDb: Double = 0) {
        self.enabled = enabled
        self.preDelayMs = preDelayMs
        self.decaySeconds = decaySeconds
        self.highDecayRatio = highDecayRatio
        self.size = size
        self.diffusion = diffusion
        self.lowCutHz = lowCutHz
        self.highCutHz = highCutHz
        self.width = width
        self.levelDb = levelDb
        self.duckingDb = duckingDb
    }

    /// 近场房间：很短、很轻，让声音“贴耳但不干”
    public static var defaultRoom: ReverbSettings {
        ReverbSettings(enabled: false, preDelayMs: 20, decaySeconds: 0.45, highDecayRatio: 0.6, size: 0.25, diffusion: 0.8,
                       lowCutHz: 300, highCutHz: 8000, width: 0.8, levelDb: -26, duckingDb: 0)
    }
}

/// 立体声延迟（左右独立时间，反馈回路带高低切）
public struct DelaySettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var leftMs: Double          // 1...2000
    public var rightMs: Double         // 1...2000
    public var feedback: Double        // 0...0.85
    public var lowCutHz: Double
    public var highCutHz: Double
    public var levelDb: Double         // -60...0
    public var duckingDb: Double       // 0...18：唱字时让开多少

    public init(enabled: Bool = false, leftMs: Double = 220, rightMs: Double = 330, feedback: Double = 0.25,
                lowCutHz: Double = 400, highCutHz: Double = 5000, levelDb: Double = -24, duckingDb: Double = 6) {
        self.enabled = enabled
        self.leftMs = leftMs
        self.rightMs = rightMs
        self.feedback = feedback
        self.lowCutHz = lowCutHz
        self.highCutHz = highCutHz
        self.levelDb = levelDb
        self.duckingDb = duckingDb
    }
}

// MARK: - 通道 / 混音 / 母带

/// 人声通道。处理顺序（VocalChainProcessor 必须按此实现）：
/// inputTrim → 低切(highPass) → 底噪压低(noiseGate) → 轻声提升 → 压缩 → 齿音 → 刺耳 → EQ → 颗粒 → 音量/声像 → 干声
/// 干声（EQ/颗粒之后、音量之前的单声道信号）同时送入 近场房间(room)、主混响(reverb)、延迟(delay)，湿声都乘以 volume。
public struct VocalChainSettings: Codable, Equatable, Sendable {
    public var inputTrimDb: Double     // 导入时自动设定，让歌唱段的平均电平约为 -20 dBFS；预设不覆盖
    public var highPassEnabled: Bool
    public var highPassHz: Double      // 20...300（24 dB/oct）
    public var noiseGate: NoiseGateSettings
    public var leveler: LevelerSettings
    public var compressor: CompressorSettings
    public var deEsser: DeEsserSettings
    public var harshness: HarshnessSettings
    public var eq: EQSettings
    public var saturation: SaturationSettings
    public var room: ReverbSettings
    public var reverb: ReverbSettings
    public var delay: DelaySettings
    public var volumeDb: Double        // 人声推子 -60...+12
    public var pan: Double             // -1（左）...+1（右）

    public init(inputTrimDb: Double = 0, highPassEnabled: Bool = true, highPassHz: Double = 80,
                noiseGate: NoiseGateSettings = .init(),
                leveler: LevelerSettings = .init(), compressor: CompressorSettings = .init(),
                deEsser: DeEsserSettings = .init(), harshness: HarshnessSettings = .init(),
                eq: EQSettings = .init(), saturation: SaturationSettings = .init(),
                room: ReverbSettings = .defaultRoom, reverb: ReverbSettings = .init(), delay: DelaySettings = .init(),
                volumeDb: Double = 0, pan: Double = 0) {
        self.inputTrimDb = inputTrimDb
        self.highPassEnabled = highPassEnabled
        self.highPassHz = highPassHz
        self.noiseGate = noiseGate
        self.leveler = leveler
        self.compressor = compressor
        self.deEsser = deEsser
        self.harshness = harshness
        self.eq = eq
        self.saturation = saturation
        self.room = room
        self.reverb = reverb
        self.delay = delay
        self.volumeDb = volumeDb
        self.pan = pan
    }

    private enum CodingKeys: String, CodingKey {
        case inputTrimDb, highPassEnabled, highPassHz, noiseGate, leveler, compressor, deEsser, harshness, eq, saturation, room, reverb, delay, volumeDb, pan
    }

    /// 旧工程和旧的“我的预设”里没有 noiseGate：按关闭处理，其余字段照常读取
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        inputTrimDb = try c.decode(Double.self, forKey: .inputTrimDb)
        highPassEnabled = try c.decode(Bool.self, forKey: .highPassEnabled)
        highPassHz = try c.decode(Double.self, forKey: .highPassHz)
        noiseGate = try c.decodeIfPresent(NoiseGateSettings.self, forKey: .noiseGate) ?? NoiseGateSettings()
        leveler = try c.decode(LevelerSettings.self, forKey: .leveler)
        compressor = try c.decode(CompressorSettings.self, forKey: .compressor)
        deEsser = try c.decode(DeEsserSettings.self, forKey: .deEsser)
        harshness = try c.decode(HarshnessSettings.self, forKey: .harshness)
        eq = try c.decode(EQSettings.self, forKey: .eq)
        saturation = try c.decode(SaturationSettings.self, forKey: .saturation)
        room = try c.decode(ReverbSettings.self, forKey: .room)
        reverb = try c.decode(ReverbSettings.self, forKey: .reverb)
        delay = try c.decode(DelaySettings.self, forKey: .delay)
        volumeDb = try c.decode(Double.self, forKey: .volumeDb)
        pan = try c.decode(Double.self, forKey: .pan)
    }
}

/// 伴奏通道：音量 + 随人声演唱自动“让位”（只作用在伴奏的中间声道 Mid，侧声道不动）
public struct BackingSettings: Codable, Equatable, Sendable {
    public var inputTrimDb: Double      // 导入时自动设定（和人声用同一个值，保持原录音的人声/伴奏比例）；预设不覆盖
    public var volumeDb: Double         // 伴奏推子 -60...+12
    public var duckingEnabled: Bool
    public var duckLowMidDb: Double     // 唱字时 155–460 Hz 最多让出多少 dB（0...6）
    public var duckPresenceDb: Double   // 唱字时 1.05–4.45 kHz 最多让出多少 dB（0...6）
    public var duckBroadbandDb: Double  // 唱字时整体最多让出多少 dB（0...6）
    public var highShelfDb: Double      // 伴奏 6.2 kHz 高架（-6...+6），让高频给人声的空气感

    public init(inputTrimDb: Double = 0, volumeDb: Double = 0, duckingEnabled: Bool = true, duckLowMidDb: Double = 1.0,
                duckPresenceDb: Double = 1.5, duckBroadbandDb: Double = 0, highShelfDb: Double = 0) {
        self.inputTrimDb = inputTrimDb
        self.volumeDb = volumeDb
        self.duckingEnabled = duckingEnabled
        self.duckLowMidDb = duckLowMidDb
        self.duckPresenceDb = duckPresenceDb
        self.duckBroadbandDb = duckBroadbandDb
        self.highShelfDb = highShelfDb
    }
}

/// 母带：响度标准化 + 真峰值限幅
public struct MasterSettings: Codable, Equatable, Sendable {
    public var normalize: Bool          // 导出/试听时自动把综合响度调到 targetLUFS
    public var targetLUFS: Double       // -23...-8
    public var ceilingDbTP: Double      // 真峰值上限 -3...-0.1
    public var limiterEnabled: Bool

    public init(normalize: Bool = true, targetLUFS: Double = -14, ceilingDbTP: Double = -1.0, limiterEnabled: Bool = true) {
        self.normalize = normalize
        self.targetLUFS = targetLUFS
        self.ceilingDbTP = ceilingDbTP
        self.limiterEnabled = limiterEnabled
    }
}

public struct MixSettings: Codable, Equatable, Sendable {
    public var vocal: VocalChainSettings
    public var backing: BackingSettings
    public var master: MasterSettings

    public init(vocal: VocalChainSettings = .init(), backing: BackingSettings = .init(), master: MasterSettings = .init()) {
        self.vocal = vocal
        self.backing = backing
        self.master = master
    }
}

/// 实时表头（音频线程写，界面线程读；偶尔读到半新半旧的值无所谓）
public struct MixMeters: Sendable, Equatable {
    public var vocalPeakDb: Float = -120
    public var backingPeakDb: Float = -120
    public var outputPeakLDb: Float = -120
    public var outputPeakRDb: Float = -120
    public var noiseGateGRDb: Float = 0       // 正数：底噪压低的衰减量
    public var levelerBoostDb: Float = 0      // 正数：抬升量
    public var compressorGRDb: Float = 0      // 正数：衰减量
    public var deEsserGRDb: Float = 0
    public var harshnessGRDb: Float = 0
    public var limiterGRDb: Float = 0
    public var vocalActivity: Float = 0       // 0...1 人声是否在唱
    public var momentaryLUFS: Float = -120
    public var shortTermLUFS: Float = -120

    public init() {}
}

// MARK: - 小工具

@inline(__always) public func dbToGain(_ db: Double) -> Double { pow(10.0, db / 20.0) }
@inline(__always) public func gainToDb(_ gain: Double) -> Double { 20.0 * log10(max(gain, 1e-12)) }
@inline(__always) public func dbToGainF(_ db: Float) -> Float { powf(10.0, db / 20.0) }
@inline(__always) public func gainToDbF(_ gain: Float) -> Float { 20.0 * log10f(max(gain, 1e-12)) }
