import Foundation

// 音高分析与修音的数据类型（纯数据）。

/// 帧约定：第 i 帧的分析窗中心在样本 i·hopSize 处（第 0 帧中心在样本 0，信号两端按零补齐）。
public struct PitchTrack: Codable, Equatable, Sendable {
    public var sampleRate: Double
    public var hopSize: Int
    public var frequencies: [Float]   // Hz；0 表示无声/清音
    public var confidence: [Float]    // 0...1 有声置信度
    public var rmsDb: [Float]         // 每帧电平（dBFS，-120 为静音）

    public init(sampleRate: Double, hopSize: Int, frequencies: [Float], confidence: [Float], rmsDb: [Float]) {
        self.sampleRate = sampleRate
        self.hopSize = hopSize
        self.frequencies = frequencies
        self.confidence = confidence
        self.rmsDb = rmsDb
    }

    public var frameCount: Int { frequencies.count }
    public var frameDuration: Double { Double(hopSize) / sampleRate }
    public func time(ofFrame i: Int) -> Double { Double(i) * Double(hopSize) / sampleRate }
    public func frame(atTime t: Double) -> Int { clampedFrame(t * sampleRate / Double(hopSize)) }
    public func frame(atSample s: Int) -> Int { clampedFrame(Double(s) / Double(hopSize)) }

    /// 浮点帧号 → [0, frameCount − 1] 内的整数帧号。NaN（例如 hopSize = 0、时间是 NaN）按第 0 帧，
    /// 无穷大和特别大的数先夹到范围内再取整（直接 Int(NaN/∞) 会让程序崩溃）。空轨迹返回 0。
    func clampedFrame(_ x: Double) -> Int {
        guard frameCount > 0, !x.isNaN else { return 0 }
        let r = min(max(x.rounded(), 0), Double(frameCount - 1))
        return Int(r)
    }
    public func isVoiced(_ i: Int) -> Bool { i >= 0 && i < frameCount && frequencies[i] > 0 }
    /// 该帧的 MIDI 音高（浮点，含音分）；无声返回 nil
    public func midi(atFrame i: Int, referenceA4: Double = 440) -> Double? {
        guard isVoiced(i) else { return nil }
        return PitchMath.hzToMidi(Double(frequencies[i]), a4: referenceA4)
    }
}

public enum PitchMath {
    public static func hzToMidi(_ hz: Double, a4: Double = 440) -> Double { 69 + 12 * log2(hz / a4) }
    public static func midiToHz(_ midi: Double, a4: Double = 440) -> Double { a4 * pow(2, (midi - 69) / 12) }
    /// 音名，带八度，例如 “A♭4”。用降号表示黑键（流行歌常用）
    public static func noteName(_ midi: Int) -> String {
        let names = ["C", "D♭", "D", "E♭", "E", "F", "G♭", "G", "A♭", "A", "B♭", "B"]
        let pc = ((midi % 12) + 12) % 12
        let octave = Int(floor(Double(midi) / 12.0)) - 1
        return "\(names[pc])\(octave)"
    }
    public static func pitchClassName(_ pc: Int) -> String {
        ["C", "D♭", "D", "E♭", "E", "F", "G♭", "G", "A♭", "A", "B♭", "B"][((pc % 12) + 12) % 12]
    }
}

/// 一个音符（一段稳定的音高）
public struct Note: Codable, Equatable, Sendable, Identifiable {
    public var id: Int              // 在一次分析结果里唯一且稳定（按时间顺序从 0 编号）
    public var startFrame: Int      // 含
    public var endFrame: Int        // 不含
    public var detectedMidi: Double // 代表音高（稳定部分的中位数，浮点 MIDI）

    public init(id: Int, startFrame: Int, endFrame: Int, detectedMidi: Double) {
        self.id = id
        self.startFrame = startFrame
        self.endFrame = endFrame
        self.detectedMidi = detectedMidi
    }

    /// 首尾颠倒（损坏的分析缓存）时返回空范围，而不是构造 a..<b（a > b 会让程序崩溃）
    public var frameRange: Range<Int> { startFrame..<max(startFrame, endFrame) }
}

public enum ScaleKind: String, Codable, CaseIterable, Sendable {
    case major, minor, chromatic
    public var displayName: String {
        switch self {
        case .major: return "大调"
        case .minor: return "小调"
        case .chromatic: return "半音阶（不限调）"
        }
    }
    public var intervals: [Int] {
        switch self {
        case .major: return [0, 2, 4, 5, 7, 9, 11]
        case .minor: return [0, 2, 3, 5, 7, 8, 10]
        case .chromatic: return Array(0..<12)
        }
    }
}

public struct MusicalKey: Codable, Equatable, Sendable, Hashable {
    public var tonic: Int          // 0 = C ... 11 = B
    public var scale: ScaleKind

    public init(tonic: Int, scale: ScaleKind) {
        self.tonic = ((tonic % 12) + 12) % 12
        self.scale = scale
    }

    public static let chromatic = MusicalKey(tonic: 0, scale: .chromatic)

    public var pitchClasses: [Int] { scale.intervals.map { (($0 + tonic) % 12 + 12) % 12 } }
    public func contains(pitchClass pc: Int) -> Bool { pitchClasses.contains(((pc % 12) + 12) % 12) }

    /// 离 midi 最近的调内音（整数 MIDI）。NaN 原样返回；±∞ 和离谱的大数先夹到 −1000...1000（Int(∞) 会崩溃）
    public func nearestScaleMidi(_ midi: Double) -> Double {
        guard !midi.isNaN else { return midi }
        let midi = min(max(midi, -1000), 1000)
        let base = Int(midi.rounded(.down))
        var best = Double(base)
        var bestDist = Double.infinity
        for cand in (base - 2)...(base + 3) where contains(pitchClass: cand) {
            let d = abs(Double(cand) - midi)
            if d < bestDist { bestDist = d; best = Double(cand) }
        }
        return best
    }

    public var displayName: String {
        scale == .chromatic ? "半音阶（不限调）" : "\(PitchMath.pitchClassName(tonic)) \(scale.displayName)"
    }
}

/// 用户对单个音符的手动修改（全部可选；nil 表示沿用全局设置）
public struct NoteEdit: Codable, Equatable, Sendable {
    public var targetMidi: Double?     // 手动指定的目标音高（浮点 MIDI，可含音分）；nil = 自动对到最近的调内音
    public var centerAmount: Double?   // 覆盖全局“音准居中”0...1
    public var driftAmount: Double?    // 覆盖全局“音高稳定”0...1
    public var bypass: Bool            // 这个音完全不修

    public init(targetMidi: Double? = nil, centerAmount: Double? = nil, driftAmount: Double? = nil, bypass: Bool = false) {
        self.targetMidi = targetMidi
        self.centerAmount = centerAmount
        self.driftAmount = driftAmount
        self.bypass = bypass
    }

    public var isEmpty: Bool { targetMidi == nil && centerAmount == nil && driftAmount == nil && !bypass }

    /// 夹到合法范围：目标音 0...127，居中/稳定 0...1；NaN/∞ 当作“没改”（nil）。
    /// 界面写入和读工程时用，保证存进工程的不会是 NaN（NaN 会让界面换算整数时崩溃）。
    public func sanitized() -> NoteEdit {
        func clampOrNil(_ v: Double?, _ lo: Double, _ hi: Double) -> Double? {
            guard let v, v.isFinite else { return nil }
            return min(max(v, lo), hi)
        }
        return NoteEdit(targetMidi: clampOrNil(targetMidi, 0, 127), centerAmount: clampOrNil(centerAmount, 0, 1),
                        driftAmount: clampOrNil(driftAmount, 0, 1), bypass: bypass)
    }
}

public enum TuneStyle: String, Codable, CaseIterable, Sendable {
    case natural   // 自然：Melodyne 式，只把音高中心往目标拉，保留滑音、颤音、起音
    case hard      // 电音：直接贴死到目标音（Auto-Tune 式效果），hardRetuneMs 控制贴合速度
    public var displayName: String { self == .natural ? "自然" : "电音" }
}

public struct PitchCorrectionSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var key: MusicalKey
    public var referenceA4: Double      // 430...450
    public var centerAmount: Double     // 0...1 音准居中：把每个音的平均音高往目标拉多少
    public var driftAmount: Double      // 0...1 音高稳定：拉平音内缓慢跑调（不影响颤音）
    public var vibratoAmount: Double    // 0...1.5 颤音保留：1 = 原样，<1 减弱，>1 加强
    public var transitionMs: Double     // 10...300 音与音之间修正量的过渡时间（越大越自然）
    public var preserveAttackMs: Double // 0...200 每个音开头这段不做“稳定”修正（保留起音、滑音）
    public var style: TuneStyle
    public var hardRetuneMs: Double     // 电音模式贴合时间 0...100
    public var breathReductionDb: Double // 0...18 换气声减弱

    public init(enabled: Bool = true, key: MusicalKey = .chromatic, referenceA4: Double = 440,
                centerAmount: Double = 0.5, driftAmount: Double = 0.15, vibratoAmount: Double = 1.0,
                transitionMs: Double = 60, preserveAttackMs: Double = 50, style: TuneStyle = .natural,
                hardRetuneMs: Double = 15, breathReductionDb: Double = 3) {
        self.enabled = enabled
        self.key = key
        self.referenceA4 = referenceA4
        self.centerAmount = centerAmount
        self.driftAmount = driftAmount
        self.vibratoAmount = vibratoAmount
        self.transitionMs = transitionMs
        self.preserveAttackMs = preserveAttackMs
        self.style = style
        self.hardRetuneMs = hardRetuneMs
        self.breathReductionDb = breathReductionDb
    }

    /// 每个数值夹到修音引擎能正常工作的范围，NaN/∞ 换成默认值；调性的主音规整到 0...11。
    /// 范围比界面滑杆宽（界面：A4 430–450、过渡 10–300 ms 等），正常值原样保留；
    /// 只是挡住越界/损坏的值（例如被别的程序改坏的工程文件），免得存进 NaN 或让界面换算时崩溃。
    public func sanitized() -> PitchCorrectionSettings {
        let d = PitchCorrectionSettings()
        func c(_ v: Double, _ lo: Double, _ hi: Double, _ def: Double) -> Double { v.isFinite ? min(max(v, lo), hi) : def }
        var s = self
        s.key = MusicalKey(tonic: key.tonic, scale: key.scale)
        s.referenceA4 = c(referenceA4, 400, 480, d.referenceA4)
        s.centerAmount = c(centerAmount, 0, 1, d.centerAmount)
        s.driftAmount = c(driftAmount, 0, 1, d.driftAmount)
        s.vibratoAmount = c(vibratoAmount, 0, 2, d.vibratoAmount)
        s.transitionMs = c(transitionMs, 0, 1000, d.transitionMs)
        s.preserveAttackMs = c(preserveAttackMs, 0, 1000, d.preserveAttackMs)
        s.hardRetuneMs = c(hardRetuneMs, 0, 1000, d.hardRetuneMs)
        s.breathReductionDb = c(breathReductionDb, 0, 60, d.breathReductionDb)
        return s
    }
}

/// 换气声区间（样本坐标）
public struct BreathRegion: Codable, Equatable, Sendable {
    public var startSample: Int
    public var endSample: Int
    public var confidence: Float

    public init(startSample: Int, endSample: Int, confidence: Float) {
        self.startSample = startSample
        self.endSample = endSample
        self.confidence = confidence
    }
}

/// 一次完整分析的结果（导入时算一次，缓存进工程）
public struct VocalAnalysis: Codable, Equatable, Sendable {
    public var track: PitchTrack
    public var notes: [Note]
    public var detectedKey: MusicalKey
    public var breaths: [BreathRegion]
    public var activeRMSDb: Double   // 有声帧的平均 RMS（dBFS），用来自动设定输入电平
    public var peakDb: Double

    public init(track: PitchTrack, notes: [Note], detectedKey: MusicalKey, breaths: [BreathRegion], activeRMSDb: Double, peakDb: Double) {
        self.track = track
        self.notes = notes
        self.detectedKey = detectedKey
        self.breaths = breaths
        self.activeRMSDb = activeRMSDb
        self.peakDb = peakDb
    }
}
