import SwiftUI
import Observation
import AppKit
import UniformTypeIdentifiers
import os
import VocalCore
import VocalDSP
import VocalPitch

// 【D 负责实现方法体】全局状态。E（音高编辑器）和 F（检查器/EQ）只通过这里列出的属性和方法访问数据；
// 签名不要改（可以新增）。所有属性在主线程访问。

enum InspectorTab: String, CaseIterable, Identifiable {
    case pitch = "修音", tone = "音色", dynamics = "动态", space = "空间", mix = "混音"
    var id: String { rawValue }
    var systemImage: String {
        switch self {
        case .pitch: return "tuningfork"
        case .tone: return "slider.vertical.3"
        case .dynamics: return "waveform.path.ecg"
        case .space: return "sparkles"
        case .mix: return "dial.medium"
        }
    }
}

enum CenterView: String, CaseIterable, Identifiable {
    case pitchEditor = "音高编辑", eqCurve = "频响曲线"
    var id: String { rawValue }
}

enum ABMode: String, CaseIterable, Identifiable {
    case processed = "处理后", original = "原声"
    var id: String { rawValue }
}

/// 后台任务进度（分离、分析、导出），非 nil 时界面显示进度面板
struct BusyState: Equatable {
    var title: String
    var detail: String = ""
    var progress: Double? = nil     // nil = 不确定进度
    var cancellable: Bool = false
}

/// 导出完成后的结果（界面弹出提示）
struct ExportResult: Equatable, Identifiable {
    var id = UUID()
    var url: URL
    var content: ExportContent
    var format: ExportFormat
    var integratedLUFS: Double
    var truePeakDb: Double
    var duration: Double
}

/// 撤销用的快照：修音设置、逐音修改、混音设置（和当时的预设名、“按录音匹配音色”开关）
struct EditSnapshot: Equatable {
    var pitch: PitchCorrectionSettings
    var noteEdits: [Int: NoteEdit]
    var mix: MixSettings
    var presetID: String?
    /// 音色匹配开关（nil = 工程没有测过音色）。开关会改 EQ，所以必须和 EQ 一起撤销，否则开关显示和实际 EQ 对不上
    var toneMatchEnabled: Bool? = nil
    /// 时间轴剪辑（nil = 整段）
    var clips: [TimelineClip]? = nil
    var timing: TimingSettings? = nil
}

/// 导入时发现录音本身不能用（给用户的中文说明）
enum ImportProblem: LocalizedError, Equatable {
    case tooShort(seconds: Double)
    case silent
    case noVocalAfterSeparation

    static let minimumSeconds = 1.0
    /// 峰值低于 -60 dBFS 视为静音
    static let silentPeak: Float = 0.001

    var errorDescription: String? {
        switch self {
        case .tooShort(let s):
            return String(format: "这段录音太短了（只有 %.1f 秒），没法修音。请选一段至少 1 秒的唱歌录音。", s)
        case .silent:
            return "这段录音几乎没有声音（像是静音）。请检查是不是选错了文件，或者录音时麦克风没有收到声音。"
        case .noVocalAfterSeparation:
            return "分离之后几乎没有人声，这段录音里可能只有伴奏。如果这本来就是清唱录音，请改用“只有人声”导入。"
        }
    }

    /// 检查导入的音频：太短或几乎静音就报错
    static func check(_ audio: AudioData) throws {
        guard audio.sampleRate > 0 else { throw AudioFileError.empty }
        if audio.duration < minimumSeconds { throw ImportProblem.tooShort(seconds: audio.duration) }
        if peak(audio) < silentPeak { throw ImportProblem.silent }
    }

    static func peak(_ audio: AudioData) -> Float {
        var p: Float = 0
        for ch in audio.channels {
            ch.withUnsafeBufferPointer { b in
                for v in b where abs(v) > p { p = abs(v) }
            }
        }
        return p
    }
}

/// 播放状态单独一个对象，playhead 高频更新时只重绘关心它的视图
@MainActor @Observable final class TransportState {
    var isPlaying = false
    var currentTime: Double = 0       // 秒
    var duration: Double = 0
    var loopEnabled = false
    var loopStart: Double = 0
    var loopEnd: Double = 0
    var followPlayhead = true          // 播放时编辑器自动翻页
}

@MainActor @Observable final class AppState {
    var singing: SingingRoom?

    func openSingingRoom() {
        guard !hasProject, busy == nil, singing == nil else { return }
        singing = SingingRoom(in: projectsDirectory)
    }

    func mixRecording() {
        guard let room = singing, let draft = room.draft, let folder = room.folder,
              room.idle, room.hasTake, busy == nil else { return }
        let fallback = room.currentBacking?.directory(in: room.libraryRoot)
        let guide = (TimingReference.read(folder) ?? fallback.flatMap(TimingReference.read))?.transposed(by: draft.semitones)
        importSeparateTracks(vocalURL: draft.take(folder), backingURL: draft.backing(folder), recordingName: draft.title, guide: guide)
    }

    // MARK: 工程数据
    var projectURL: URL?
    var project: Project?
    var timingMap = TimingMap()
    var analysis: VocalAnalysis?
    var vocalOriginal: [Float] = []           // 未修音人声（单声道）
    var vocalTuned: [Float] = []              // 修音后人声（单声道，与原声等长）
    var backing: AudioData?                   // 立体声伴奏
    var vocalOverview: WaveformOverview?
    var backingOverview: WaveformOverview?
    var tunedOverview: WaveformOverview?
    /// 每帧修音后的目标 MIDI（.nan = 无声），与 analysis.track 帧对齐；设置变化后立即同步重算
    var correctedCurve: [Float] = []

    // MARK: 界面状态
    var inspectorTab: InspectorTab = .pitch
    var centerView: CenterView = .pitchEditor
    var selectedNoteIDs: Set<Int> = [] {
        // 选了音符就不再选着片段（Delete 键只作用于一种东西）
        didSet { if !selectedNoteIDs.isEmpty && (!selectedClipIndices.isEmpty || selectedGapTime != nil) { clearTimelineSelection() } }
    }
    /// 剪辑轨上选中的片段（编号 = timelineClips 的下标）
    var selectedClipIndices: Set<Int> = []
    /// 剪辑轨上选中的“删掉的部分”（记一个落在里面的时间）
    var selectedGapTime: Double?
    var abMode: ABMode = .processed {
        didSet { if abMode != oldValue { applyABToEngine() } }
    }
    var vocalMuted = false {
        didSet { if vocalMuted != oldValue { applyMonitorToEngine() } }
    }
    var backingMuted = false {
        didSet { if backingMuted != oldValue { applyMonitorToEngine() } }
    }
    var busy: BusyState?
    var errorMessage: String?
    /// 提示性的消息（不是出错）也用 errorMessage 的弹窗显示；errorMessage 等于这段文字时，弹窗标题用“提示”
    var noticeText: String?
    /// 显示一条提示（弹窗标题“提示”，而不是“出了点问题”）
    func showNotice(_ text: String) {
        noticeText = text
        errorMessage = text
    }
    var alertTitle: String { errorMessage != nil && errorMessage == noticeText ? "提示" : "出了点问题" }
    var isRenderingTune = false               // 后台正在重算修音
    var presets: [Preset] = []
    /// 编辑器可视范围（秒），时间线概览和音高编辑器共用。
    /// 写进 NaN/∞ 时（例如 0 宽的视图换算出来的）退回默认值，极端大的值夹到够用的范围：
    /// 后面画图、设循环区要把它们换成整数下标，NaN/∞/超大值会让程序崩溃。
    var visibleStart: Double = 0 {
        didSet {
            if !visibleStart.isFinite { visibleStart = 0 } else if abs(visibleStart) > 1e7 { visibleStart = min(max(visibleStart, -1e7), 1e7) }
        }
    }
    var visibleDuration: Double = 10 {
        didSet {
            if !(visibleDuration.isFinite && visibleDuration > 0) { visibleDuration = 10 } else if visibleDuration > 1e7 { visibleDuration = 1e7 }
        }
    }
    /// 音高编辑器纵向范围（MIDI）
    var visibleLowMidi: Double = 48 {
        didSet {
            if !visibleLowMidi.isFinite { visibleLowMidi = 48 } else if abs(visibleLowMidi) > 1000 { visibleLowMidi = min(max(visibleLowMidi, -1000), 1000) }
        }
    }
    var visibleHighMidi: Double = 80 {
        didSet {
            if !visibleHighMidi.isFinite { visibleHighMidi = 80 } else if abs(visibleHighMidi) > 1000 { visibleHighMidi = min(max(visibleHighMidi, -1000), 1000) }
        }
    }
    /// 显示“导出”面板
    var showingExport = false
    /// 显示“导入方式”选择（录音里是否有伴奏）
    var pendingImportURL: URL?

    // MARK: 新增（D）
    /// 响度补偿（处理后达到目标响度所需增益）和原声等响度增益，后台测量
    var makeupGainDb: Double = 0
    var bypassGainDb: Double = 0
    var isMeasuringLoudness = false
    /// 导出完成的提示
    var exportResult: ExportResult?
    /// 有没有还没写盘的修改（自动保存会在 2 秒后写入）
    var hasUnsavedChanges = false
    var lastSavedAt: Date?
    /// 人声分离引擎检查结果（启动时后台检查一次）
    var separationChecked = false
    /// 显示“存为我的预设”对话框
    var showingSavePreset = false

    private var separationRuntime: SeparationRuntime?
    private var undoStack: [EditSnapshot] = []
    private var redoStack: [EditSnapshot] = []
    private var recentPaths: [String] = []

    @ObservationIgnored private var committed: EditSnapshot?
    @ObservationIgnored private var lastEditTime = Date.distantPast
    @ObservationIgnored private var jobTask: Task<Void, Never>?
    @ObservationIgnored private var jobID = 0
    @ObservationIgnored private var loadToken = 0
    @ObservationIgnored private var tuneDebounce: Task<Void, Never>?
    @ObservationIgnored private var tuneDebouncePending = false
    @ObservationIgnored private var tuneInFlight = false
    @ObservationIgnored private var tuneRequestID = 0
    @ObservationIgnored private var tuneAppliedID = 0
    @ObservationIgnored private var loudnessDebounce: Task<Void, Never>?
    @ObservationIgnored private var loudnessDebouncePending = false
    @ObservationIgnored private var loudnessInFlight = false
    @ObservationIgnored private var loudnessPending = false
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?
    @ObservationIgnored private var transportTimer: Timer?
    @ObservationIgnored private var autosaveErrorShown = false
    /// 自检/测试时把新工程放到这个目录（默认放在 ~/Music/XYZ VocalStudio）
    @ObservationIgnored var projectsDirectoryOverride: URL?
    /// 自检/测试时“我的预设”存到这个目录（默认 ~/Library/Application Support/XYZ VocalStudio/Presets）
    @ObservationIgnored var userPresetsDirectoryOverride: URL? {
        didSet { presets = loadPresets() }
    }
    /// 自检时不改最近工程列表
    @ObservationIgnored var recordsRecentProjects = true
    /// 查找人声分离引擎（测试里可以换成“找不到”，不用动用户真实的分离引擎目录）
    @ObservationIgnored var separationLocator: @Sendable () -> SeparationRuntime? = { SeparationEngine.locateRuntime() }
    /// 正在导入、还没装载完成的新工程包（中途取消/出错/退出时删掉，免得留下半成品）
    @ObservationIgnored private var importingPackageURL: URL?
    /// 当前工程包的书签：工程打开期间在 Finder 里被改名/移动时，用它找到新位置
    @ObservationIgnored private var projectBookmark: Data?

    let transport = TransportState()
    let playback: PlaybackEngine

    private static let recentKey = "XYZVocalStudio.recentProjects"
    static let maxUndoSteps = 200
    static let undoCoalesceSeconds = 0.6

    init() {
        playback = PlaybackEngine()
        presets = PresetLibrary.all()
        recentPaths = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
        // 调试截图 / 自检 / 单元测试时不改用户的最近工程列表
        let args = CommandLine.arguments
        if args.contains("--snapshot") || args.contains("--selftest") || NSClassFromString("XCTestCase") != nil {
            recordsRecentProjects = false
        }
        refreshSeparationRuntime()
    }

    /// 后台重新查找人声分离引擎（启动时一次；测试换了 separationLocator 后再调一次）
    func refreshSeparationRuntime() {
        separationCheckID += 1
        let id = separationCheckID
        Task { @MainActor [weak self] in
            // 在任务真正开始时才取查找函数：调用方同步换掉 separationLocator 也能生效
            guard let locate = self?.separationLocator else { return }
            let rt = await Self.offMain { locate() }
            guard let self, self.separationCheckID == id else { return }
            self.separationRuntime = rt
            self.separationChecked = true
        }
    }
    @ObservationIgnored private var separationCheckID = 0

    var hasProject: Bool { project != nil }
    var separationAvailable: Bool { separationRuntime != nil }

    /// 内置预设 + 我的预设
    private func loadPresets() -> [Preset] {
        guard let dir = userPresetsDirectoryOverride else { return PresetLibrary.all() }
        return PresetLibrary.builtIn + PresetLibrary.userPresets(in: dir)
    }

    // MARK: 设置（界面用 @Bindable 直接绑定这些计算属性；写入会自动：更新引擎 / 重算修音 / 记录撤销 / 自动保存）
    var pitchSettings: PitchCorrectionSettings {
        get { project?.pitch ?? PitchCorrectionSettings() }
        set {
            // 越界/NaN 的值夹到修音引擎能用的范围（正常值原样保留），免得存进工程、或让界面换算整数时崩溃
            let v = newValue.sanitized()
            guard project != nil, v != project?.pitch else { return }
            project?.pitch = v
            pitchSettingsChanged()
        }
    }

    var mixSettings: MixSettings {
        get { project?.mix ?? MixSettings() }
        set {
            guard project != nil, newValue != project?.mix else { return }
            // 含 NaN/∞ 的混音设置整个不收（界面上的滑杆给不出这种值）：存进工程后每次打开都会让效果器和界面出问题
            guard !Self.containsNonFiniteNumber(newValue) else { return }
            project?.mix = newValue
            mixSettingsChanged()
        }
    }

    /// 结构体里（含嵌套、数组、可选值）有没有 NaN/∞ 的 Double/Float
    nonisolated static func containsNonFiniteNumber(_ value: Any) -> Bool {
        if let d = value as? Double { return !d.isFinite }
        if let f = value as? Float { return !f.isFinite }
        if let c = value as? CGFloat { return !c.isFinite }
        let m = Mirror(reflecting: value)
        if m.displayStyle == nil { return false }      // 基本类型（Int、Bool、String…）
        for child in m.children where containsNonFiniteNumber(child.value) { return true }
        return false
    }

    var noteEdits: [Int: NoteEdit] { project?.noteEdits ?? [:] }

    func pitchSettingsChanged() {
        afterEdit(pitch: true, mix: false)
    }

    func mixSettingsChanged() {
        afterEdit(pitch: false, mix: true)
    }

    /// 任何修改之后：重算修音 / 更新混音引擎 / 记录撤销 / 安排自动保存
    private func afterEdit(pitch: Bool, mix: Bool, timeline: Bool = false, coalesce: Bool = true, recordUndo: Bool = true) {
        guard let project else { return }
        if pitch {
            if let analysis, project.timing != committed?.timing || !recordUndo {
                timingMap = TimingMap(analysis: analysis, settings: project.timing, duration: recordingDuration)
            }
            recomputeCorrectedCurve()
            scheduleTuneRender()
        }
        if mix {
            playback.setSettings(project.mix)
            scheduleLoudnessUpdate(delay: 1.0)
        }
        if timeline {
            applyTimelineToEngine()
            // 响度补偿按剪辑后的成品测（拖片段边缘时等松手再测）
            scheduleLoudnessUpdate(delay: 1.0)
        }
        if recordUndo { recordChange(coalesce: coalesce) }
        markDirty()
    }

    // MARK: 音符编辑
    func noteEdit(for id: Int) -> NoteEdit { noteEdits[id] ?? NoteEdit() }
    func setNoteEdit(_ edit: NoteEdit, for ids: Set<Int>) {
        guard project != nil, !ids.isEmpty else { return }
        let edit = edit.sanitized()   // 目标音夹到 0...127，NaN 当作“没改”
        var edits = project!.noteEdits
        for id in ids {
            if edit.isEmpty { edits.removeValue(forKey: id) } else { edits[id] = edit }
        }
        guard edits != project!.noteEdits else { return }
        project!.noteEdits = edits
        afterEdit(pitch: true, mix: false)
    }
    /// 把一个音的目标设成 midi（浮点，可含音分）
    func setNoteTarget(_ id: Int, midi: Double) {
        guard project != nil, midi.isFinite else { return }
        var e = noteEdit(for: id)
        e.targetMidi = min(max(midi, 0), 127)
        e.bypass = false
        setNoteEdit(e, for: [id])
    }
    /// 选中音符整体上下移（半音为单位，可为小数）
    func nudgeSelectedNotes(semitones: Double) {
        guard project != nil, let notes = analysis?.notes, !selectedNoteIDs.isEmpty, semitones != 0, semitones.isFinite else { return }
        var edits = project!.noteEdits
        for note in notes where selectedNoteIDs.contains(note.id) {
            var e = edits[note.id] ?? NoteEdit()
            let base = e.targetMidi ?? targetMidi(of: note)
            var t = base + semitones
            // 整半音移动时对齐到整数（避免浮点误差累积成几音分）
            if semitones.rounded() == semitones, base.rounded() == base { t = t.rounded() }
            e.targetMidi = min(max(t, 0), 127)
            e.bypass = false
            edits[note.id] = e
        }
        guard edits != project!.noteEdits else { return }
        project!.noteEdits = edits
        afterEdit(pitch: true, mix: false)
    }
    func resetSelectedNotes() {
        guard project != nil, !selectedNoteIDs.isEmpty else { return }
        var edits = project!.noteEdits
        var timing = project!.timing
        for id in selectedNoteIDs {
            edits.removeValue(forKey: id)
            timing?.manual.removeValue(forKey: id)
        }
        guard edits != project!.noteEdits || timing != project!.timing else { return }
        project!.noteEdits = edits
        project!.timing = timing
        afterEdit(pitch: true, mix: false, coalesce: false)
    }
    func toggleBypassSelectedNotes() {
        guard project != nil, !selectedNoteIDs.isEmpty else { return }
        var edits = project!.noteEdits
        let allBypassed = selectedNoteIDs.allSatisfy { edits[$0]?.bypass == true }
        for id in selectedNoteIDs {
            var e = edits[id] ?? NoteEdit()
            e.bypass = !allBypassed
            if e.isEmpty { edits.removeValue(forKey: id) } else { edits[id] = e }
        }
        guard edits != project!.noteEdits else { return }
        project!.noteEdits = edits
        afterEdit(pitch: true, mix: false, coalesce: false)
    }
    /// 修音后音块的中心（画图用）
    func correctedCenter(of note: Note) -> Double {
        PitchCorrector.correctedCenter(note, settings: pitchSettings, edit: noteEdits[note.id])
    }
    func targetMidi(of note: Note) -> Double {
        PitchCorrector.noteTarget(note, settings: pitchSettings, edit: noteEdits[note.id])
    }
    func selectAllNotes() { selectedNoteIDs = Set(analysis?.notes.map(\.id) ?? []) }

    /// 当前 analysis.notes 的 detectedMidi 是按哪个 A4 换算的（分析结果按 440 保存）
    private var analysisA4: Double = 440

    /// A4 基准改了以后，把音符的 detectedMidi 换到同一基准，保证音块和音高曲线对齐
    private func alignAnalysisToA4() {
        guard var a = analysis, let target = project?.pitch.referenceA4, target.isFinite, target > 100, target < 1000 else { return }
        if abs(target - analysisA4) < 1e-9 { return }
        let delta = 12 * log2(analysisA4 / target)
        for i in a.notes.indices { a.notes[i].detectedMidi += delta }
        analysis = a
        analysisA4 = target
    }

    private func recomputeCorrectedCurve() {
        alignAnalysisToA4()
        guard let analysis, let project else { correctedCurve = []; return }
        correctedCurve = PitchCorrector.correctedMidiCurve(analysis: analysis, settings: project.pitch, edits: project.noteEdits)
    }

    // MARK: 按录音匹配音色
    var toneMatch: ToneMatchState? { project?.toneMatch }

    /// 打开/关闭“按录音匹配音色”：从当前预设的 EQ 重新出发（会覆盖手动改过的 EQ 增益）
    func setToneMatchEnabled(_ on: Bool) {
        guard var p = project, var tm = p.toneMatch, tm.enabled != on else { return }
        tm.enabled = on
        p.toneMatch = tm
        if let id = p.presetID, let preset = presets.first(where: { $0.id == id }) ?? PresetLibrary.preset(id: id) {
            var eq = preset.mix.vocal.eq
            if on { eq = ToneMatch.adjustedEQ(eq, compensation: tm.compensationDb, sampleRate: p.sampleRate) }
            p.mix.vocal.eq = eq
        } else {
            // 没有对应的预设（例如“我的预设”被删了）：在当前 EQ 上加上 / 去掉补偿，保证开关和 EQ 一致
            let comp = on ? tm.compensationDb : tm.compensationDb.map { -$0 }
            p.mix.vocal.eq = ToneMatch.adjustedEQ(p.mix.vocal.eq, compensation: comp, sampleRate: p.sampleRate)
        }
        project = p
        afterEdit(pitch: false, mix: true, coalesce: false)
    }

    // MARK: 预设
    var currentPresetID: String? { project?.presetID }
    func applyPreset(_ preset: Preset) {
        guard var p = project else { return }
        let before = p
        preset.apply(to: &p)
        // 手改过的“我的预设”文件里可能有越界的修音参数：和界面写入一样夹到合法范围
        p.pitch = p.pitch.sanitized()
        project = p
        afterEdit(pitch: before.pitch != p.pitch || before.noteEdits != p.noteEdits,
                  mix: before.mix != p.mix, coalesce: false)
    }
    func saveCurrentAsPreset(name: String) {
        guard var p = project else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // 同名的“我的预设”直接覆盖
        let existing = presets.first { !$0.isBuiltIn && $0.name == trimmed }
        let id = existing?.id ?? "user-" + UUID().uuidString.lowercased().prefix(8)
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        // 开着“按录音匹配音色”时，当前 EQ 里含有这条录音的补偿。存进预设前先去掉补偿：
        // 否则以后应用这个预设会再补一遍（同一条录音上变成双倍补偿，换一条录音也不对）
        var presetMix = p.mix
        if let tm = p.toneMatch, tm.enabled {
            presetMix.vocal.eq = ToneMatch.adjustedEQ(p.mix.vocal.eq, compensation: tm.compensationDb.map { -$0 },
                                                      sampleRate: p.sampleRate)
        }
        let preset = Preset(id: id, name: trimmed, summary: "我的预设（\(df.string(from: Date())) 从工程“\(p.name)”保存）",
                            isBuiltIn: false, pitch: p.pitch, mix: presetMix)
        do {
            if let dir = userPresetsDirectoryOverride {
                try PresetLibrary.saveUserPreset(preset, in: dir)
            } else {
                try PresetLibrary.saveUserPreset(preset)
            }
            presets = loadPresets()
            // 工程按刚存的预设重新套一次（补偿折算有零点几 dB 以内的取整差），这样存完不会马上显示“已改动”
            let before = p
            preset.apply(to: &p)
            project = p
            afterEdit(pitch: before.pitch != p.pitch || before.noteEdits != p.noteEdits, mix: before.mix != p.mix, coalesce: false)
        } catch {
            errorMessage = "保存预设失败：\(Self.describe(error))"
        }
    }
    func deleteUserPreset(_ preset: Preset) {
        guard !preset.isBuiltIn else { return }
        do {
            if let dir = userPresetsDirectoryOverride {
                try PresetLibrary.deleteUserPreset(id: preset.id, in: dir)
            } else {
                try PresetLibrary.deleteUserPreset(id: preset.id)
            }
            presets = loadPresets()
        } catch {
            errorMessage = "删除预设失败：\(Self.describe(error))"
        }
    }
    /// 当前设置和所选预设是否不同（界面显示“已改动”）
    var presetModified: Bool {
        guard let project, let id = project.presetID, let preset = presets.first(where: { $0.id == id }) else { return false }
        var p = project
        preset.apply(to: &p)
        return p.pitch != project.pitch || p.mix != project.mix
    }
    var currentPreset: Preset? {
        guard let id = currentPresetID else { return nil }
        return presets.first { $0.id == id }
    }

    // MARK: 文件
    func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "打开录音或工程"
        panel.message = "选一段唱歌录音（WAV、M4A、MP3、FLAC…），或者一个 .vocalstudio 工程"
        panel.prompt = "打开"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = Self.audioContentTypes + [Self.projectContentType]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openURL(url)
    }

    /// 只选音频文件，然后按指定方式导入
    func showImportPanel(containsBacking: Bool) {
        guard let url = Self.chooseAudioFile(title: containsBacking ? "选择带伴奏的录音" : "选择人声录音",
                                             message: containsBacking ? "选一段人声和伴奏混在一起的录音，软件会自动把人声分离出来"
                                                                      : "选一段清唱 / 干声录音（只有人声）") else { return }
        importAudio(url: url, containsBacking: containsBacking)
    }

    /// 分别选人声文件和伴奏文件
    func showSeparateTracksPanel() {
        guard let vocal = Self.chooseAudioFile(title: "第 1 步：选择人声文件", message: "先选人声（清唱 / 干声）") else { return }
        let backing = Self.chooseAudioFile(title: "第 2 步：选择伴奏文件", message: "再选伴奏；没有伴奏就点“取消”")
        importSeparateTracks(vocalURL: vocal, backingURL: backing)
    }

    func showOpenProjectPanel() {
        let panel = NSOpenPanel()
        panel.title = "打开工程"
        panel.message = "选择一个 .vocalstudio 工程"
        panel.prompt = "打开"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowedContentTypes = [Self.projectContentType]
        panel.directoryURL = projectsDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openURL(url)
    }

    /// 按文件类型分派：工程 → 打开；音频 → 询问有没有伴奏
    func openURL(_ url: URL) {
        if Self.isProjectURL(url) {
            openProject(url: url)
        } else if Self.isAudioURL(url) {
            pendingImportURL = url
        } else {
            errorMessage = "不认识这个文件：“\(url.lastPathComponent)”。请选择唱歌录音（WAV、M4A、MP3、FLAC 等）或 .vocalstudio 工程。"
        }
    }

    /// 打开音频：containsBacking = true 时先做人声分离
    func importAudio(url: URL, containsBacking: Bool) {
        pendingImportURL = nil
        if containsBacking && separationRuntime == nil {
            // 分离引擎不可用：先说清楚，不要关掉当前工程再报错
            if let rt = separationLocator() {
                separationRuntime = rt
                separationChecked = true
            } else {
                separationChecked = true
                errorMessage = SeparationError.runtimeNotFound.errorDescription
                return
            }
        }
        closeProject()
        let name = Self.projectName(from: url)
        runJob(title: "正在读取录音…", detail: url.lastPathComponent) { [weak self] jobID in
            guard let self else { return }
            let audio = try await Self.offMainThrowing { () -> AudioData in
                let a = try AudioFileIO.read(url)
                guard a.frameCount > 0 else { throw AudioFileError.empty }
                try ImportProblem.check(a)
                return a.upsampledForProcessing()
            }
            try Task.checkCancellation()
            var vocal: AudioData
            var backingAudio: AudioData?
            if containsBacking {
                var runtime = self.separationRuntime
                if runtime == nil {
                    let locate = self.separationLocator
                    runtime = await Self.offMain { locate() }
                }
                guard let runtime else { throw SeparationError.runtimeNotFound }
                self.setBusy(BusyState(title: "正在分离人声和伴奏…",
                                       detail: "用本机的 Demucs 模型把人声单独拿出来，一首歌大约 1–3 分钟",
                                       progress: 0, cancellable: true), job: jobID)
                let relay = self.progressRelay(job: jobID)
                let result = try await SeparationEngine.separate(audio, runtime: runtime, quality: .best) { p in relay.report(p) }
                try Task.checkCancellation()
                let sr = audio.sampleRate
                let mono = await Self.offMain { result.vocals.mono() }
                vocal = AudioData(mono: mono, sampleRate: sr)
                // 伴奏-only 的录音分离出来人声几乎是静音，建出来的工程没法用
                if ImportProblem.peak(vocal) < ImportProblem.silentPeak { throw ImportProblem.noVocalAfterSeparation }
                backingAudio = result.backing.stereo()
            } else {
                let mono = await Self.offMain { audio.mono() }
                vocal = AudioData(mono: mono, sampleRate: audio.sampleRate)
            }
            try Task.checkCancellation()
            try await self.finishImport(name: name, vocal: vocal, backing: backingAudio, separated: containsBacking,
                                        sourceFile: url, jobID: jobID)
        }
    }

    func importSeparateTracks(vocalURL: URL, backingURL: URL?, recordingName: String? = nil, guide: TimingGuide? = nil) {
        pendingImportURL = nil
        closeProject()
        let name = recordingName ?? Self.projectName(from: vocalURL)
        runJob(title: "正在读取人声和伴奏…", detail: vocalURL.lastPathComponent) { [weak self] jobID in
            guard let self else { return }
            let v = try await Self.offMainThrowing { () -> AudioData in
                let a = try AudioFileIO.read(vocalURL)
                guard a.frameCount > 0 else { throw AudioFileError.empty }
                try ImportProblem.check(a)
                return a.upsampledForProcessing()
            }
            var b: AudioData?
            if let backingURL {
                let raw = try await Self.offMainThrowing { try AudioFileIO.read(backingURL) }
                b = raw.frameCount > 0 ? raw.stereo() : nil
            }
            try Task.checkCancellation()
            let mono = await Self.offMain { v.mono() }
            try await self.finishImport(name: name, vocal: AudioData(mono: mono, sampleRate: v.sampleRate), backing: b,
                                        separated: false, sourceFile: recordingName == nil ? vocalURL : nil, jobID: jobID, guide: guide)
            if recordingName != nil {
                self.singing?.leave()
                self.singing = nil
            }
        }
    }

    /// 导入的后半段：建工程包 → 分析 → 调性/输入电平/音色匹配/默认预设 → 修音 → 装载。
    /// 工程包建好以后如果被取消或出错，删掉这个半成品（否则最近工程里会出现一个没套预设、没分析的工程）。
    private func finishImport(name: String, vocal: AudioData, backing: AudioData?, separated: Bool, sourceFile: URL?, jobID: Int, guide: TimingGuide? = nil) async throws {
        setBusy(BusyState(title: "正在建立工程…", detail: name), job: jobID)
        let location = newProjectLocation(name: name)
        let initial = Project(name: location.deletingPathExtension().lastPathComponent, sampleRate: vocal.sampleRate,
                              hasBacking: backing != nil, separated: separated, sourceFileName: sourceFile?.lastPathComponent,
                              presetID: PresetLibrary.defaultPresetID)
        let loaded = try await Self.offMainThrowing {
            try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
            return try ProjectPackage.create(at: location, project: initial, vocal: vocal, backing: backing, sourceFile: sourceFile)
        }
        importingPackageURL = loaded.url
        let analysis: VocalAnalysis
        do {
            try Task.checkCancellation()
            analysis = try await analyze(loaded, jobID: jobID)
            // 调性、输入电平、按这条录音的音色差异修正预设 EQ（见 ToneMatch），最后套默认预设
            let base = loaded.project
            let samples = loaded.vocal.channels.first ?? []
            let preset = presets.first { $0.id == PresetLibrary.defaultPresetID } ?? PresetLibrary.defaultPreset
            let project = await Self.offMain { () -> Project in
                var p = base
                if let guide {
                    var timing = TimingSettings()
                    timing.align(analysis, to: guide)
                    p.timing = timing
                }
                p.applyAutoSettings(from: analysis)
                p.measureToneMatch(vocal: samples, analysis: analysis)
                preset.apply(to: &p)
                p.balanceImportedTracks(vocal: samples, backing: loaded.backing, analysis: analysis)
                return p
            }
            try Task.checkCancellation()
            var ready = loaded
            ready.project = project
            try await install(ready, analysis: analysis, jobID: jobID)
        } catch {
            discardImportingPackage()
            throw error
        }
        importingPackageURL = nil
        saveProject()
        if analysis.notes.isEmpty {
            showNotice("没有在这段录音里找到清楚的唱歌音符，所以修音不会起作用（音色、混响等效果仍然可以用）。"
                + (separated ? "" : "如果录音里带着伴奏，请重新导入并选“带伴奏的录音”。"))
        }
    }

    /// 删掉还没装载完成的新工程包（只删本次导入新建的那一个）
    private func discardImportingPackage() {
        guard let url = importingPackageURL else { return }
        importingPackageURL = nil
        removeRecent(url)
        if projectURL?.standardizedFileURL == url.standardizedFileURL { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 分析人声并写分析缓存
    private func analyze(_ loaded: LoadedProject, jobID: Int) async throws -> VocalAnalysis {
        setBusy(BusyState(title: "正在分析音高…", detail: "找出每一个音符、调性和换气声", progress: 0), job: jobID)
        let samples = loaded.vocal.channels.first ?? []
        let sr = loaded.vocal.sampleRate
        let relay = progressRelay(job: jobID)
        let analysis = await Self.offMain { VocalAnalyzer.analyze(samples, sampleRate: sr, progress: { relay.report($0) }) }
        try Task.checkCancellation()
        let url = loaded.url
        try? await Self.offMainThrowing { try ProjectPackage.saveAnalysis(analysis, to: url) }
        return analysis
    }

    private struct PreparedProject: @unchecked Sendable {
        var tuned: [Float]
        var curve: [Float]
        var vocalOverview: WaveformOverview
        var tunedOverview: WaveformOverview
        var backingOverview: WaveformOverview?
        var originalStore: SampleStore
        var tunedStore: SampleStore
        var backingL: SampleStore?
        var backingR: SampleStore?
    }

    /// 渲染修音、建波形概览，然后把工程装进界面和播放引擎
    private func install(_ loaded: LoadedProject, analysis: VocalAnalysis, jobID: Int) async throws {
        setBusy(BusyState(title: "正在准备修音…", detail: "按当前设置渲染一遍修音后的人声"), job: jobID)
        let vocal = loaded.vocal.channels.first ?? []
        let sr = loaded.vocal.sampleRate > 0 ? loaded.vocal.sampleRate : loaded.project.sampleRate
        let safe = Self.sanitizedPitch(loaded.project)   // 和 applyPrepared 里装进界面的设置一致
        let pitch = safe.pitch
        let edits = safe.noteEdits
        let backingAudio = loaded.backing
        let prepared = await Self.offMain {
            Self.prepare(vocal: vocal, tuned: nil, backing: backingAudio, sampleRate: sr, analysis: analysis, pitch: pitch, edits: edits, timing: safe.timing)
        }
        try Task.checkCancellation()
        applyPrepared(prepared, project: loaded.project, url: loaded.url, analysis: analysis, vocal: vocal,
                      backing: backingAudio, sampleRate: sr)
    }

    /// 修音设置和逐音修改夹到合法范围（旧版本或被改坏的工程文件里可能有越界值/NaN）；正常工程原样返回
    nonisolated static func sanitizedPitch(_ project: Project) -> Project {
        var p = project
        p.pitch = p.pitch.sanitized()
        var edits: [Int: NoteEdit] = [:]
        for (id, e) in p.noteEdits {
            let s = e.sanitized()
            if !s.isEmpty { edits[id] = s }
        }
        p.noteEdits = edits
        p.timing = p.timing?.sanitized()
        return p
    }

    /// 同步装载一个内存中的工程（不写文件；调试截图/预览用）
    func installInMemory(project: Project, analysis: VocalAnalysis, vocal: [Float], tuned: [Float]? = nil, backing: AudioData?) {
        closeProject()
        let sr = project.sampleRate > 0 ? project.sampleRate : 44100
        let safe = Self.sanitizedPitch(project)
        let prepared = Self.prepare(vocal: vocal, tuned: tuned, backing: backing, sampleRate: sr, analysis: analysis,
                                    pitch: safe.pitch, edits: safe.noteEdits, timing: safe.timing)
        applyPrepared(prepared, project: project, url: nil, analysis: analysis, vocal: vocal, backing: backing, sampleRate: sr)
    }

    /// 把按 A4 = 440 切的音符中心换到 a4 基准上（和 alignAnalysisToA4 的算法逐位一致）
    nonisolated static func alignedAnalysis(_ a: VocalAnalysis, toA4 a4: Double) -> VocalAnalysis {
        guard a4.isFinite, a4 > 100, a4 < 1000, abs(a4 - 440) >= 1e-9 else { return a }
        var r = a
        let delta = 12 * log2(440 / a4)
        for i in r.notes.indices { r.notes[i].detectedMidi += delta }
        return r
    }

    /// 后台准备：修音渲染、目标曲线、波形概览、播放缓冲。analysis 是按 440 切的（分析缓存就是这样存的）。
    nonisolated private static func prepare(vocal: [Float], tuned: [Float]?, backing: AudioData?, sampleRate sr: Double,
                                            analysis analysis440: VocalAnalysis, pitch: PitchCorrectionSettings,
                                            edits: [Int: NoteEdit], timing: TimingSettings?) -> PreparedProject {
        // 先和装载后的界面（applyPrepared → alignAnalysisToA4）一样把音符换到工程的 A4 基准上再渲染：
        // 手动目标音是按这个基准记的，否则 A4 ≠ 440 的工程重新打开后，手动改过的音会偏几十音分（导出也会错）
        let analysis = alignedAnalysis(analysis440, toA4: pitch.referenceA4)
        var t = tuned ?? VocalTuner.render(vocal, sampleRate: sr, analysis: analysis, settings: pitch, edits: edits, timing: timing)
        if t.count != vocal.count {
            t = t.count > vocal.count ? Array(t.prefix(vocal.count)) : t + [Float](repeating: 0, count: vocal.count - t.count)
        }
        let curve = PitchCorrector.correctedMidiCurve(analysis: analysis, settings: pitch, edits: edits)
        let bl = backing?.channels.first
        let br = backing.flatMap { $0.channels.count > 1 ? $0.channels[1] : $0.channels.first }
        return PreparedProject(
            tuned: t, curve: curve,
            vocalOverview: WaveformOverview(samples: vocal, sampleRate: sr),
            tunedOverview: WaveformOverview(samples: t, sampleRate: sr),
            backingOverview: backing.map { WaveformOverview(samples: $0.mono(), sampleRate: sr) },
            originalStore: SampleStore(vocal), tunedStore: SampleStore(t),
            backingL: bl.map(SampleStore.init), backingR: br.map(SampleStore.init))
    }

    private func applyPrepared(_ prepared: PreparedProject, project loadedProject: Project, url: URL?, analysis: VocalAnalysis,
                               vocal: [Float], backing backingAudio: AudioData?, sampleRate sr: Double) {
        loadToken += 1
        projectURL = url
        var proj = Self.sanitizedPitch(loadedProject)
        if proj.sampleRate <= 0 { proj.sampleRate = sr }
        project = proj
        self.analysis = analysis
        analysisA4 = 440
        alignAnalysisToA4()
        vocalOriginal = vocal
        vocalTuned = prepared.tuned
        appliedTuneInput = TuneRenderInput(pitch: proj.pitch, edits: proj.noteEdits, timing: proj.timing)
        timingMap = TimingMap(analysis: analysis, settings: proj.timing, duration: Double(vocal.count) / sr)
        backing = backingAudio
        vocalOverview = prepared.vocalOverview
        tunedOverview = prepared.tunedOverview
        backingOverview = prepared.backingOverview
        correctedCurve = prepared.curve
        selectedNoteIDs = []
        abMode = .processed
        vocalMuted = false
        backingMuted = false
        isRenderingTune = false
        tuneRequestID = 0
        tuneAppliedID = 0
        makeupGainDb = 0
        bypassGainDb = 0
        undoStack = []
        redoStack = []
        committed = currentSnapshot
        lastEditTime = .distantPast
        resetEditGesture()
        hasUnsavedChanges = false
        autosaveErrorShown = false
        projectBookmark = url.flatMap { try? $0.bookmarkData() }

        let duration = sr > 0 ? Double(vocal.count) / sr : 0
        transport.isPlaying = false
        transport.currentTime = 0
        transport.duration = duration
        transport.loopEnabled = false
        transport.loopStart = 0
        transport.loopEnd = 0
        visibleStart = 0
        visibleDuration = min(max(duration, 1), 12)
        // 纵向音高范围由音高编辑器在分析结果变化时自动适应（PitchEditorView.autoFitIfNeeded）

        playback.load(original: prepared.originalStore, tuned: prepared.tunedStore,
                      backingL: prepared.backingL, backingR: prepared.backingR, sampleRate: sr)
        clearTimelineSelection()
        // 工程里存的剪辑（旧工程没有 = 整段）。越界、重叠的片段在这里整理好
        project?.clips = TimelineEdit.normalized(proj.clips, duration: duration)
        committed = currentSnapshot
        applyTimelineToEngine()
        if let first = timelineClips.first, first.start > 0 { seek(to: first.start) }
        playback.setSettings(proj.mix)
        playback.setMonitor(vocalMuted: false, backingMuted: false)
        playback.setBypass(original: false, gainDb: 0)
        playback.setMakeupGainDb(0)
        if let url { addRecent(url) }
        scheduleLoudnessUpdate(delay: 0)
    }

    func openProject(url: URL) {
        let url = url.standardizedFileURL
        if let projectURL, projectURL.standardizedFileURL == url, project != nil { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            errorMessage = "找不到工程“\(url.deletingPathExtension().lastPathComponent)”了，它可能被移动、改名或删除。"
                + "如果只是挪了位置，请用“打开工程…”到新位置去打开。\n原来的位置：\(url.path)"
            removeRecent(url)
            return
        }
        closeProject()
        runJob(title: "正在打开工程…", detail: url.deletingPathExtension().lastPathComponent) { [weak self] jobID in
            guard let self else { return }
            let loaded = try await Self.offMainThrowing { try ProjectPackage.load(url) }
            try Task.checkCancellation()
            var analysis = loaded.analysis
            let sr = loaded.vocal.sampleRate
            if let a = analysis, a.track.frameCount == 0 || abs(a.track.sampleRate - sr) > 0.5 { analysis = nil }
            if analysis == nil {
                analysis = try await self.analyze(loaded, jobID: jobID)
            }
            guard let analysis else { throw ProjectPackageError.damaged("分析结果") }
            var prepared = loaded
            if prepared.project.toneMatch == nil {
                // 旧工程：补测音色差异，但不改动现有 EQ，所以开关记为“关”（开关状态要和 EQ 是否含补偿一致；
                // 用户打开开关时才按补偿重算 EQ）
                let base = prepared.project
                let samples = loaded.vocal.channels.first ?? []
                prepared.project = await Self.offMain { () -> Project in
                    var p = base
                    p.measureToneMatch(vocal: samples, analysis: analysis)
                    p.toneMatch?.enabled = false
                    return p
                }
            }
            try await self.install(prepared, analysis: analysis, jobID: jobID)
        }
    }

    func saveProject() {
        guard var p = project, var url = projectURL else { return }
        autosaveTask?.cancel()
        autosaveTask = nil
        if !ProjectPackage.isIntact(url) {
            // 工程包在打开期间被改名/移动/删除了：不能直接写 project.json（会在旧位置造出一个打不开的空壳）
            guard let fixed = relocateMissingPackage(from: url) else { return }
            url = fixed
        }
        p.modifiedAt = Date()
        do {
            try ProjectPackage.save(p, to: url)
            project?.modifiedAt = p.modifiedAt
            hasUnsavedChanges = false
            lastSavedAt = Date()
        } catch {
            if !autosaveErrorShown {
                autosaveErrorShown = true
                errorMessage = "保存工程失败：\(Self.describe(error))"
            }
        }
    }

    /// 工程包不在原位（打开期间被改名、移动或删除）时找一个能写的位置：
    /// 1. 按书签找到改名/移动后的新位置，以后就存到那里；
    /// 2. 找不到（被删了或进了废纸篓）而且有没保存的修改：用内存里的音频在原位置重新建一份完整的工程包，并告诉用户；
    /// 3. 没有要保存的修改：什么也不做（用户可能是有意删掉的）。
    /// 返回可以写 project.json 的位置；nil = 这次不保存。
    private func relocateMissingPackage(from url: URL) -> URL? {
        if let data = projectBookmark {
            var stale = false
            if let resolved = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting],
                                       relativeTo: nil, bookmarkDataIsStale: &stale),
               resolved.standardizedFileURL != url.standardizedFileURL,
               !resolved.path.contains("/.Trash/"),
               ProjectPackage.isIntact(resolved) {
                removeRecent(url)
                projectURL = resolved
                projectBookmark = try? resolved.bookmarkData()
                addRecent(resolved)
                return resolved
            }
        }
        guard hasUnsavedChanges, let p = project, let analysis, !vocalOriginal.isEmpty else { return nil }
        do {
            let vocal = AudioData(mono: vocalOriginal, sampleRate: p.sampleRate)
            _ = try ProjectPackage.create(at: url, project: p, vocal: vocal, backing: backing, sourceFile: nil)
            // 分析缓存按 440 Hz 保存；内存里的音符可能已按 A4 基准换算过，换回去再存
            var cached = analysis
            if abs(analysisA4 - 440) > 1e-9 {
                let delta = 12 * log2(analysisA4 / 440)
                for i in cached.notes.indices { cached.notes[i].detectedMidi += delta }
            }
            try? ProjectPackage.saveAnalysis(cached, to: url)
            projectBookmark = try? url.bookmarkData()
            addRecent(url)
            showNotice("工程文件夹“\(url.lastPathComponent)”不见了（可能被删除了）。为了不丢掉修改，已经在原来的位置重新保存了一份：\n\(url.path)")
            return url
        } catch {
            if !autosaveErrorShown {
                autosaveErrorShown = true
                errorMessage = "工程文件夹“\(url.lastPathComponent)”不见了（可能被移动或删除了），修改没能保存：\(Self.describe(error))\n"
                    + "可以先用“导出”把成品存下来。"
            }
            return nil
        }
    }

    func closeProject() {
        guard hasProject else { return }
        pause()
        if hasUnsavedChanges || autosaveTask != nil { saveProject() }
        tuneDebounce?.cancel()
        loudnessDebounce?.cancel()
        autosaveTask?.cancel()
        tuneDebouncePending = false
        loudnessDebouncePending = false
        loudnessPending = false
        loadToken += 1
        playback.unload()
        project = nil
        projectURL = nil
        analysis = nil
        timingMap = TimingMap()
        vocalOriginal = []
        vocalTuned = []
        appliedTuneInput = nil
        backing = nil
        vocalOverview = nil
        backingOverview = nil
        tunedOverview = nil
        correctedCurve = []
        selectedNoteIDs = []
        clearTimelineSelection()
        undoStack = []
        redoStack = []
        committed = nil
        resetEditGesture()
        projectBookmark = nil
        isRenderingTune = false
        isMeasuringLoudness = false
        hasUnsavedChanges = false
        showingExport = false
        abMode = .processed
        vocalMuted = false
        backingMuted = false
        transport.isPlaying = false
        transport.currentTime = 0
        transport.duration = 0
        transport.loopEnabled = false
    }

    func export(to url: URL, format: ExportFormat, content: ExportContent) {
        guard let project, analysis != nil else { return }
        pause()
        let token = loadToken
        runJob(title: "正在导出…", detail: content.displayName, progress: 0, cancellable: true) { [weak self] jobID in
            guard let self else { return }
            let sr = project.sampleRate
            let mix = self.mixSettings
            let backingAudio = content == .tunedDryVocal ? nil : self.backing
            // 修音还没算完就当场重算一次，保证导出的是最新结果
            var vocal = self.vocalTuned
            if self.tuneAppliedID != self.tuneRequestID || vocal.isEmpty, let analysis = self.analysis {
                self.setBusy(BusyState(title: "正在导出…", detail: "先把修音更新到最新", progress: nil, cancellable: true), job: jobID)
                let original = self.vocalOriginal
                let pitch = self.pitchSettings
                let edits = self.noteEdits
                vocal = await Self.offMain { VocalTuner.render(original, sampleRate: sr, analysis: analysis, settings: pitch, edits: edits, timing: project.timing) }
                try Task.checkCancellation()
            }
            self.setBusy(BusyState(title: "正在导出…", detail: "\(content.displayName) · \(format.displayName)", progress: 0,
                                   cancellable: true), job: jobID)
            let relay = self.progressRelay(job: jobID)
            let finalVocal = vocal
            // 剪辑过：只导出保留的片段，按时间顺序接起来（接缝交叉淡化，成品开头/结尾淡入淡出）
            let clips = project.clips
            let fadeDryEdges = TimelineEdit.removesAudio(clips, duration: Double(finalVocal.count) / max(sr, 1))
            let result = await Self.offMain { () -> RenderResult in
                let edited = TimelineEdit.apply(vocal: finalVocal, backing: backingAudio, clips: clips, sampleRate: sr)
                var v = edited.vocal
                // 修音干声不经过混音引擎（那里才有首尾淡入淡出）：剪过的开头/结尾可能正好在唱的中间，这里补上
                if content == .tunedDryVocal && fadeDryEdges { TimelineEdit.fadeEdges(&v) }
                return MixRenderer.render(vocal: v, backing: edited.backing, sampleRate: sr, settings: mix, content: content,
                                          progress: { relay.report($0 * 0.95) })
            }
            try Task.checkCancellation()
            self.setBusy(BusyState(title: "正在写入文件…", detail: url.lastPathComponent, progress: 0.97), job: jobID)
            let audio = result.audio
            // 写文件是原子的（先写临时文件再替换），这一步很快，不再允许取消
            try await Self.offMainThrowing { try AudioFileIO.write(audio, to: url, format: format) }
            guard self.loadToken == token else { return }
            self.exportResult = ExportResult(url: url, content: content, format: format,
                                             integratedLUFS: result.integratedLUFS, truePeakDb: result.truePeakDb,
                                             duration: audio.duration)
        }
    }

    func revealProjectInFinder() {
        guard let projectURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([projectURL])
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    var recentProjects: [URL] {
        recentPaths.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func addRecent(_ url: URL) {
        guard recordsRecentProjects else { return }
        let path = url.standardizedFileURL.path
        var list = recentPaths.filter { $0 != path && FileManager.default.fileExists(atPath: $0) }
        list.insert(path, at: 0)
        recentPaths = Array(list.prefix(10))
        UserDefaults.standard.set(recentPaths, forKey: Self.recentKey)
    }

    func removeRecent(_ url: URL) {
        let path = url.standardizedFileURL.path
        guard recentPaths.contains(path) else { return }
        recentPaths.removeAll { $0 == path }
        if recordsRecentProjects { UserDefaults.standard.set(recentPaths, forKey: Self.recentKey) }
    }

    /// 新工程的保存目录
    var projectsDirectory: URL {
        projectsDirectoryOverride ?? ProjectPackage.defaultLocation(forName: "x").deletingLastPathComponent()
    }

    /// 新工程的位置（文件名里不能用的字符换掉，重名自动加序号）
    private func newProjectLocation(name: String) -> URL {
        ProjectPackage.uniqueLocation(in: projectsDirectory, name: name)
    }

    /// 退出前调用：停止播放并保存
    func prepareForQuit() {
        singing?.shutdown()
        pause()
        // 停掉后台任务：取消会立刻结束分离子进程（否则退出后 Python 还会在后台跑好几分钟）
        jobTask?.cancel()
        // 导入还没完成就退出：删掉半成品工程包
        discardImportingPackage()
        if hasUnsavedChanges || autosaveTask != nil { saveProject() }
    }

    // MARK: 时间轴剪辑（拆分 / 删除片段，非破坏，见 TimelineEdit）

    /// 录音总长（秒，剪辑前）
    var recordingDuration: Double { transport.duration }
    /// 当前的片段（没剪辑时是一个整段）
    var timelineClips: [TimelineClip] { TimelineEdit.clips(project?.clips, duration: recordingDuration) }
    /// 删掉的部分（片段之间的空隙、裁掉的开头和结尾）
    var timelineGaps: [TimelineClip] { TimelineEdit.gaps(project?.clips, duration: recordingDuration) }
    /// 是否剪辑过（拆分过或删过东西）
    var isTimelineEdited: Bool { project?.clips != nil }
    /// 是否删掉了录音的一部分（只拆分、没删东西时为 false）
    var timelineRemovesAudio: Bool { !timelineGaps.isEmpty }
    /// 成品时长（保留的片段加起来）
    var keptDuration: Double { TimelineEdit.keptDuration(project?.clips, duration: recordingDuration) }
    /// 成品在原始录音里的开头 / 结尾
    var keptStart: Double { timelineClips.first?.start ?? 0 }
    var keptEnd: Double { timelineClips.last?.end ?? recordingDuration }
    /// 播放头在哪个片段里（nil = 在删掉的部分里）
    var clipIndexAtPlayhead: Int? {
        TimelineEdit.clipIndex(at: transport.currentTime, clips: project?.clips, duration: recordingDuration)
    }
    /// 能不能在播放头处拆分（离片段两头都至少 0.1 秒）
    var canSplitAtPlayhead: Bool {
        hasProject && TimelineEdit.canSplit(project?.clips, at: transport.currentTime, duration: recordingDuration)
    }
    /// 选中的片段能不能删（至少要留一个）
    var canDeleteSelectedClips: Bool {
        !selectedClipIndices.isEmpty && selectedClipIndices.count < timelineClips.count
    }

    /// 改剪辑（统一入口：整理、记录撤销、更新播放、自动保存）
    private func setClips(_ clips: [TimelineClip]?, coalesce: Bool) {
        guard project != nil else { return }
        let new = TimelineEdit.normalized(clips, duration: recordingDuration)
        guard new != project!.clips else { return }
        project!.clips = new
        afterEdit(pitch: false, mix: false, timeline: true, coalesce: coalesce)
    }

    /// 在 t（默认播放头）处把所在片段一分为二。成功时选中后一半（方便接着按 Delete 删掉）
    @discardableResult
    func splitClip(at time: Double? = nil) -> Bool {
        let t = time ?? transport.currentTime
        guard hasProject, let new = TimelineEdit.splitting(project?.clips, at: t, duration: recordingDuration) else { return false }
        setClips(new, coalesce: false)
        if let i = timelineClips.firstIndex(where: { abs($0.start - t) < 1e-9 }) { selectClip(i) }
        return true
    }

    /// 删掉选中的片段（删掉的部分变成空隙，播放时跳过、导出时不要，随时可以恢复）
    func deleteSelectedClips() {
        deleteClips(selectedClipIndices)
    }

    func deleteClips(_ indices: Set<Int>) {
        guard hasProject, !indices.isEmpty else { return }
        guard let new = TimelineEdit.deleting(project?.clips, indices: indices, duration: recordingDuration) else {
            if indices.count >= timelineClips.count {
                showNotice("至少要留一个片段。想换成别的片段，可以先选中要保留的那段，再点“只留选中”。")
            }
            return
        }
        let playheadClip = clipIndexAtPlayhead
        setClips(new, coalesce: false)
        clearTimelineSelection()
        // 播放头所在的片段被删了：停着的时候移到下一段开头（播放中由播放引擎自己跳过）
        if let i = playheadClip, indices.contains(i), !transport.isPlaying {
            let t = transport.currentTime
            if let next = timelineClips.first(where: { $0.start >= t }) { seek(to: next.start) } else { seek(to: keptEnd) }
        }
    }

    /// 只保留选中的片段（例如只发布其中一段），其余的都删掉
    func keepOnlySelectedClips() {
        keepOnlyClips(selectedClipIndices)
    }

    func keepOnlyClips(_ indices: Set<Int>) {
        guard hasProject, let new = TimelineEdit.keepingOnly(project?.clips, indices: indices, duration: recordingDuration) else { return }
        setClips(new, coalesce: false)
        clearTimelineSelection()
        if !transport.isPlaying, let first = new.first { seek(to: first.start) }
    }

    /// 恢复 t 所在的那段删掉的部分
    func restoreGap(at t: Double) {
        guard hasProject, let new = TimelineEdit.restoringGap(project?.clips, at: t, duration: recordingDuration) else { return }
        setClips(new, coalesce: false)
        clearTimelineSelection()
    }

    /// 恢复整段（取消所有拆分和删除）
    func restoreAllClips() {
        guard hasProject, project?.clips != nil else { return }
        setClips(nil, coalesce: false)
        clearTimelineSelection()
    }

    /// 拖动片段的开头/结尾（拖动期间请包在 beginEditGesture / endEditGesture 里，一次拖动 = 一步撤销）
    func setClipBounds(_ index: Int, start: Double? = nil, end: Double? = nil) {
        guard hasProject, let new = TimelineEdit.settingBounds(project?.clips, index: index, start: start, end: end,
                                                               duration: recordingDuration) else { return }
        setClips(new, coalesce: true)
    }

    /// 选中片段（extend = ⇧/⌘ 加选或取消）
    func selectClip(_ index: Int, extend: Bool = false) {
        guard timelineClips.indices.contains(index) else { return }
        selectedGapTime = nil
        if extend {
            if selectedClipIndices.contains(index) { selectedClipIndices.remove(index) } else { selectedClipIndices.insert(index) }
        } else {
            selectedClipIndices = [index]
        }
        if !selectedNoteIDs.isEmpty { selectedNoteIDs = [] }
    }

    /// 选中 t 所在的删掉的部分（剪辑条上会出现“恢复这段”）
    func selectGap(at t: Double) {
        guard timelineGaps.contains(where: { t >= $0.start && t <= $0.end }) else { return }
        selectedClipIndices = []
        selectedGapTime = t
        if !selectedNoteIDs.isEmpty { selectedNoteIDs = [] }
    }

    /// 选中的删掉的部分
    var selectedGap: TimelineClip? {
        guard let t = selectedGapTime else { return nil }
        return timelineGaps.first { t >= $0.start && t <= $0.end }
    }

    func clearTimelineSelection() {
        if !selectedClipIndices.isEmpty { selectedClipIndices = [] }
        if selectedGapTime != nil { selectedGapTime = nil }
    }

    /// 把剪辑交给播放引擎（播放、循环都只走保留的片段）
    private func applyTimelineToEngine() {
        guard let project, !vocalOriginal.isEmpty else { return }
        let segs = TimelineEdit.segments(project.clips, sampleRate: project.sampleRate, frameCount: vocalOriginal.count)
        playback.setSegments(segs)
        // 选中的片段编号可能已经不存在
        let count = timelineClips.count
        if selectedClipIndices.contains(where: { $0 >= count }) { selectedClipIndices = selectedClipIndices.filter { $0 < count } }
    }

    // MARK: 播放
    func togglePlay() {
        if transport.isPlaying { pause() } else { play() }
    }
    func play() {
        guard hasProject, playback.isLoaded else { return }
        // 已经在成品结尾（最后一个保留片段的末尾）：从成品开头重新放
        if transport.currentTime >= keptEnd - 0.05 { seek(to: keptStart) }
        if transport.loopEnabled, transport.loopEnd - transport.loopStart >= 0.1,
           transport.currentTime < transport.loopStart || transport.currentTime >= transport.loopEnd {
            seek(to: transport.loopStart)
        }
        syncLoopToEngine()
        do {
            try playback.play()
        } catch {
            errorMessage = Self.describe(error)
            return
        }
        transport.isPlaying = true
        startTransportTimer()
    }
    func pause() {
        guard transport.isPlaying || playback.isPlaying else { return }
        playback.pause()
        transport.isPlaying = false
        stopTransportTimer()
        transport.currentTime = playback.currentTime
    }
    func stop() {
        pause()
        seekToStart()
    }
    /// 回到开头（Home）：剪辑过时是第一个保留片段的开头
    func seekToStart() {
        seek(to: keptStart)
    }
    func seek(to time: Double) {
        guard hasProject else { return }
        let t = max(0, min(time.isFinite ? time : 0, transport.duration))
        playback.seek(toTime: t)
        transport.currentTime = t
    }
    func setLoop(start: Double, end: Double) {
        guard start.isFinite, end.isFinite else { return }
        // 两头都夹到 0…时长（拖到界外时也不会把超大的秒数交给播放引擎换成样本号）
        let a = min(max(0, min(start, end)), transport.duration)
        let b = max(0, min(transport.duration, max(start, end)))
        transport.loopStart = a
        transport.loopEnd = b
        transport.loopEnabled = b - a >= 0.1
        syncLoopToEngine()
    }
    /// 开关循环；没有有效循环区时用当前可视范围
    func setLoopEnabled(_ on: Bool) {
        if on && transport.loopEnd - transport.loopStart < 0.1 {
            let a = min(max(0, visibleStart), transport.duration)
            let b = max(0, min(transport.duration, visibleStart + visibleDuration))
            transport.loopStart = a
            transport.loopEnd = b
        }
        transport.loopEnabled = on && transport.loopEnd - transport.loopStart >= 0.1
        syncLoopToEngine()
    }
    func toggleLoop() { setLoopEnabled(!transport.loopEnabled) }
    func setABMode(_ mode: ABMode) { abMode = mode }
    func toggleAB() { abMode = abMode == .processed ? .original : .processed }
    func setMonitor(vocalMuted: Bool, backingMuted: Bool) {
        self.vocalMuted = vocalMuted
        self.backingMuted = backingMuted
        applyMonitorToEngine()
    }

    private func applyABToEngine() {
        playback.setBypass(original: abMode == .original, gainDb: bypassGainDb)
    }

    private func applyMonitorToEngine() {
        playback.setMonitor(vocalMuted: vocalMuted, backingMuted: backingMuted)
    }

    private func syncLoopToEngine() {
        playback.setLoop(enabled: transport.loopEnabled, start: transport.loopStart, end: transport.loopEnd)
    }

    private func startTransportTimer() {
        guard transportTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.transportTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        transportTimer = t
    }

    private func stopTransportTimer() {
        transportTimer?.invalidate()
        transportTimer = nil
    }

    private func transportTick() {
        let r = playback.poll()
        // 编辑器/概览可能直接改了 transport 的循环区，这里同步给引擎（值没变时不做事）
        syncLoopToEngine()
        if r.reachedEnd {
            playback.pause()
            transport.isPlaying = false
            stopTransportTimer()
            transport.currentTime = keptEnd
            return
        }
        if abs(transport.currentTime - r.time) > 1e-4 { transport.currentTime = r.time }
    }

    // MARK: 撤销
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    func undo() {
        guard let current = currentSnapshot, let prev = undoStack.popLast() else { return }
        resetEditGesture()
        redoStack.append(current)
        restore(prev, from: current)
    }
    func redo() {
        guard let current = currentSnapshot, let next = redoStack.popLast() else { return }
        resetEditGesture()
        undoStack.append(current)
        restore(next, from: current)
    }

    private var currentSnapshot: EditSnapshot? {
        guard let p = project else { return nil }
        return EditSnapshot(pitch: p.pitch, noteEdits: p.noteEdits, mix: p.mix, presetID: p.presetID,
                            toneMatchEnabled: p.toneMatch?.enabled, clips: p.clips, timing: p.timing)
    }

    // MARK: 手势分组（一次拖动 = 一步撤销）
    @ObservationIgnored private var gestureDepth = 0
    @ObservationIgnored private var gestureHasRecorded = false
    @ObservationIgnored private var lastGestureActivity = Date.distantPast
    /// 手势里超过这么久没有任何动作，就当它已经结束（防止视图在拖动中途消失、没调 endEditGesture，
    /// 导致以后所有修改都被并进同一步撤销）
    static var staleGestureSeconds = 10.0

    /// 拖动/连续操作开始时调用（可嵌套）；在 endEditGesture 之前的所有修改合并成一步撤销
    func beginEditGesture() {
        if gestureDepth > 0 && Date().timeIntervalSince(lastGestureActivity) > Self.staleGestureSeconds { resetEditGesture() }
        gestureDepth += 1
        if gestureDepth == 1 { gestureHasRecorded = false }
        lastGestureActivity = Date()
    }

    func endEditGesture() {
        guard gestureDepth > 0 else { return }
        gestureDepth -= 1
        if gestureDepth == 0 { lastEditTime = .distantPast }
    }

    /// 是否在一次拖动/连续操作中（调试和测试用）
    var isInEditGesture: Bool { gestureDepth > 0 }

    private func resetEditGesture() {
        gestureDepth = 0
        gestureHasRecorded = false
    }

    /// 记录一次修改：0.6 秒内的连续修改合并为一步；手势（begin/endEditGesture）内的修改合并为一步
    private func recordChange(coalesce: Bool) {
        guard let current = currentSnapshot else { return }
        guard let before = committed else { committed = current; return }
        guard before != current else { return }
        let now = Date()
        if gestureDepth > 0 && now.timeIntervalSince(lastGestureActivity) > Self.staleGestureSeconds { resetEditGesture() }
        var merge = coalesce && now.timeIntervalSince(lastEditTime) < Self.undoCoalesceSeconds && !undoStack.isEmpty
        if gestureDepth > 0 {
            merge = gestureHasRecorded && !undoStack.isEmpty
            gestureHasRecorded = true
            lastGestureActivity = now
        }
        if !merge {
            undoStack.append(before)
            if undoStack.count > Self.maxUndoSteps { undoStack.removeFirst(undoStack.count - Self.maxUndoSteps) }
        }
        redoStack.removeAll()
        lastEditTime = coalesce ? now : .distantPast
        committed = current
    }

    private func restore(_ snap: EditSnapshot, from current: EditSnapshot) {
        guard project != nil else { return }
        project!.pitch = snap.pitch
        project!.noteEdits = snap.noteEdits
        project!.timing = snap.timing
        project!.mix = snap.mix
        project!.presetID = snap.presetID
        if let tm = snap.toneMatchEnabled, project!.toneMatch != nil { project!.toneMatch!.enabled = tm }
        project!.clips = snap.clips
        committed = snap
        lastEditTime = .distantPast
        // 选中的音符可能已不存在，保留无妨；片段编号可能变了，取消选择
        if snap.clips != current.clips { clearTimelineSelection() }
        afterEdit(pitch: snap.pitch != current.pitch || snap.noteEdits != current.noteEdits || snap.timing != current.timing,
                  mix: snap.mix != current.mix, timeline: snap.clips != current.clips, recordUndo: false)
    }

    // MARK: 其他
    func autoDetectKey() {
        guard let analysis else { return }
        var key = KeyDetector.detect(notes: analysis.notes, track: analysis.track)
        if key == .chromatic && analysis.detectedKey != .chromatic { key = analysis.detectedKey }
        var p = pitchSettings
        p.key = key
        pitchSettings = p
    }
    func autoSetInputLevels() {
        guard busy == nil, let analysis, let current = project else { return }
        var mix = current.mix
        mix.vocal.inputTrimDb = Project.autoInputTrimDb(activeRMSDb: analysis.activeRMSDb)
        guard let backing else {
            mixSettings = mix
            return
        }
        let voice = vocalOriginal
        runJob(title: "正在平衡人声与伴奏…", detail: "对比演唱段的两轨响度") { [weak self, mix] _ in
            let trim = await Self.offMain {
                VocalBalance.backingTrimDb(vocal: voice, backing: backing, analysis: analysis, settings: mix)
            }
            try Task.checkCancellation()
            guard let self, self.project?.mix == current.mix else { return }
            guard let trim else {
                self.showNotice("没有找到能同时听到歌声和伴奏的片段，已保留原来的音量。")
                return
            }
            var next = mix
            next.backing.inputTrimDb = trim
            guard next != current.mix else { return }
            self.project?.mix = next
            self.afterEdit(pitch: false, mix: true, coalesce: false)
        }
    }

    /// 输入电平：让歌唱段的平均电平约为 -20 dBFS（与导入时 Project.applyAutoSettings 用同一条规则）
    static func autoTrim(activeRMSDb: Double) -> Double {
        Project.autoInputTrimDb(activeRMSDb: activeRMSDb)
    }

    // MARK: 修音后台渲染（防抖 150 ms，只采用最新一次结果）

    private func scheduleTuneRender(delay: Double = 0.15) {
        guard analysis != nil, project != nil else { return }
        tuneRequestID += 1
        isRenderingTune = true
        tuneDebounce?.cancel()
        tuneDebouncePending = true
        tuneDebounce = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
            guard !Task.isCancelled, let self else { return }
            self.tuneDebouncePending = false
            self.startTuneRenderIfIdle()
        }
    }

    private func startTuneRenderIfIdle() {
        guard !tuneInFlight, let analysis, let project else { return }
        let id = tuneRequestID
        let token = loadToken
        tuneInFlight = true
        let samples = vocalOriginal
        let sr = project.sampleRate
        let settings = project.pitch
        let edits = project.noteEdits
        Task { @MainActor [weak self] in
            let out = await Self.offMain { () -> (tuned: [Float], overview: WaveformOverview, store: SampleStore) in
                var t = VocalTuner.render(samples, sampleRate: sr, analysis: analysis, settings: settings, edits: edits, timing: project.timing)
                if t.count != samples.count {
                    t = t.count > samples.count ? Array(t.prefix(samples.count)) : t + [Float](repeating: 0, count: samples.count - t.count)
                }
                return (t, WaveformOverview(samples: t, sampleRate: sr), SampleStore(t))
            }
            guard let self else { return }
            self.tuneInFlight = false
            guard self.loadToken == token else {
                // 工程已经换了：新工程如果有排队的修音请求，现在开始算
                if self.isRenderingTune && !self.tuneDebouncePending { self.startTuneRenderIfIdle() }
                return
            }
            if id == self.tuneRequestID {
                self.vocalTuned = out.tuned
                self.tunedOverview = out.overview
                self.playback.replaceTuned(out.store)
                self.tuneAppliedID = id
                self.appliedTuneInput = TuneRenderInput(pitch: settings, edits: edits, timing: project.timing)
                self.isRenderingTune = false
            } else if !self.tuneDebouncePending {
                self.startTuneRenderIfIdle()
            }
        }
    }

    /// 修音是否已经是最新（没有排队或正在算的渲染）
    var isTuneUpToDate: Bool { tuneAppliedID == tuneRequestID && !tuneInFlight }

    /// 一次修音渲染的输入（修音设置 + 逐音修改）。vocalTuned 是按哪一组输入算出来的，记在 appliedTuneInput 里，
    /// 测试/自检用它确认连续快速修改之后最终采用的是最后一次修改的结果
    struct TuneRenderInput: Equatable {
        var pitch: PitchCorrectionSettings
        var edits: [Int: NoteEdit]
        var timing: TimingSettings? = nil
    }
    /// 当前 vocalTuned 对应的渲染输入（没有工程时为 nil）
    @ObservationIgnored private(set) var appliedTuneInput: TuneRenderInput?
    /// 已采用的 / 最新请求的修音渲染编号（测试用：采用的编号只增不减，最后等于请求的编号）
    var tuneAppliedRequestID: Int { tuneAppliedID }
    var tuneLatestRequestID: Int { tuneRequestID }
    /// 后台是否正有一次修音渲染在算（测试用）
    var isTuneRenderInFlight: Bool { tuneInFlight }

    // MARK: 响度补偿（防抖 1 s，后台测量）

    private func scheduleLoudnessUpdate(delay: Double) {
        guard hasProject else { return }
        loudnessDebounce?.cancel()
        loudnessDebouncePending = true
        isMeasuringLoudness = true
        let token = loadToken
        loudnessDebounce = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
            guard !Task.isCancelled, let self else { return }
            self.loudnessDebouncePending = false
            self.runLoudnessMeasurement(token: token)
        }
    }

    private func runLoudnessMeasurement(token: Int) {
        guard loadToken == token, let project else { return }
        if loudnessInFlight { loudnessPending = true; return }
        loudnessInFlight = true
        loudnessPending = false
        let tuned = vocalTuned.isEmpty ? vocalOriginal : vocalTuned
        let original = vocalOriginal
        let backingAudio = backing
        let sr = project.sampleRate
        let mix = project.mix
        let clips = project.clips
        Task { @MainActor [weak self] in
            let r = await Self.offMain { () -> (makeup: Double, bypass: Double) in
                // 按剪辑后的成品测（和导出一致）
                let edited = TimelineEdit.apply(vocal: tuned, backing: backingAudio, clips: clips, sampleRate: sr)
                let editedOriginal = TimelineEdit.apply(vocal: original, backing: nil, clips: clips, sampleRate: sr).vocal
                let makeup = MixRenderer.makeupGainDb(vocal: edited.vocal, backing: edited.backing, sampleRate: sr, settings: mix)
                let target = mix.master.normalize
                    ? mix.master.targetLUFS
                    : MixRenderer.measurePreMasterLUFS(vocal: edited.vocal, backing: edited.backing, sampleRate: sr, settings: mix)
                let bypass = MixRenderer.bypassGainDb(vocal: editedOriginal, backing: edited.backing, sampleRate: sr, settings: mix,
                                                      targetLUFS: target)
                return (makeup.isFinite ? makeup : 0, bypass.isFinite ? bypass : 0)
            }
            guard let self else { return }
            self.loudnessInFlight = false
            guard self.loadToken == token else {
                // 工程已经换了：新工程排队的测量现在开始
                if self.loudnessPending { self.runLoudnessMeasurement(token: self.loadToken) }
                return
            }
            self.makeupGainDb = r.makeup
            self.bypassGainDb = r.bypass
            self.playback.setMakeupGainDb(r.makeup)
            self.applyABToEngine()
            if self.loudnessPending {
                self.runLoudnessMeasurement(token: token)
            } else if !self.loudnessDebouncePending {
                self.isMeasuringLoudness = false
            }
        }
    }

    // MARK: 自动保存（防抖 2 s）

    private func markDirty() {
        hasUnsavedChanges = true
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.saveProject()
        }
    }

    // MARK: 后台任务

    /// 运行一个带进度面板的后台任务（同一时间只有一个）。body 收到任务编号，用来更新进度。
    private func runJob(title: String, detail: String = "", progress: Double? = nil, cancellable: Bool = false,
                        _ body: @escaping @MainActor (Int) async throws -> Void) {
        jobTask?.cancel()
        jobID += 1
        let id = jobID
        busy = BusyState(title: title, detail: detail, progress: progress, cancellable: cancellable)
        jobTask = Task { @MainActor [weak self] in
            do {
                try await body(id)
            } catch is CancellationError {
            } catch SeparationError.cancelled {
            } catch {
                if self?.jobID == id { self?.errorMessage = Self.describe(error) }
            }
            if let self, self.jobID == id {
                self.busy = nil
                self.jobTask = nil
            }
        }
    }

    /// 取消当前后台任务（进度面板上的“取消”）
    func cancelBusy() {
        guard busy?.cancellable == true || jobTask != nil else { busy = nil; return }
        jobTask?.cancel()
        jobTask = nil
        jobID += 1
        busy = nil
    }

    private func setBusy(_ b: BusyState, job: Int) {
        guard job == jobID, !Task.isCancelled else { return }
        busy = b
    }

    private func progressRelay(job: Int) -> ProgressRelay {
        ProgressRelay { [weak self] p in
            guard let self, self.jobID == job, self.busy != nil else { return }
            self.busy?.progress = min(max(p, 0), 1)
        }
    }

    nonisolated static func offMain<T>(_ work: @escaping @Sendable () -> T) async -> T {
        let box = await Task.detached(priority: .userInitiated) { UncheckedBox(work()) }.value
        return box.value
    }

    nonisolated static func offMainThrowing<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let box = try await Task.detached(priority: .userInitiated) { UncheckedBox(try work()) }.value
        return box.value
    }

    // MARK: 文件类型

    static let projectContentType = UTType(filenameExtension: ProjectPackage.fileExtension, conformingTo: .package) ?? .package
    static var audioContentTypes: [UTType] {
        var types: [UTType] = [.audio]
        for ext in AudioFileIO.readableExtensions {
            if let t = UTType(filenameExtension: ext), !types.contains(t) { types.append(t) }
        }
        return types
    }

    static func isProjectURL(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == ProjectPackage.fileExtension
    }

    static func isAudioURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if AudioFileIO.readableExtensions.contains(ext) { return true }
        if let t = UTType(filenameExtension: ext), t.conforms(to: .audio) || t.conforms(to: .audiovisualContent) { return true }
        return false
    }

    static func projectName(from url: URL) -> String {
        let n = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespaces)
        let cleaned = n.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return cleaned.isEmpty ? "未命名" : cleaned
    }

    static func chooseAudioFile(title: String, message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = "选择"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = audioContentTypes
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func describe(_ error: Error) -> String {
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        let ns = error as NSError
        return ns.localizedDescription
    }
}

/// 把不 Sendable 的结果从后台任务里带出来（调用方保证只有一方使用）
struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// 后台进度 → 主线程：变化不到 0.5% 不上报，避免刷爆主线程
final class ProgressRelay: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: -1.0)
    private let handler: @MainActor @Sendable (Double) -> Void

    init(_ handler: @escaping @MainActor @Sendable (Double) -> Void) {
        self.handler = handler
    }

    func report(_ p: Double) {
        guard p.isFinite else { return }
        let post = lock.withLock { last -> Bool in
            if abs(p - last) < 0.005 && p < 1 { return false }
            last = p
            return true
        }
        guard post else { return }
        let h = handler
        DispatchQueue.main.async {
            MainActor.assumeIsolated { h(p) }
        }
    }
}

// MARK: 人声节奏
extension AppState {
    enum TimingHandle { case move, start, end }

    var timing: TimingSettings { project?.timing ?? TimingSettings() }

    func updateTiming(coalesce: Bool = false, _ change: (inout TimingSettings) -> Void) {
        guard project != nil else { return }
        var next = timing
        change(&next)
        guard next != timing, next.strength.isFinite else { return }
        next.strength = min(1, max(0, next.strength))
        project?.timing = next
        afterEdit(pitch: true, mix: false, coalesce: coalesce)
    }

    func noteTime(_ note: Note) -> TimingEdit {
        let hop = analysis?.track.frameDuration ?? 0
        return TimingEdit(start: timingMap.target(Double(note.startFrame) * hop),
                          end: timingMap.target(min(recordingDuration, Double(note.endFrame) * hop)))
    }

    func selectedTimes() -> [Int: TimingEdit] {
        var positions = [Int: TimingEdit]()
        for n in analysis?.notes ?? [] where selectedNoteIDs.contains(n.id) { positions[n.id] = noteTime(n) }
        return positions
    }

    func adjustTiming(_ initial: [Int: TimingEdit], by seconds: Double, handle: TimingHandle, coalesce: Bool = false) {
        guard !initial.isEmpty, seconds.isFinite, recordingDuration > 0 else { return }
        var lower = -recordingDuration, upper = recordingDuration
        for pos in initial.values {
            let room = max(0, pos.end - pos.start - 0.035)
            lower = max(lower, handle == .end ? -room : -pos.start)
            upper = min(upper, handle == .start ? room : recordingDuration - pos.end)
        }
        let delta = min(upper, max(lower, seconds))
        updateTiming(coalesce: coalesce) { next in
            next.enabled = true
            for (id, original) in initial {
                var edit = original
                if handle != .end { edit.start += delta }
                if handle != .start { edit.end += delta }
                next.manual[id] = edit
            }
        }
    }

    func resetTiming(selectedOnly: Bool) {
        updateTiming { next in
            if selectedOnly { for id in selectedNoteIDs { next.manual.removeValue(forKey: id) } }
            else { next.manual.removeAll() }
        }
    }

    func useTimingGuide(_ guide: TimingGuide) {
        guard let analysis else { return }
        var updated = timing
        updated.align(analysis, to: guide)
        guard !updated.matches.isEmpty else {
            showNotice("没有匹配到可靠的音符，请检查前奏和版本。")
            return
        }
        updateTiming { $0 = updated }
    }

    func chooseTimingGuide(separate: Bool) {
        guard let file = Self.chooseAudioFile(title: separate ? "选择同版原曲" : "选择参考人声",
            message: "请选择和伴奏从同一时间开始的版本。参考只用于分析，不会混入成品。") else { return }
        importTimingGuide(file, separate: separate)
    }

    func importTimingGuide(_ url: URL, separate: Bool) {
        guard analysis != nil, busy == nil else { return }
        let token = loadToken
        runJob(title: separate ? "正在分离参考人声…" : "正在分析参考人声…",
               detail: url.lastPathComponent, cancellable: true) { [weak self] job in
            guard let self else { return }
            var voice = try await Self.offMainThrowing { try StudioAudio.load(url) }
            try Task.checkCancellation()
            if separate {
                guard let runtime = await Self.offMain({ SeparationEngine.locateRuntime() }) else {
                    throw SeparationError.runtimeNotFound
                }
                let relay = self.progressRelay(job: job)
                voice = try await SeparationEngine.separate(voice, runtime: runtime, quality: .best) { relay.report($0) }.vocals
            }
            try Task.checkCancellation()
            self.setBusy(BusyState(title: "正在匹配音符与时长…", detail: "保留手动调整的音符", cancellable: true), job: job)
            let guide = await Self.offMain { [voice] in
                TimingReference.analyze(voice, name: url.deletingPathExtension().lastPathComponent)
            }
            try Task.checkCancellation()
            guard self.loadToken == token else { return }
            self.useTimingGuide(guide)
        }
    }
}
