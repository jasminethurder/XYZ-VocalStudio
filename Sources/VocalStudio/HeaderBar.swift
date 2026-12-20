import SwiftUI
import VocalCore
import VocalPitch

// 【D 负责】主窗口顶部工具栏：打开 / 保存 / 工程信息 / 预设菜单 / A/B 对比 / 导出。
// 用普通视图实现（不是窗口 toolbar），这样 --snapshot 截图里也能看到。

struct HeaderBar: View {
    @Bindable var state: AppState
    @State private var presetToDelete: Preset?
    @State private var showingPresets = false

    var body: some View {
        HStack(spacing: 8) {
            openMenu
            Button { state.saveProject() } label: {
                Label("保存", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.soft)
            .help("保存工程（⌘S）。修改后 2 秒也会自动保存。")
            saveStatus

            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1, height: 24)
                .padding(.horizontal, 6)

            projectInfo
                .layoutPriority(-1)

            Spacer(minLength: 12)

            presetMenu
            abSwitch

            Spacer(minLength: 12)

            if let v = Updater.shared.pendingVersion {
                UpdateAvailableBadge(version: v)
            }

            Button { state.showingExport = true } label: {
                Label("导出", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(AccentButtonStyle(horizontalPadding: 16))
            .help("把处理好的声音导出成 WAV / M4A 文件（⌘E）")
        }
        .controlSize(.regular)
        .padding(.horizontal, 14)
        .frame(height: 50)
        .background(VocalStyle.chrome)
        .confirmationDialog(presetToDelete.map { "删除预设“\($0.name)”？" } ?? "",
                            isPresented: Binding(get: { presetToDelete != nil }, set: { if !$0 { presetToDelete = nil } }),
                            presenting: presetToDelete) { p in
            Button("删除", role: .destructive) { state.deleteUserPreset(p) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("只删除这个“我的预设”，不影响工程里已经用上的设置。删除后不能恢复。")
        }
    }

    /// “打开”：左边点一下 = 打开录音或工程；右边小箭头 = 更多导入方式
    private var openMenu: some View {
        let shape = RoundedRectangle(cornerRadius: VocalStyle.radiusButton, style: .continuous)
        return HStack(spacing: 0) {
            Button { state.showOpenPanel() } label: {
                Label("打开", systemImage: "folder")
                    .padding(.leading, 10)
                    .padding(.trailing, 9)
                    .frame(height: VocalStyle.toolbarControlHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("打开录音或工程（⌘O）")
            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1, height: 14)
            Menu {
                openMenuItems
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(.secondary)
            .fixedSize()
            .frame(width: 24, height: VocalStyle.toolbarControlHeight)
            .help("更多导入方式：带伴奏自动分离、只导入人声、分别导入人声和伴奏…")
        }
        .font(.system(size: 12, weight: .medium))
        .background(shape.fill(Color.primary.opacity(0.06)))
        .overlay(shape.strokeBorder(Color.primary.opacity(0.05)))
        .fixedSize()
    }

    @ViewBuilder private var openMenuItems: some View {
            Button("打开录音或工程…") { state.showOpenPanel() }
            Divider()
            Button("导入带伴奏的录音（自动分离）…") { state.showImportPanel(containsBacking: true) }
                .disabled(!state.separationAvailable)
            Button("导入人声录音…") { state.showImportPanel(containsBacking: false) }
            Button("分别导入人声和伴奏…") { state.showSeparateTracksPanel() }
            Button("打开工程…") { state.showOpenProjectPanel() }
            Divider()
            Button("在 Finder 中显示工程") { state.revealProjectInFinder() }
                .disabled(!state.hasProject)
            Button("关闭工程") { state.closeProject() }
                .disabled(!state.hasProject)
    }

    /// 保存状态小胶囊：绿点 = 已保存，橙点 = 有改动（2 秒后自动保存）
    @ViewBuilder private var saveStatus: some View {
        if state.hasProject {
            let dirty = state.hasUnsavedChanges
            HStack(spacing: 5) {
                Circle()
                    .fill(dirty ? Color.orange : Color.green.opacity(0.75))
                    .frame(width: 6, height: 6)
                Text(dirty ? "有改动" : "已保存")
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .background(Capsule().fill(Color.primary.opacity(0.05)))
            .fixedSize()
            .help(dirty ? "有还没保存的改动，停手 2 秒后会自动保存（也可以 ⌘S）" : "所有改动都已经保存到工程里")
        }
    }

    private var projectInfo: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(state.project?.name ?? "未打开工程")
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .help(state.projectURL?.path ?? "")
    }

    private var subtitle: String {
        guard let p = state.project else { return "" }
        var parts: [String] = [state.timelineRemovesAudio
            ? "成品 \(TimeFormat.clock(state.keptDuration))（原 \(TimeFormat.clock(state.transport.duration))）"
            : TimeFormat.clock(state.transport.duration)]
        parts.append(p.hasBacking ? (p.separated ? "人声 + 伴奏（自动分离）" : "人声 + 伴奏") : "只有人声")
        parts.append(state.pitchSettings.key.displayName)
        parts.append(String(format: "%.1f kHz", p.sampleRate / 1000))
        return parts.joined(separator: " · ")
    }

    // MARK: 预设

    private var presetMenu: some View {
        Button { showingPresets.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.vocalAccent)
                Text("预设")
                    .foregroundStyle(.secondary)
                Text(presetName)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                if state.presetModified {
                    Text("已改动")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.vocalAccent)
                        .padding(.horizontal, 6)
                        .frame(height: 16)
                        .background(Capsule().fill(Color.vocalAccent.opacity(0.13)))
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(SoftButtonStyle(horizontalPadding: 11))
        .fixedSize()
        .disabled(!state.hasProject)
        .help(presetHelp)
        .popover(isPresented: $showingPresets, arrowEdge: .bottom) {
            PresetPickerView(state: state,
                             onDelete: { p in showingPresets = false; presetToDelete = p },
                             onDone: { showingPresets = false })
                .tint(Color.vocalAccent)
        }
    }

    private var presetName: String {
        state.currentPreset?.name ?? "自定义"
    }

    private var presetHelp: String {
        var s = "一键套用一整套修音 + 音色 + 混响 + 混音设置（调性、输入电平和逐音修改会保留）。"
        if let p = state.currentPreset, !p.summary.isEmpty { s += "\n当前：\(p.name)——\(p.summary)" }
        return s
    }

    // MARK: A/B

    private var abSwitch: some View {
        ABSwitch(mode: Binding(get: { state.abMode }, set: { state.setABMode($0) }))
            .help("A/B 对比（按 B 切换）：处理后 = 修音 + 全部效果；原声 = 什么都不做。两边音量自动对齐，方便公平比较。")
    }
}

/// A/B 对比开关：选中“处理后”是珊瑚色，选中“原声”是橙色，一眼能看出现在听的是哪个
struct ABSwitch: View {
    @Binding var mode: ABMode
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 2) {
            segment(.processed, title: "处理后", systemImage: "sparkles",
                    fill: VocalStyle.accentGradient, glow: Color.vocalAccent)
            segment(.original, title: "原声", systemImage: "ear",
                    fill: LinearGradient(colors: [Color(red: 1.0, green: 0.70, blue: 0.30), .orange], startPoint: .top, endPoint: .bottom),
                    glow: .orange)
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06)))
        .opacity(enabled ? 1 : 0.5)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("A/B 对比")
    }

    private func segment(_ m: ABMode, title: String, systemImage: String, fill: LinearGradient, glow: Color) -> some View {
        let on = mode == m
        return Button { mode = m } label: {
            HStack(spacing: 4) {
                Image(systemName: systemImage).font(.system(size: 10, weight: .semibold))
                Text(title).font(.system(size: 12, weight: on ? .semibold : .regular))
            }
            .foregroundStyle(on ? Color.white : Color.secondary)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background {
                if on {
                    Capsule().fill(fill)
                        .shadow(color: glow.opacity(0.35), radius: 2.5, y: 1)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// 预设选择面板：每个预设显示名字 + 一句话说明；当前预设打勾；可恢复当前预设原样、存为我的预设、删除我的预设
struct PresetPickerView: View {
    @Bindable var state: AppState
    var onDelete: (Preset) -> Void = { _ in }
    var onDone: () -> Void = {}

    var body: some View {
        let builtIn = state.presets.filter(\.isBuiltIn)
        let mine = state.presets.filter { !$0.isBuiltIn }
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("选一个预设").font(.system(size: 14, weight: .semibold))
                Text("一键套用修音、音色、动态、混响和混音设置；调性、输入电平和你单独改过的音符会保留。不满意可以 ⌘Z 撤销。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            if let cur = state.currentPreset, state.presetModified {
                Button {
                    state.applyPreset(cur)
                    onDone()
                } label: {
                    Label("恢复“\(cur.name)”的原始设置", systemImage: "arrow.counterclockwise")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
                .help("你在这个预设基础上改过一些参数；点这里把全部参数恢复成预设本来的样子")
            }

            Divider()

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 2) {
                    PresetSectionTitle("内置预设")
                    ForEach(builtIn) { p in
                        PresetRow(preset: p, isCurrent: p.id == state.currentPresetID, onDelete: nil) {
                            state.applyPreset(p)
                            onDone()
                        }
                    }
                    PresetSectionTitle("我的预设")
                    if mine.isEmpty {
                        Text("还没有。调到满意后点下面的“存为我的预设…”，以后别的歌可以一键套用。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(mine) { p in
                            PresetRow(preset: p, isCurrent: p.id == state.currentPresetID, onDelete: { onDelete(p) }) {
                                state.applyPreset(p)
                                onDone()
                            }
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            .frame(maxHeight: 470)

            Divider()

            HStack {
                Button {
                    onDone()
                    state.showingSavePreset = true
                } label: {
                    Label("存为我的预设…", systemImage: "square.and.arrow.down.on.square")
                }
                .disabled(!state.hasProject)
                Spacer()
            }
            .controlSize(.regular)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 400)
    }
}

private struct PresetSectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }
}

/// 预设列表的一行：勾 + 名字 + 一句话说明（我的预设悬停时右边有删除按钮）
struct PresetRow: View {
    let preset: Preset
    let isCurrent: Bool
    let onDelete: (() -> Void)?
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isCurrent ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 13))
                .foregroundStyle(isCurrent ? Color.vocalAccent : Color.secondary.opacity(0.5))
                .frame(width: 16)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(preset.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isCurrent ? Color.vocalAccent : Color.primary)
                if !preset.summary.isEmpty {
                    Text(preset.summary)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            if let onDelete, hover {
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("删除这个“我的预设”")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(isCurrent ? Color.vocalAccent.opacity(0.10) : Color.primary.opacity(hover ? 0.06 : 0)))
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .onHover { hover = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

/// “存为我的预设”对话框
struct SavePresetSheet: View {
    @Bindable var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(systemImage: "wand.and.stars", title: "存为我的预设",
                        subtitle: "把当前的修音、音色、动态、空间和混音设置存起来，以后别的歌可以一键套用。调性和输入电平不会跟着预设走。")
            TextField("预设名字，例如：我的温柔抒情", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(save)
            if state.presets.contains(where: { !$0.isBuiltIn && $0.name == trimmed }) {
                Text("已经有同名的预设，保存会覆盖它。")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }
            HStack(spacing: 10) {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .buttonStyle(SoftButtonStyle(horizontalPadding: 16))
                    .keyboardShortcut(.cancelAction)
                Button("保存", action: save)
                    .buttonStyle(AccentButtonStyle(horizontalPadding: 20))
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            if let p = state.currentPreset, !p.isBuiltIn { name = p.name }
            focused = true
        }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        guard !trimmed.isEmpty else { return }
        state.saveCurrentAsPreset(name: trimmed)
        dismiss()
    }
}
