import SwiftUI

// 【D 负责】进度面板：分离、分析、导出等后台任务时盖在窗口上，显示标题、说明、进度条和“取消”。
// 背后的界面整体压暗（半透明遮罩，挡住点击），卡片本身不透明、带细边和阴影，浅色/深色都和背景分得开。

struct BusyOverlay: View {
    let busy: BusyState
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var scheme

    /// 遮罩的不透明度：深色界面本来就暗，要压得更多才看得出“后面暂时不能用”
    static func dimOpacity(dark: Bool) -> Double { dark ? 0.55 : 0.32 }

    private var dark: Bool { scheme == .dark }

    /// 卡片底色：不用半透明材质（会透出后面的音高曲线、显得发灰），浅色接近白，深色比遮罩后的背景亮一档
    private var cardFill: Color {
        dark ? Color(red: 0.170, green: 0.170, blue: 0.182) : Color(red: 0.992, green: 0.992, blue: 0.996)
    }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.black.opacity(Self.dimOpacity(dark: dark)))
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {}
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "waveform")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Color.vocalAccent)
                        .symbolEffect(.variableColor.iterative, options: .repeating)
                    Text(busy.title)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(2)
                }
                if !busy.detail.isEmpty {
                    Text(busy.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let p = busy.progress {
                    BusyProgressBar(value: min(max(p, 0), 1))
                } else {
                    BusyIndeterminateBar()
                }
                HStack {
                    if let p = busy.progress {
                        Text("\(Int((min(max(p, 0), 1) * 100).rounded()))%")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if busy.cancellable {
                        Button("取消", role: .cancel, action: onCancel)
                            .keyboardShortcut(.cancelAction)
                    }
                }
            }
            .padding(22)
            .frame(width: 420)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(cardFill))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(dark ? Color.white.opacity(0.13) : Color.black.opacity(0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(dark ? 0.55 : 0.22), radius: 26, y: 10)
        }
    }
}

/// 强调色的进度条（系统进度条在某些状态下不跟随强调色）
struct BusyProgressBar: View {
    let value: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))
                Capsule().fill(Color.vocalAccent)
                    .frame(width: max(6, g.size.width * value))
                    .animation(.easeOut(duration: 0.2), value: value)
            }
        }
        .frame(height: 6)
    }
}

/// 不知道进度时的进度条：一小段强调色来回滑动（系统的不确定进度条在窗口不是活动窗口时是灰的、看不出在动）
struct BusyIndeterminateBar: View {
    /// 滑过一趟的秒数
    static let period: Double = 1.6

    /// 0...1 的位置（两端放慢，来回往返）
    static func position(at t: Double) -> Double {
        let p = (t / period).truncatingRemainder(dividingBy: 2)
        let x = p < 1 ? p : 2 - p
        return x * x * (3 - 2 * x)
    }

    var body: some View {
        TimelineView(.animation) { tl in
            GeometryReader { g in
                let segW = max(36, g.size.width * 0.3)
                let x = (g.size.width - segW) * Self.position(at: tl.date.timeIntervalSinceReferenceDate)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.10))
                    Capsule().fill(Color.vocalAccent)
                        .frame(width: segW)
                        .offset(x: x)
                }
            }
        }
        .frame(height: 6)
        .accessibilityLabel("正在处理")
    }
}
