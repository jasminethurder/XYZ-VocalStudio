import SwiftUI

// 【D 负责】导入方式选择：“这段录音里有伴奏吗？”

struct ImportChoiceSheet: View {
    @Bindable var state: AppState
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(systemImage: "waveform", title: "这段录音里有伴奏吗？",
                        subtitle: url.lastPathComponent, subtitleSingleLine: true)

            ImportOptionCard(
                systemImage: "music.mic.circle.fill",
                title: "有伴奏（自动分离人声）",
                subtitle: "人声和伴奏音乐混在一起的录音。软件会先把人声单独分离出来，再修音、加效果，最后和伴奏重新混合。一首歌大约要 1–3 分钟。",
                isDefault: state.separationAvailable,
                disabledReason: separationReason
            ) {
                state.importAudio(url: url, containsBacking: true)
            }
            .disabled(!state.separationAvailable)

            ImportOptionCard(
                systemImage: "mic.circle.fill",
                title: "只有人声",
                subtitle: "清唱、干声，或者已经分离好的人声。马上就能开始修音。",
                isDefault: !state.separationAvailable,
                disabledReason: nil
            ) {
                state.importAudio(url: url, containsBacking: false)
            }

            HStack {
                Button("我有单独的伴奏文件…") {
                    let vocal = url
                    state.pendingImportURL = nil
                    let backing = AppState.chooseAudioFile(title: "选择伴奏文件", message: "选和“\(vocal.lastPathComponent)”配套的伴奏")
                    state.importSeparateTracks(vocalURL: vocal, backingURL: backing)
                }
                .buttonStyle(.soft)
                .help("这段是人声，伴奏在另一个文件里")
                Spacer()
                Button("取消", role: .cancel) {
                    state.pendingImportURL = nil
                    dismiss()
                }
                .buttonStyle(SoftButtonStyle(horizontalPadding: 16))
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 500)
    }

    private var separationReason: String? {
        if state.separationAvailable { return nil }
        if !state.separationChecked { return "正在检查人声分离引擎…" }
        return "这台电脑上没有找到人声分离引擎（Demucs），暂时不能自动分离。可以先按“只有人声”导入。"
    }
}

struct ImportOptionCard: View {
    let systemImage: String
    let title: String
    let subtitle: String
    let isDefault: Bool
    let disabledReason: String?
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: systemImage)
                    .font(.system(size: 30))
                    .foregroundStyle(enabled ? Color.vocalAccent : Color.secondary)
                    .frame(width: 36)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let disabledReason, !enabled {
                        Label(disabledReason, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 10)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: VocalStyle.radiusCard + 2, style: .continuous)
                .fill(VocalStyle.cardFill)
                .overlay(RoundedRectangle(cornerRadius: VocalStyle.radiusCard + 2, style: .continuous)
                    .fill(Color.vocalAccent.opacity(hover && enabled ? 0.06 : 0))))
            .overlay(RoundedRectangle(cornerRadius: VocalStyle.radiusCard + 2, style: .continuous)
                .strokeBorder(isDefault && enabled ? Color.vocalAccent.opacity(0.6)
                                                   : (hover && enabled ? Color.vocalAccent.opacity(0.4) : VocalStyle.cardStroke),
                              lineWidth: isDefault && enabled ? 1.5 : 1))
            .shadow(color: .black.opacity(0.04), radius: 2, y: 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
