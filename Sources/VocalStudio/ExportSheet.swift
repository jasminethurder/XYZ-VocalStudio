import SwiftUI
import AppKit
import UniformTypeIdentifiers
import VocalCore
import VocalDSP

// 【D 负责】导出面板：选内容、格式，显示目标响度，选位置后在后台渲染导出。

struct ExportSheet: View {
    @Bindable var state: AppState
    @Environment(\.dismiss) private var dismiss
    // 格式记住上次的选择（默认 WAV 24 位）；导出内容每次打开都默认“完整混音”，
    // 免得上次导出过“只要伴奏”这次忘了改，导出一个没有人声的文件。
    @AppStorage("XYZVocalStudio.export.format") private var formatRaw = ExportFormat.wav24.rawValue
    @State private var contentChoice: ExportContent = ExportSheet.defaultContent
    @AppStorage("XYZVocalStudio.export.directory") private var lastDirectory = ""

    static let defaultContent: ExportContent = .fullMix
    static let defaultFormat: ExportFormat = .wav24

    private var format: ExportFormat { ExportFormat(rawValue: formatRaw) ?? Self.defaultFormat }
    private var content: ExportContent { Self.effectiveContent(contentChoice, hasBacking: state.backing != nil) }

    /// 没有伴奏的工程不能选“只要伴奏”，自动退回完整混音
    static func effectiveContent(_ c: ExportContent, hasBacking: Bool) -> ExportContent {
        (c == .backing && !hasBacking) ? .fullMix : c
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(systemImage: "square.and.arrow.up", title: "导出",
                        subtitle: "把处理好的声音存成音频文件。导出的声音和你现在听到的“处理后”一样（试听时的人声/伴奏静音不影响导出）。")

            VStack(alignment: .leading, spacing: 8) {
                Text("导出什么").font(.system(size: 12, weight: .semibold))
                Picker("", selection: Binding(get: { content }, set: { contentChoice = $0 })) {
                    ForEach(ExportContent.allCases) { c in
                        Text(label(for: c)).tag(c)
                            .disabled(c == .backing && state.backing == nil)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: VocalStyle.radiusCard, style: .continuous).fill(VocalStyle.cardFill))
                .overlay(RoundedRectangle(cornerRadius: VocalStyle.radiusCard, style: .continuous).strokeBorder(VocalStyle.cardStroke))
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("文件格式").font(.system(size: 12, weight: .semibold))
                Picker("", selection: Binding(get: { format }, set: { formatRaw = $0.rawValue })) {
                    ForEach(ExportFormat.allCases) { f in Text(f.displayName).tag(f) }
                }
                .labelsHidden()
                .frame(width: 300)
            }

            loudnessInfo

            if state.timelineRemovesAudio {
                clipsInfo
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "doc")
                        .frame(width: 14)
                    Text("默认文件名：\(defaultFileName).\(format.fileExtension)")
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .frame(width: 14)
                    Text("导出完成后可以一键“在 Finder 中显示”找到文件。")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .buttonStyle(SoftButtonStyle(horizontalPadding: 16))
                    .keyboardShortcut(.cancelAction)
                Button(action: chooseAndExport) {
                    Label("选择位置并导出…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(AccentButtonStyle(horizontalPadding: 16))
                .keyboardShortcut(.defaultAction)
                .disabled(!state.hasProject)
            }
        }
        .padding(22)
        .frame(width: 520)
    }

    private func label(for c: ExportContent) -> String {
        switch c {
        case .fullMix: return state.backing == nil ? "完整混音（这个工程没有伴奏，就是带效果的人声）" : c.displayName
        case .vocalWithEffects: return c.displayName + "：修音 + 音色 + 混响，不带伴奏"
        case .tunedDryVocal: return c.displayName + "：只修音准，不加任何效果"
        case .backing: return state.backing == nil ? c.displayName + "（没有伴奏）" : c.displayName + "（经过让位和母带处理）"
        }
    }

    /// 剪辑过：说明只导出保留的片段
    private var clipsInfo: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "scissors.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(Color.vocalAccent)
            VStack(alignment: .leading, spacing: 3) {
                Text("只导出剪辑后的 \(state.timelineClips.count) 个片段，共 \(TimelineClipFormat.duration(state.keptDuration))")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("删掉的部分不导出，片段按时间顺序接起来，接缝处自动交叉淡化；开头和结尾有很短的淡入淡出，不会“咔”一声。想要完整的录音，先在剪辑条上点“恢复整段”。")
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: VocalStyle.radiusCard, style: .continuous).fill(Color.vocalAccent.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: VocalStyle.radiusCard, style: .continuous).strokeBorder(Color.vocalAccent.opacity(0.25)))
    }

    @ViewBuilder private var loudnessInfo: some View {
        let master = state.mixSettings.master
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "speaker.wave.2.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(Color.vocalAccent)
            VStack(alignment: .leading, spacing: 3) {
                let info = Self.loudnessText(master: master, content: content)
                Text(info.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(info.detail)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: VocalStyle.radiusCard, style: .continuous).fill(VocalStyle.cardFill))
        .overlay(RoundedRectangle(cornerRadius: VocalStyle.radiusCard, style: .continuous).strokeBorder(VocalStyle.cardStroke))
    }

    /// 导出面板“响度”一栏的标题和说明（数值统一用 ValueFormat，负号是“−”）
    static func loudnessText(master: MasterSettings, content: ExportContent) -> (title: String, detail: String) {
        let ceiling = ValueFormat.string(master.ceilingDbTP, unit: "dBTP", decimals: 1)
        if content == .tunedDryVocal {
            return ("响度：保持原样",
                    "修音后的干声不加效果、不调响度，只防止爆音（峰值不超过 −1 dBFS），方便拿去别的软件继续做。")
        }
        if master.normalize {
            return ("响度：自动调到 \(ValueFormat.string(master.targetLUFS, unit: "LUFS", decimals: 0))（\(loudnessName(master.targetLUFS))）",
                    "真峰值不超过 \(ceiling)，放到音乐平台或手机上不会爆音。想改就去右边“混音”页的“母带”。")
        }
        return ("响度：自动响度已关闭",
                "保持现在听到的音量；\(master.limiterEnabled ? "真峰值不超过 " + ceiling : "限幅器已关闭，注意别爆音")。可以在“混音”页打开自动响度。")
    }

    static func loudnessName(_ lufs: Double) -> String {
        switch lufs {
        case ..<(-15): return "偏安静"
        case ..<(-13): return "流媒体标准"
        case ..<(-10.5): return "偏响"
        default: return "很响"
        }
    }

    private var defaultFileName: String {
        let name = state.project?.name ?? "导出"
        var parts = [name]
        if let p = state.currentPreset { parts.append(p.name) }
        switch content {
        case .fullMix: break
        case .vocalWithEffects: parts.append("人声")
        case .tunedDryVocal: parts.append("修音干声")
        case .backing: parts.append("伴奏")
        }
        let raw = parts.joined(separator: "-")
        let bad = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        return raw.components(separatedBy: bad).joined(separator: "-")
    }

    private func chooseAndExport() {
        let panel = NSSavePanel()
        panel.title = "导出到…"
        panel.prompt = "导出"
        panel.nameFieldStringValue = "\(defaultFileName).\(format.fileExtension)"
        panel.allowedContentTypes = [format == .m4a ? (UTType(filenameExtension: "m4a") ?? .mpeg4Audio) : .wav]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        if !lastDirectory.isEmpty, FileManager.default.fileExists(atPath: lastDirectory) {
            panel.directoryURL = URL(fileURLWithPath: lastDirectory, isDirectory: true)
        } else {
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music", isDirectory: true)
        }
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if url.pathExtension.lowercased() != format.fileExtension { url.appendPathExtension(format.fileExtension) }
        lastDirectory = url.deletingLastPathComponent().path
        let f = format, c = content
        dismiss()
        state.export(to: url, format: f, content: c)
    }
}
