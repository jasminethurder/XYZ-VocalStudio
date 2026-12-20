import SwiftUI
import VocalPitch

// 【E 负责】音高编辑器的轻量覆盖层：悬停行、选框、右下角浮动按钮。

/// 音块上方的小标签
struct PitchEditorBadge: Equatable {
    var original: String
    var corrected: String
    var anchor: CGRect      // 音块矩形（画布坐标）
}

struct PitchEditorHoverLayer: View {
    let state: AppState
    var size: CGSize
    var hoverMidi: Int?
    var marquee: CGRect?
    var badge: PitchEditorBadge?
    var dark: Bool

    var body: some View {
        let g = PitchEditorGeometry(size: size, startTime: state.visibleStart, duration: state.visibleDuration,
                                    lowMidi: state.visibleLowMidi, highMidi: state.visibleHighMidi)
        let p = PitchEditorPalette(dark ? .dark : .light)
        ZStack(alignment: .topLeading) {
            if let m = hoverMidi {
                let top = g.y(midi: Double(m) + 0.5), bottom = g.y(midi: Double(m) - 0.5)
                Rectangle()
                    .fill(p.hoverRow)
                    .frame(width: size.width, height: max(1, bottom - top))
                    .offset(y: top)
            }
            if let r = marquee {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.vocalAccent.opacity(0.10))
                    .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.vocalAccent.opacity(0.85), lineWidth: 1))
                    .frame(width: max(1, r.width), height: max(1, r.height))
                    .offset(x: r.minX, y: r.minY)
            }
            if let b = badge {
                badgeView(b)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

extension PitchEditorHoverLayer {
    @ViewBuilder func badgeView(_ b: PitchEditorBadge) -> some View {
        let h: CGFloat = 20
        let estW = CGFloat(b.original.count + b.corrected.count) * 6.6 + 34
        let x = min(max(0, b.anchor.minX), max(0, size.width - estW))
        let above = b.anchor.minY - h - 4
        let y = above >= 0 ? above : min(size.height - h, b.anchor.maxY + 4)
        HStack(spacing: 4) {
            Text(b.original).foregroundStyle(.secondary)
            Image(systemName: "arrow.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
            Text(b.corrected).foregroundStyle(Color.pitchCorrected)
        }
        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 7)
        .frame(height: h)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.10)))
        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
        .offset(x: x, y: y)
    }
}

/// 右下角的小工具条：缩放、显示全曲、纵向适应（“跟随播放”开关在底部播放条上）
struct PitchEditorFloatingBar: View {
    let state: AppState
    var total: Double
    var zoom: (Double) -> Void
    var fitTime: () -> Void
    var fitPitch: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            barButton("minus.magnifyingglass", help: "缩小（也可以 ⌘+滚轮 或双指捏合）") { zoom(1 / 1.6) }
            barButton("plus.magnifyingglass", help: "放大（也可以 ⌘+滚轮 或双指张开）") { zoom(1.6) }
            divider
            barButton("arrow.left.and.right", help: "横向显示全曲") { fitTime() }
            barButton("arrow.up.and.down", help: "纵向适应全曲音高（⌥+滚轮 可以纵向缩放）") { fitPitch() }
        }
        .padding(3)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: VocalStyle.radiusMedium + 1, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VocalStyle.radiusMedium + 1, style: .continuous).strokeBorder(Color.primary.opacity(0.10)))
        .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
    }

    private var divider: some View {
        Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1, height: 14)
    }

    private func barButton(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 26, height: 22)
        }
        .buttonStyle(PitchEditorIconButtonStyle())
        .help(help)
    }
}

/// 音高编辑器上的小图标按钮（缩放条、左上角“显示全曲”）：平时淡色，悬停时出现圆角底
struct PitchEditorIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        IconButtonBody(configuration: configuration)
    }

    private struct IconButtonBody: View {
        let configuration: ButtonStyle.Configuration
        @State private var hover = false

        var body: some View {
            configuration.label
                .foregroundStyle(hover ? Color.primary : Color.secondary)
                .background(RoundedRectangle(cornerRadius: VocalStyle.radiusSmall, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.14 : (hover ? 0.08 : 0))))
                .contentShape(Rectangle())
                .onHover { hover = $0 }
        }
    }
}
