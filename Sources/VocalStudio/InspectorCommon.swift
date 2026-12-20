import SwiftUI
import VocalCore
import VocalDSP

// 【F 负责】检查器各页共用的小控件：页说明、实时表读取、增益衰减条、声像滑杆、两端标注滑杆等。

// MARK: - 预览用的表头数据（调试截图时注入，平时为 nil，读真实的 playback.meters()）

private struct InspectorPreviewMetersKey: EnvironmentKey {
    static let defaultValue: MixMeters? = nil
}

extension EnvironmentValues {
    var inspectorPreviewMeters: MixMeters? {
        get { self[InspectorPreviewMetersKey.self] }
        set { self[InspectorPreviewMetersKey.self] = newValue }
    }
}

/// 以 30 Hz 读取实时表头，把结果交给内容视图
struct InspectorLiveMeters<Content: View>: View {
    let state: AppState
    @ViewBuilder var content: (MixMeters) -> Content
    @Environment(\.inspectorPreviewMeters) private var preview

    var body: some View {
        if let preview {
            content(preview)
        } else {
            TimelineView(.periodic(from: .now, by: 1.0 / 30)) { _ in
                content(state.playback.meters())
            }
        }
    }
}

// MARK: - 页说明

struct InspectorPageHeader: View {
    let tab: InspectorTab

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: tab.systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.vocalAccent)
            Text(Self.text(for: tab))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 2)
    }

    static func text(for tab: InspectorTab) -> String {
        switch tab {
        case .pitch: return "把唱偏的音拉准，同时保留颤音、滑音和自然的起音收尾。"
        case .tone: return "调人声的明暗、厚薄和颗粒感：先按录音匹配音色、切掉低频杂音，再用均衡修形，最后加点质感。"
        case .dynamics: return "管音量的起伏：不唱时压低底噪，轻声抬一点、太响压一点，再收掉齿音和刺耳的高音。"
        case .space: return "给人声加空间：近场房间让它不发干，主混响和延迟营造余音；“唱歌时避让”能让唱的时候湿声收一点，不糊字。"
        case .mix: return "人声和伴奏的音量平衡、唱歌时伴奏让位，以及整首歌的最终响度（导出也按这里）。"
        }
    }
}

// MARK: - 实时增益衰减条

/// 一行实时表：标题 + 条 + 数值。value 为正数 dB。
struct InspectorGRRow: View {
    let title: String
    let valueDb: Float
    var maxDb: Double = 12
    var color: Color = .orange
    /// 显示的符号：衰减用 “−”，抬升用 “+”
    var sign: String = "−"
    var titleWidth: CGFloat = 76

    var body: some View {
        let v = Double(max(0, valueDb.isFinite ? valueDb : 0))
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: titleWidth, alignment: .leading)
            LevelBar(value: v / maxDb, color: color)
            Text(Self.text(v, sign: sign))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(v < 0.05 ? .secondary : .primary)
                .frame(width: 62, alignment: .trailing)
        }
        .frame(height: 18)
    }

    /// 表右边的数值：“−3.2 dB”（衰减）/“+1.4 dB”（抬升）/“0.0 dB”
    static func text(_ v: Double, sign: String) -> String {
        guard v.isFinite, v >= 0.05 else { return "0.0 dB" }
        return sign + String(format: "%.1f dB", v)
    }
}

// MARK: - 声像滑杆（显示 “左 30 / 居中 / 右 30”）

struct InspectorPanSlider: View {
    let title: String
    @Binding var value: Double
    var help: String? = nil
    @State private var dragging = false
    @Environment(\.editGesture) private var gesture

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 76, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { value = 0 }
                .help((help ?? "") + "（双击标题回到正中间）")
            Slider(value: Binding(get: { min(max(value, -1), 1) }, set: { v in
                value = abs(v) < 0.03 ? 0 : v
            }), in: -1...1, onEditingChanged: { on in
                guard on != dragging else { return }
                dragging = on
                gesture.changed(on)
            })
            .controlSize(.small)
            Text(Self.label(value))
                .font(.system(size: 11).monospacedDigit())
                .frame(width: 62, alignment: .trailing)
        }
        .frame(height: 22)
        .modifier(EditGestureTracker(active: $dragging))
    }

    static func label(_ v: Double) -> String {
        guard v.isFinite else { return "—" }                     // Int(NaN/∞) 会崩溃
        let n = Int((min(abs(v), 1) * 100).rounded())
        if n == 0 { return "居中" }
        return v < 0 ? "左 \(n)" : "右 \(n)"
    }
}

// MARK: - 两端带文字的滑杆（例如 颗粒 ↔ 温暖）

struct InspectorBalanceSlider: View {
    let title: String
    @Binding var value: Double          // 0...1
    let leftLabel: String
    let rightLabel: String
    var defaultValue: Double? = nil
    var help: String? = nil
    @State private var dragging = false
    @Environment(\.editGesture) private var gesture

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 76, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { if let d = defaultValue { value = d } }
                .help((help ?? "") + (defaultValue != nil ? "（双击标题恢复默认）" : ""))
            Text(leftLabel)
                .font(.system(size: 10.5))
                .foregroundStyle(value < 0.5 ? .primary : .tertiary)
                .lineLimit(1)
                .fixedSize()
            Slider(value: Binding(get: { min(max(value, 0), 1) }, set: { value = $0 }), in: 0...1, onEditingChanged: { on in
                guard on != dragging else { return }
                dragging = on
                gesture.changed(on)
            })
                .controlSize(.small)
            Text(rightLabel)
                .font(.system(size: 10.5))
                .foregroundStyle(value > 0.5 ? .primary : .tertiary)
                .lineLimit(1)
                .fixedSize()
        }
        .frame(height: 22)
        .modifier(EditGestureTracker(active: $dragging))
    }
}

// MARK: - 一行开关（标题 + 说明 + 开关）

struct InspectorToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    var help: String? = nil

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let help {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .help(help)
            }
            Spacer(minLength: 4)
            Toggle("", isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
        }
        .frame(height: 22)
    }
}

// MARK: - 小的分组小标题（SectionBox 内再分组）

struct InspectorSubHeading: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.tertiary)
            .padding(.top, 4)
    }
}

// MARK: - 编号圆点（检查器与曲线节点同色、同编号）

struct EQBandDot: View {
    let index: Int
    var enabled: Bool = true
    var size: CGFloat = 16

    var body: some View {
        let c = EQPalette.color(index)
        ZStack {
            Circle().fill(enabled ? c : c.opacity(0.0))
            Circle().stroke(c, lineWidth: enabled ? 0 : 1.5)
            Text("\(index + 1)")
                .font(.system(size: size * 0.6, weight: .bold, design: .rounded))
                .foregroundStyle(enabled ? Color.white : c)
        }
        .frame(width: size, height: size)
    }
}

// MARK: - 预设名

extension AppState {
    /// 当前预设的显示名（没有预设时为“自定义”）
    var inspectorPresetName: String {
        guard let id = currentPresetID else { return "自定义" }
        if let p = presets.first(where: { $0.id == id }) { return p.name }
        if let p = PresetLibrary.builtIn.first(where: { $0.id == id }) { return p.name }
        return id
    }

    /// 工程采样率（无工程时 44.1 kHz）
    var eqSampleRate: Double {
        let sr = project?.sampleRate ?? 44100
        return sr > 0 ? sr : 44100
    }
}

// MARK: - “怎么调”小贴士（每页底部）

struct InspectorTipsBox: View {
    let title: String
    let tips: [(icon: String, text: String)]

    /// 不让“1–2 dB”“10 kHz”这类数字和单位在换行处被拆开
    static func keepNumbersTogether(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "–", with: "\u{2060}–\u{2060}")
        for unit in [" dB", " Hz", " kHz", " ms", " 秒"] {
            t = t.replacingOccurrences(of: unit, with: "\u{00A0}" + unit.dropFirst())
        }
        return t
    }

    var body: some View {
        SectionBox(title: title, systemImage: "lightbulb") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(tips.enumerated()), id: \.offset) { _, tip in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: tip.icon)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                        Text(Self.keepNumbersTogether(tip.text))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}
