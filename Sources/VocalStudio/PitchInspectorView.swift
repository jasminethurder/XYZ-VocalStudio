import SwiftUI
import VocalPitch

// 【E 负责】检查器“修音”页：全局修音参数 + 选中音符的单独调整。

struct PitchInspectorView: View {
    @Bindable var state: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                TimingInspector(state: state)
                tuningSection
                breathSection
                if !state.selectedNoteIDs.isEmpty, state.analysis != nil {
                    PitchInspectorSelection(state: state)
                }
                tipsSection
            }
            .padding(12)
            .disabled(!state.hasProject)
        }
        .scrollIndicators(.automatic)
    }

    // MARK: 修音

    private var tuningSection: some View {
        SectionBox(title: "音准修正", systemImage: "tuningfork", isOn: $state.pitchSettings.enabled,
                   help: "自动把唱偏的音往准的音拉。关掉就是原来的音准。") {
            if let summary = noteSummary { HintText(summary).padding(.bottom, 2) }
            keyRow
            detectedKeyRow
            PitchInspectorRow(title: "风格") {
                AccentSegmentedControl(selection: $state.pitchSettings.style,
                                       items: TuneStyle.allCases.map { .init(value: $0, title: $0.displayName) },
                                       size: .small, fillsWidth: true)
            }
            HintText(state.pitchSettings.style == .natural
                     ? "自然：只把音往准里拉，保留滑音和颤音，听不出修过。"
                     : "电音：每个音直接贴死在准的音上，有明显的“电音”味。")
            Divider().padding(.vertical, 3)

            if state.pitchSettings.style == .natural {
                PercentSlider(title: "音准居中", value: $state.pitchSettings.centerAmount, defaultValue: 0.5,
                              help: "每个音的平均音高往准的音拉多少")
                HintText("把每个音的平均音高往准的音拉多少。50% 左右最自然，100% 完全对准")
                PercentSlider(title: "音高稳定", value: $state.pitchSettings.driftAmount, defaultValue: 0.15,
                              help: "拉平音内慢慢跑偏的部分")
                HintText("拉平一个音里慢慢跑偏的部分，不影响颤音")
                PercentSlider(title: "颤音保留", value: $state.pitchSettings.vibratoAmount, range: 0...1.5, defaultValue: 1,
                              help: "100% 保持原样")
                HintText("100% 保持原样；调小颤音更收敛，调大更明显")
                ParamSlider(title: "保留起音", value: $state.pitchSettings.preserveAttackMs, range: 0...200, unit: "ms",
                            decimals: 0, defaultValue: 50, help: "每个音开头这段不做稳定修正")
                HintText("每个音开头这一小段不拉平，保住起音和滑进来的感觉")
            } else {
                ParamSlider(title: "贴合速度", value: $state.pitchSettings.hardRetuneMs, range: 0...100, unit: "ms",
                            decimals: 0, defaultValue: 15, help: "贴到目标音所用的时间")
                HintText("越小贴得越快、电音味越重；20 ms 以上会柔和一些")
            }
            ParamSlider(title: "过渡平滑", value: $state.pitchSettings.transitionMs, range: 10...300, unit: "ms",
                        decimals: 0, defaultValue: 60, help: "音与音之间修正量的过渡时间")
            HintText("音和音之间的过渡时间，越大越自然，越小越干脆")
            ParamSlider(title: "A4 基准", value: $state.pitchSettings.referenceA4, range: 430...450, unit: "Hz",
                        decimals: 1, defaultValue: 440, help: "标准音 A4 的频率")
            HintText("标准音高，一般不用动。伴奏不是按 440 Hz 调音时才需要改")
        }
    }

    private var noteSummary: String? {
        guard let a = state.analysis, !a.notes.isEmpty else { return nil }
        let edits = state.noteEdits
        let manual = edits.values.filter { $0.targetMidi != nil }.count
        let bypass = edits.values.filter { $0.bypass }.count
        var s = "共 \(a.notes.count) 个音"
        if manual > 0 { s += " · 手动改过 \(manual) 个" }
        if bypass > 0 { s += " · 不修 \(bypass) 个" }
        return s
    }

    private var keyRow: some View {
        PitchInspectorRow(title: "调性") {
            HStack(spacing: 6) {
                Picker("", selection: tonicBinding) {
                    ForEach(0..<12, id: \.self) { Text(PitchMath.pitchClassName($0)).tag($0) }
                }
                .labelsHidden()
                .frame(width: 66)
                .disabled(state.pitchSettings.key.scale == .chromatic)
                Picker("", selection: scaleBinding) {
                    Text("大调").tag(ScaleKind.major)
                    Text("小调").tag(ScaleKind.minor)
                    Text("半音阶（不限调）").tag(ScaleKind.chromatic)
                }
                .labelsHidden()
            }
            .controlSize(.small)
        }
        .help("修音时把每个音对到这个调里最近的音。半音阶 = 对到最近的任意半音")
    }

    private var detectedKeyRow: some View {
        HStack(spacing: 6) {
            Spacer().frame(width: 76 + 8)
            if let k = state.analysis?.detectedKey {
                Text("识别结果：\(k.displayName)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                if k != state.pitchSettings.key {
                    Button("用这个") { state.pitchSettings.key = k }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                }
            } else {
                Text("还没有识别结果").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button("重新识别") { state.autoDetectKey() }
                .controlSize(.small)
                .disabled(state.analysis == nil)
                .help("根据整首歌唱的音重新判断是什么调")
        }
    }

    private var tonicBinding: Binding<Int> {
        Binding(get: { state.pitchSettings.key.tonic },
                set: { state.pitchSettings.key = MusicalKey(tonic: $0, scale: state.pitchSettings.key.scale) })
    }

    private var scaleBinding: Binding<ScaleKind> {
        Binding(get: { state.pitchSettings.key.scale },
                set: { state.pitchSettings.key = MusicalKey(tonic: state.pitchSettings.key.tonic, scale: $0) })
    }

    // MARK: 气息

    private var breathSection: some View {
        SectionBox(title: "气息", systemImage: "wind", help: "两句之间的吸气声") {
            ParamSlider(title: "换气减弱", value: $state.pitchSettings.breathReductionDb, range: 0...18, unit: "dB",
                        decimals: 1, defaultValue: 3, help: "把换气声压低多少")
            HintText("把两句之间的吸气声压低多少。4–8 dB 比较自然，超过 12 dB 听起来会像被剪掉")
        }
    }

    // MARK: 使用提示

    private var tipsSection: some View {
        SectionBox(title: "怎么修", systemImage: "lightbulb") {
            VStack(alignment: .leading, spacing: 5) {
                PitchInspectorTip(icon: "cursorarrow.click", text: "单击方块选中一个音；按住 ⇧ 加选；在空白处拖一个框选一片。")
                PitchInspectorTip(icon: "arrow.up.and.down", text: "上下拖动方块改音高，自动对齐到半音；按住 ⌥ 拖可以细调。")
                PitchInspectorTip(icon: "arrow.left.and.right", text: "左右拖动音块调节奏，拖边缘改音长。音块太窄时先放大。绿色虚线是参考人声。")
                PitchInspectorTip(icon: "keyboard", text: "↑/↓ 升降半音（⌥ 每次 10 音分），←/→ 换到前后一个音，Delete 或双击恢复自动，⌘A 全选，Esc 取消。")
                PitchInspectorTip(icon: "hand.draw", text: "双指滑动或滚轮移动画面；⌘+滚轮或捏合缩放时间；⌥+滚轮缩放音高。")
                PitchInspectorTip(icon: "paintpalette", text: "蓝色 = 自动修，紫色 = 手动改过，灰色 = 不修；虚线框是原来的位置，红线是修音后的音高。")
            }
        }
    }
}

/// 左侧标题 + 右侧内容，和 ParamSlider 的标题对齐
struct PitchInspectorRow<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content
    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 76, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
        .frame(minHeight: 22)
    }
}

struct PitchInspectorTip: View {
    let icon: String
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .frame(width: 14)
            HintText(text)
        }
    }
}

// MARK: - 选中的音

struct PitchInspectorSelection: View {
    @Bindable var state: AppState
    @Environment(\.colorScheme) private var scheme

    private var selectedNotes: [Note] {
        guard let a = state.analysis else { return [] }
        let sel = state.selectedNoteIDs
        return a.notes.filter { sel.contains($0.id) }
    }

    var body: some View {
        let notes = selectedNotes
        SectionBox(title: "选中的音", systemImage: "music.note") {
            if notes.count == 1, let n = notes.first {
                singleInfo(n)
            } else {
                Text("选中了 \(notes.count) 个音")
                    .font(.system(size: 12, weight: .medium))
                HintText("下面的调整会同时作用在这些音上。")
            }
            Divider().padding(.vertical, 3)
            ParamSlider(title: "目标微调", value: fineBinding(notes), range: -100...100, unit: "音分", decimals: 0,
                        defaultValue: 0, help: "在目标音的基础上再细调，100 音分 = 1 个半音")
            if state.pitchSettings.style == .hard {
                HintText("电音模式下每个音都直接贴到目标音，不需要单独设居中和稳定。")
            } else {
                overrideRow(title: "居中", follow: followBinding(notes, \.centerAmount, effective: effectiveCenter),
                            globalText: centerGlobalText(notes))
                if !isFollowing(notes, \.centerAmount) {
                    PercentSlider(title: "单独居中", value: overrideBinding(notes, \.centerAmount, fallback: effectiveCenter),
                                  defaultValue: state.pitchSettings.centerAmount, help: "只对选中的音生效")
                }
                overrideRow(title: "稳定", follow: followBinding(notes, \.driftAmount, effective: { _ in state.pitchSettings.driftAmount }),
                            globalText: "跟随全局（\(percent(state.pitchSettings.driftAmount))）")
                if !isFollowing(notes, \.driftAmount) {
                    PercentSlider(title: "单独稳定", value: overrideBinding(notes, \.driftAmount, fallback: { _ in state.pitchSettings.driftAmount }),
                                  defaultValue: state.pitchSettings.driftAmount, help: "只对选中的音生效")
                }
            }
            PitchInspectorRow(title: "不修") {
                Toggle(notes.count == 1 ? "不修这个音（保持原样）" : "这些音都不修（保持原样）", isOn: bypassBinding(notes))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
            }
            HStack(spacing: 6) {
                Button { state.nudgeSelectedNotes(semitones: -1); PitchInspectorFineBase.reset() } label: {
                    Label("降半音", systemImage: "arrow.down")
                }
                .help("↓")
                Button { state.nudgeSelectedNotes(semitones: 1); PitchInspectorFineBase.reset() } label: {
                    Label("升半音", systemImage: "arrow.up")
                }
                .help("↑")
                Spacer(minLength: 4)
                Button { state.resetSelectedNotes(); PitchInspectorFineBase.reset() } label: {
                    Label("恢复自动", systemImage: "arrow.uturn.backward")
                }
                .help("去掉对这些音的所有手动修改（Delete 或双击方块也可以）")
            }
            .controlSize(.small)
            .labelStyle(.titleAndIcon)
            .padding(.top, 4)
        }
        .onChange(of: state.selectedNoteIDs) { _, _ in PitchInspectorFineBase.reset() }
    }

    // MARK: 单个音的信息

    @ViewBuilder private func singleInfo(_ n: Note) -> some View {
        let edit = state.noteEdit(for: n.id)
        let center = state.correctedCenter(of: n)
        let target = state.targetMidi(of: n)
        let time = state.noteTime(n)
        let start = time.start
        let dur = time.end - time.start
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(PitchMath.noteName(PitchEditorMath.roundedMidi(target)))
                .font(.system(size: 22, weight: .semibold, design: .rounded))
            VStack(alignment: .leading, spacing: 1) {
                Text(edit.bypass ? "不修" : (edit.targetMidi != nil ? "手动指定目标" : "自动对到调内最近的音"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(edit.bypass ? Color.secondary : (edit.targetMidi != nil ? PitchEditorPalette(scheme).manualNote : PitchEditorPalette(scheme).autoNote))
                Text("\(PitchEditorMath.formatTime(start, step: 0.1)) 开始 · 长 \(String(format: "%.2f", dur)) 秒")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 3) {
            infoRow("原始音高", Self.pitchText(n.detectedMidi))
            infoRow("修正后", Self.pitchText(center))
            infoRow("目标", Self.pitchText(target))
        }
        .padding(.top, 2)
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 76, alignment: .leading)
            Text(value).font(.system(size: 12).monospacedDigit())
        }
    }

    /// “A♭4 −23 音分”
    static func pitchText(_ midi: Double) -> String {
        guard midi.isFinite else { return "—" }   // Int(NaN/∞) 会崩溃
        let base = PitchEditorMath.roundedMidi(midi)
        let cents = Int(min(max((midi - Double(base)) * 100, -100_000), 100_000).rounded())
        let name = PitchMath.noteName(base)
        if cents == 0 { return "\(name) 正好" }
        return "\(name) \(cents > 0 ? "+" : "−")\(abs(cents)) 音分"
    }

    private func percent(_ v: Double) -> String { v.isFinite ? "\(Int((min(max(v, -100), 100) * 100).rounded()))%" : "—" }

    // MARK: 绑定

    /// 目标微调：相对“目标所在的半音”的音分偏移
    private func fineBinding(_ notes: [Note]) -> Binding<Double> {
        Binding(
            get: {
                guard let n = notes.first else { return 0 }
                let t = state.targetMidi(of: n)
                return ((t - PitchInspectorFineBase.base(for: n.id, target: t)) * 100).rounded()
            },
            set: { v in
                let c = min(max(v, -100), 100)
                applyEdits(notes) { e, n in
                    let t = state.targetMidi(of: n)
                    // 以拖动开始时所在的半音为准；超出 ±50 音分时仍以原来的半音为基准，不会跳
                    let base = PitchInspectorFineBase.base(for: n.id, target: t)
                    e.targetMidi = min(max(base + c / 100, 0), 127)
                    e.bypass = false
                }
            })
    }

    private func isFollowing(_ notes: [Note], _ kp: WritableKeyPath<NoteEdit, Double?>) -> Bool {
        notes.allSatisfy { state.noteEdit(for: $0.id)[keyPath: kp] == nil }
    }

    private func effectiveCenter(_ n: Note) -> Double {
        PitchCorrector.effectiveCenterAmount(settings: state.pitchSettings, edit: state.noteEdits[n.id])
    }

    private func centerGlobalText(_ notes: [Note]) -> String {
        let manual = notes.contains { state.noteEdit(for: $0.id).targetMidi != nil }
        if manual && notes.count == 1 { return "跟随全局（手动目标时完全对准）" }
        return "跟随全局（\(percent(state.pitchSettings.centerAmount))）"
    }

    private func followBinding(_ notes: [Note], _ kp: WritableKeyPath<NoteEdit, Double?>, effective: @escaping (Note) -> Double) -> Binding<Bool> {
        Binding(
            get: { isFollowing(notes, kp) },
            set: { follow in
                applyEdits(notes, separateUndoStep: true) { e, n in e[keyPath: kp] = follow ? nil : effective(n) }
            })
    }

    private func overrideBinding(_ notes: [Note], _ kp: WritableKeyPath<NoteEdit, Double?>, fallback: @escaping (Note) -> Double) -> Binding<Double> {
        Binding(
            get: {
                guard let n = notes.first else { return 0 }
                return state.noteEdit(for: n.id)[keyPath: kp] ?? fallback(n)
            },
            set: { v in
                applyEdits(notes) { e, _ in e[keyPath: kp] = min(max(v, 0), 1) }
            })
    }

    private func bypassBinding(_ notes: [Note]) -> Binding<Bool> {
        Binding(
            get: { !notes.isEmpty && notes.allSatisfy { state.noteEdit(for: $0.id).bypass } },
            set: { v in
                applyEdits(notes, separateUndoStep: true) { e, _ in e.bypass = v }
            })
    }

    /// 一次改好所有选中的音，只重算一次修音曲线、只记一步撤销。
    /// （逐个调用 setNoteEdit 时，选中 200 个音点一下复选框就要重算 200 遍曲线，界面会卡住。）
    /// separateUndoStep：单独成一步撤销（复选框这类一次性操作），否则按 0.6 秒内连续修改合并（滑杆拖动另有手势分组）。
    private func applyEdits(_ notes: [Note], separateUndoStep: Bool = false, _ change: (inout NoteEdit, Note) -> Void) {
        guard state.project != nil, !notes.isEmpty else { return }
        var edits = state.noteEdits
        for n in notes {
            var e = edits[n.id] ?? NoteEdit()
            change(&e, n)
            e = e.sanitized()   // 夹到合法范围，NaN 不会存进工程
            if e.isEmpty { edits.removeValue(forKey: n.id) } else { edits[n.id] = e }
        }
        guard edits != state.noteEdits else { return }
        if separateUndoStep { state.beginEditGesture() }
        state.project?.noteEdits = edits
        state.pitchSettingsChanged()
        if separateUndoStep { state.endEditGesture() }
    }

    private func overrideRow(title: String, follow: Binding<Bool>, globalText: String) -> some View {
        PitchInspectorRow(title: title) {
            Toggle(globalText, isOn: follow)
                .toggleStyle(.checkbox)
                .font(.system(size: 12))
        }
    }
}

/// 目标微调的基准半音：第一次调某个音时记下它所在的半音，之后一直以它为准（滑杆拖过 ±50 音分不会跳）。
/// 选中变化、升降半音、拖动音块、恢复自动之后清空重新取。
@MainActor enum PitchInspectorFineBase {
    private static var bases: [Int: Double] = [:]

    static func reset() { bases.removeAll() }

    static func base(for id: Int, target: Double) -> Double {
        if let b = bases[id], abs(target - b) <= 1.0001 { return b }
        let b = target.rounded()
        bases[id] = b
        return b
    }
}
