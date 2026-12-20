import SwiftUI
import VocalCore

// 【D 负责】底部播放条：回到开头、播放/暂停、循环、时间、人声/伴奏静音、跟随播放头、修音渲染状态（只在看不到音高编辑器时）、表头。
// A/B 原声状态由顶部的 A/B 开关和中间区上方的橙色提示显示，这里不再重复。

struct TransportBar: View {
    @Bindable var state: AppState

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                TransportIconButton(systemImage: "backward.end.fill",
                                    help: state.isTimelineEdited && state.keptStart > 0 ? "回到成品开头（第一个片段，Home）" : "回到开头（Home）") {
                    state.seekToStart()
                }
                PlayPauseButton(transport: state.transport) { state.togglePlay() }
                TransportToggleButton(systemImage: "repeat", isOn: state.transport.loopEnabled,
                                      help: state.transport.loopEnabled
                                        ? "循环播放已打开（L）。在上方时间线的刻度条上拖动可以新建循环区，拖循环条可以整体移动，拖两端可以改长短。"
                                        : "循环播放（L）：反复听一段。没设循环区时用当前编辑区；也可以在上方时间线的刻度条上拖出一段。") {
                    state.toggleLoop()
                }
            }

            TransportTimeDisplay(transport: state.transport)

            Divider().frame(height: 28)

            HStack(spacing: 6) {
                MonitorButton(title: "人声", muted: state.vocalMuted,
                              help: state.vocalMuted ? "人声已静音（只影响试听，不影响导出），点一下恢复"
                                                     : "试听时把人声静音，只听伴奏（只影响试听，不影响导出）") {
                    state.vocalMuted.toggle()
                }
                MonitorButton(title: "伴奏", muted: state.backingMuted,
                              help: state.backing == nil ? "这个工程没有伴奏"
                                    : (state.backingMuted ? "伴奏已静音（只影响试听，不影响导出），点一下恢复"
                                                          : "试听时把伴奏静音，只听人声（只影响试听，不影响导出）")) {
                    state.backingMuted.toggle()
                }
                .disabled(state.backing == nil)
            }

            TransportToggleButton(systemImage: "arrow.right.to.line", title: "跟随", isOn: state.transport.followPlayhead,
                                  help: state.transport.followPlayhead
                                    ? "播放时音高编辑器自动翻页跟着播放头走（点一下关闭）"
                                    : "播放时画面不动（点一下打开跟随）") {
                state.transport.followPlayhead.toggle()
            }

            statusArea
                .frame(minWidth: 0, alignment: .leading)
                .layoutPriority(-1)

            Spacer(minLength: 8)

            MetersView(state: state)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: VocalStyle.radiusMedium, style: .continuous).fill(VocalStyle.well))
                .frame(minWidth: 330, maxWidth: 540, maxHeight: 46)
                .layoutPriority(1)
        }
        .padding(.horizontal, 14)
        .frame(height: 58)
        .background(VocalStyle.chrome)
    }

    /// 修音渲染状态。音高编辑器自己会在画面上方提示“正在更新修音…”，所以只在看不到编辑器（频响曲线）时显示这里，避免两处重复。
    @ViewBuilder private var statusArea: some View {
        if Self.showsTuneStatus(isRendering: state.isRenderingTune, centerView: state.centerView) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small).scaleEffect(0.8)
                Text("正在更新修音…")
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .help("改了修音设置或音符后，后台正在重新合成修音后的人声；好了会自动换上")
        }
    }

    static func showsTuneStatus(isRendering: Bool, centerView: CenterView) -> Bool {
        isRendering && centerView != .pitchEditor
    }
}

/// 时间显示：当前 / 总长（单独视图，30 Hz 刷新只影响它）
struct TransportTimeDisplay: View {
    let transport: TransportState

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(TimeFormat.precise(transport.currentTime))
                .font(.system(size: 17, weight: .semibold).monospacedDigit())
            Text("/ " + TimeFormat.precise(transport.duration))
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 11)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: VocalStyle.radiusButton, style: .continuous).fill(VocalStyle.well))
        .fixedSize()
        .help("当前位置 / 总长（分:秒）")
    }
}

struct PlayPauseButton: View {
    let transport: TransportState
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: transport.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white)
                .offset(x: transport.isPlaying ? 0 : 1.5)
                .frame(width: 36, height: 36)
                .background {
                    Circle().fill(VocalStyle.accentGradient)
                        .overlay(Circle().strokeBorder(LinearGradient(colors: [Color.white.opacity(0.35), Color.white.opacity(0)],
                                                                      startPoint: .top, endPoint: .center), lineWidth: 1))
                        .shadow(color: Color.vocalAccent.opacity(0.35), radius: 4, y: 1.5)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(transport.isPlaying ? "暂停（空格）" : "播放（空格）")
    }
}

struct TransportIconButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 30, height: 28)
                .background(RoundedRectangle(cornerRadius: VocalStyle.radiusButton, style: .continuous)
                    .fill(Color.primary.opacity(hover ? 0.09 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .onHover { hover = $0 }
        .help(help)
    }
}

struct TransportToggleButton: View {
    let systemImage: String
    var title: String? = nil
    let isOn: Bool
    let help: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                if let title {
                    Text(title).font(.system(size: 12, weight: .medium))
                }
            }
            .foregroundStyle(isOn ? Color.vocalAccent : Color.secondary)
            .padding(.horizontal, title == nil ? 0 : 8)
            .frame(minWidth: 30)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: VocalStyle.radiusButton, style: .continuous)
                .fill(isOn ? Color.vocalAccent.opacity(0.15) : Color.primary.opacity(hover ? 0.10 : (title == nil ? 0 : 0.06))))
            .overlay(RoundedRectangle(cornerRadius: VocalStyle.radiusButton, style: .continuous)
                .strokeBorder(isOn ? Color.vocalAccent.opacity(0.35) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// 人声 / 伴奏试听按钮：正常时是“喇叭 + 名字”；静音时变红、喇叭带斜杠，一眼能看出“这一轨现在听不到”
struct MonitorButton: View {
    let title: String
    let muted: Bool
    let help: String
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 16)
                Text(title).font(.system(size: 12, weight: .medium))
                    .strikethrough(muted, color: .white.opacity(0.8))
            }
            .foregroundStyle(muted ? Color.white : (enabled ? Color.primary : Color.secondary))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: VocalStyle.radiusButton, style: .continuous)
                .fill(muted ? Color.red.opacity(0.85) : Color.primary.opacity(hover && enabled ? 0.10 : 0.06)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.5)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityLabel(muted ? "\(title)已静音" : "\(title)正在播放")
    }
}
