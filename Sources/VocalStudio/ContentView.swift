import SwiftUI
import AppKit
import VocalCore
import VocalPitch

// 【D 负责】主窗口布局：欢迎页（拖入录音）/ 工具栏 / 时间线概览 / 中间区（音高编辑器或频响曲线）/ 右侧检查器 / 底部播放条 / 各种面板。

struct ContentView: View {
    @Bindable var state: AppState
    @State private var dropTargeted = false

    var body: some View {
        ZStack {
            Group {
                if let room = state.singing {
                    SingingView(state: state, room: room)
                } else if state.hasProject {
                    MainEditorView(state: state)
                } else {
                    WelcomeView(state: state, dropTargeted: dropTargeted)
                }
            }
            .alert("导出完成", isPresented: exportDoneBinding, presenting: state.exportResult) { r in
                Button("在 Finder 中显示") { state.revealInFinder(r.url) }
                Button("好", role: .cancel) {}
            } message: { r in
                Text(Self.exportSummary(r))
            }

            if dropTargeted && state.hasProject {
                DropHintOverlay()
                    .allowsHitTesting(false)
            }
            if let busy = state.busy {
                BusyOverlay(busy: busy) { state.cancelBusy() }
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: state.busy != nil)
        // 全应用统一用珊瑚色做强调色（开关、复选框、进度条等），不跟系统强调色（蓝/紫/橙）混在一起
        .tint(Color.vocalAccent)
        // 滑杆、曲线节点等一次拖动合并成一步撤销
        .environment(\.editGesture, EditGestureActions(begin: { [weak state] in state?.beginEditGesture() },
                                                        end: { [weak state] in state?.endEditGesture() }))
        .navigationTitle(state.project?.name ?? "XYZ VocalStudio")
        .dropDestination(for: URL.self) { urls, _ in
            handleDrop(urls)
        } isTargeted: { dropTargeted = $0 }
        .sheet(item: pendingImportBinding) { item in
            ImportChoiceSheet(state: state, url: item.url)
                .tint(Color.vocalAccent)
        }
        .sheet(isPresented: $state.showingExport) {
            ExportSheet(state: state)
                .tint(Color.vocalAccent)
        }
        .sheet(isPresented: $state.showingSavePreset) {
            SavePresetSheet(state: state)
                .tint(Color.vocalAccent)
        }
        .alert(state.alertTitle, isPresented: errorBinding, presenting: state.errorMessage) { _ in
            Button("好", role: .cancel) {}
        } message: { msg in
            Text(msg)
        }
        .task { await SelfTestRunner.runIfRequested(state: state) }
    }

    private func handleDrop(_ urls: [URL]) -> Bool {
        guard let url = urls.first(where: { $0.isFileURL }) else { return false }
        guard state.busy == nil else { return false }
        if let room = state.singing {
            guard room.idle else { return false }
            if room.draft == nil, AppState.isAudioURL(url) {
                room.load(file: url)
            } else if room.draft != nil, ["lrc", "txt"].contains(url.pathExtension.lowercased()) {
                room.importLyrics(url)
            } else { return false }
            return true
        }
        if AppState.isProjectURL(url) || AppState.isAudioURL(url) {
            state.openURL(url)
            return true
        }
        state.errorMessage = "不认识这个文件：“\(url.lastPathComponent)”。请拖入唱歌录音（WAV、M4A、MP3、FLAC 等）或 .vocalstudio 工程。"
        return false
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { state.errorMessage != nil }, set: { if !$0 { state.errorMessage = nil; state.noticeText = nil } })
    }

    private var exportDoneBinding: Binding<Bool> {
        Binding(get: { state.exportResult != nil }, set: { if !$0 { state.exportResult = nil } })
    }

    private var pendingImportBinding: Binding<PendingImport?> {
        Binding(get: { state.pendingImportURL.map { PendingImport(url: $0) } },
                set: { state.pendingImportURL = $0?.url })
    }

    static func exportSummary(_ r: ExportResult) -> String {
        var lines = ["已保存到：\(r.url.path)", "内容：\(r.content.displayName)，时长 \(TimeFormat.clock(r.duration))"]
        if r.integratedLUFS > -100 {
            lines.append("综合响度 \(ValueFormat.string(r.integratedLUFS, unit: "LUFS", decimals: 1))，真峰值 \(ValueFormat.string(r.truePeakDb, unit: "dBTP", decimals: 1))")
        }
        return lines.joined(separator: "\n")
    }
}

struct PendingImport: Identifiable {
    var url: URL
    var id: String { url.path }
}

/// 有工程时拖入文件的提示：整个窗口压暗 + 珊瑚色虚线框 + 中间一张不透明的提示卡（文字不会和下面的内容叠在一起）
struct DropHintOverlay: View {
    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor).opacity(0.72)
            Color.vocalAccent.opacity(0.06)
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Color.vocalAccent, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                .padding(12)
            VStack(spacing: 8) {
                Image(systemName: "tray.and.arrow.down.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(Color.vocalAccent)
                Text("松手导入新的录音或打开工程")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("当前工程会先自动保存")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 24)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .windowBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.vocalAccent.opacity(0.35)))
            .shadow(color: .black.opacity(0.2), radius: 16, y: 6)
        }
    }
}

// MARK: - 主编辑界面

struct MainEditorView: View {
    @Bindable var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            HeaderBar(state: state)
            Divider()
            TimelineEditBar(state: state)
            Divider()
            TimelineOverviewView(state: state)
                .frame(height: 74)
            ClipTrackView(state: state)
                .frame(height: 40)
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    CenterSwitcherBar(state: state)
                    Divider()
                    centerContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
                .frame(minWidth: 600)
                Divider()
                InspectorView(state: state)
                    .frame(width: 340)
            }
            Divider()
            TransportBar(state: state)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder private var centerContent: some View {
        switch state.centerView {
        case .pitchEditor: PitchEditorView(state: state)
        case .eqCurve: EQEditorView(state: state)
        }
    }
}

/// 中间区上方：音高编辑 / 频响曲线 切换 + 简要信息
struct CenterSwitcherBar: View {
    @Bindable var state: AppState

    var body: some View {
        HStack(spacing: 12) {
            AccentSegmentedControl(selection: centerBinding, items: [
                .init(value: CenterView.pitchEditor, title: "音高编辑", systemImage: "pianokeys"),
                .init(value: CenterView.eqCurve, title: "频响曲线", systemImage: "waveform.path"),
            ])
            .fixedSize()
            .help("中间大图在“音高编辑”（修音准）和“频响曲线”（调音色）之间切换")

            if state.abMode == .original {
                Label("正在听原声（未处理）", systemImage: "ear")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.orange.opacity(0.14)))
                    .help("现在播放的是没有修音、没有效果的原声（音量已对齐）。按 B 或点顶部“处理后”切回来。")
            }
            Spacer(minLength: 8)
            info
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(VocalStyle.strip)
    }

    private var centerBinding: Binding<CenterView> {
        Binding(get: { state.centerView }, set: { v in
            state.centerView = v
            // 切中间视图时，检查器跟着切到对应页
            if v == .eqCurve && state.inspectorTab == .pitch { state.inspectorTab = .tone }
            if v == .pitchEditor && state.inspectorTab == .tone { state.inspectorTab = .pitch }
        })
    }

    @ViewBuilder private var info: some View {
        switch state.centerView {
        case .pitchEditor:
            HStack(spacing: 10) {
                if let a = state.analysis {
                    if !state.pitchSettings.enabled {
                        Text("音准修正已关闭").foregroundStyle(.orange)
                    }
                    if !state.selectedNoteIDs.isEmpty {
                        Text("已选 \(state.selectedNoteIDs.count) 个 · ↑↓ 移半音 · ⌥←→ 移拍 · ⌫ 恢复自动")
                            .foregroundStyle(Color.vocalAccent)
                    } else {
                        let edits = state.noteEdits.values
                        let moved = edits.filter { !$0.bypass && !$0.isEmpty }.count
                        let skipped = edits.filter(\.bypass).count
                        Text("\(a.notes.count) 个音符" + (moved > 0 ? " · 手动改过 \(moved) 个" : "") + (skipped > 0 ? " · 不修 \(skipped) 个" : ""))
                        Text("上下改音高 · 左右调节奏 · 拖边缘改音长")
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        case .eqCurve:
            Text("这里调的是人声的音色（频响曲线），伴奏不受影响；播放时背景会显示人声的实时频谱")
        }
    }
}

// MARK: - 时间格式

enum TimeFormat {
    /// mm:ss.s
    static func precise(_ t: Double) -> String {
        let t = max(0, t.isFinite ? t : 0)
        let m = Int(t / 60)
        let s = t - Double(m) * 60
        return String(format: "%02d:%04.1f", m, floor(s * 10) / 10)
    }

    /// m:ss
    static func clock(_ t: Double) -> String {
        let t = max(0, t.isFinite ? t : 0)
        let total = Int(t.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
