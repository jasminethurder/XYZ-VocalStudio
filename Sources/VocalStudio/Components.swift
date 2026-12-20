import SwiftUI

// 共用控件（所有面板统一用这些，保证外观和交互一致）。可以新增控件，已有签名不要改。

// MARK: - 拖动手势分组（一次拖动 = 一步撤销）

/// 滑杆/曲线节点等“连续拖动”开始、结束时要调用的动作。由 ContentView 注入（state.beginEditGesture / endEditGesture），
/// 控件里用 @Environment(\.editGesture) 读取；没有注入时什么也不做（例如调试截图）。
struct EditGestureActions {
    var begin: () -> Void = {}
    var end: () -> Void = {}

    /// 按 Slider 的 onEditingChanged 语义转发：true = 开始拖，false = 松手
    func changed(_ editing: Bool) { editing ? begin() : end() }
}

private struct EditGestureKey: EnvironmentKey {
    static let defaultValue = EditGestureActions()
}

extension EnvironmentValues {
    var editGesture: EditGestureActions {
        get { self[EditGestureKey.self] }
        set { self[EditGestureKey.self] = newValue }
    }
}

/// 记录一个控件自己是否处在拖动中，保证 begin/end 成对（控件在拖动中途消失时也会补上 end）
struct EditGestureTracker: ViewModifier {
    @Environment(\.editGesture) private var gesture
    @Binding var active: Bool

    func body(content: Content) -> some View {
        content.onDisappear {
            if active { active = false; gesture.end() }
        }
    }
}

// MARK: - 数值格式

enum ValueFormat {
    /// 统一的数值 + 单位显示：数字和字母/中文单位之间空一格（“90 Hz”“−4.0 dB”“60 ms”“12 音分”），
    /// 百分号和比例不空格（“55%”“2.2:1”）；Hz 到 1000 以上自动换成 kHz（“1.75 kHz”“12.0 kHz”）。
    /// 负号统一用“−”（和“+”等宽，和频响曲线、表头上的写法一致）；signed = true（可正可负的参数，如增益）时正数带“+”。
    static func string(_ v: Double, unit rawUnit: String, decimals: Int, signed: Bool = false) -> String {
        let unit = rawUnit.trimmingCharacters(in: .whitespaces)
        let d = max(0, decimals)
        if unit == "Hz" && abs(v) >= 1000 {
            let k = v / 1000
            return String(format: abs(k) >= 10 ? "%.1f kHz" : "%.2f kHz", k)
        }
        var s = String(format: "%.\(d)f", v)
        if s.hasPrefix("-") {
            s.removeFirst()
            if (Double(s) ?? 0) != 0 { s = "−" + s }                  // 不显示 “−0.0”
        } else if signed, (Double(s) ?? 0) != 0 {
            s = "+" + s
        }
        if unit.isEmpty { return s }
        if unit == "%" || unit.hasPrefix(":") { return s + unit }
        return s + " " + unit
    }

    /// 只有数字、没有单位（表头刻度“−60”、响度读数“−11.6”、目标响度按钮“−14”）：负号同样用“−”
    static func number(_ v: Double, decimals: Int, signed: Bool = false) -> String {
        string(v, unit: "", decimals: decimals, signed: signed)
    }

    /// 把输入框里的文字解析成数值：允许逗号小数点、带单位（“90 Hz”“-3dB”），Hz 允许 “1.5k”“2 kHz”
    static func parse(_ text: String, unit rawUnit: String) -> Double? {
        let unit = rawUnit.trimmingCharacters(in: .whitespaces)
        var t = text.replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "，", with: ".")
            .replacingOccurrences(of: "−", with: "-")
            .trimmingCharacters(in: .whitespaces)
        var scale = 1.0
        let lower = t.lowercased()
        if unit == "Hz" {
            if lower.hasSuffix("khz") { t = String(t.dropLast(3)); scale = 1000 }
            else if lower.hasSuffix("k") { t = String(t.dropLast(1)); scale = 1000 }
            else if lower.hasSuffix("hz") { t = String(t.dropLast(2)) }
        } else if !unit.isEmpty, t.hasSuffix(unit) {
            t = String(t.dropLast(unit.count))
        } else if !unit.isEmpty, lower.hasSuffix(unit.lowercased()) {
            t = String(t.dropLast(unit.count))
        }
        t = t.trimmingCharacters(in: .whitespaces)
        guard let v = Double(t), v.isFinite else { return nil }
        return v * scale
    }
}

/// 参数滑杆：标题 + 滑杆 + 数值（点数值可直接输入，双击标题恢复默认值）。
/// 拖动滑杆时会通知 onEditingChanged，并自动用环境里的 editGesture 把整次拖动合并成一步撤销。
struct ParamSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var unit: String = ""
    var decimals: Int = 1
    var logarithmic: Bool = false
    var defaultValue: Double? = nil
    var help: String? = nil
    /// 显示倍数（例如 0...1 显示成 0...100%：displayScale = 100, unit = "%"）
    var displayScale: Double = 1
    var titleWidth: CGFloat = 76
    /// 开始拖（true）/ 松手（false）时额外通知调用方（可选）
    var onEditingChanged: ((Bool) -> Void)? = nil

    @State private var editing = false
    @State private var text = ""
    @State private var dragging = false
    @FocusState private var focused: Bool
    @Environment(\.editGesture) private var gesture

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: titleWidth, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { if let d = defaultValue { value = d } }
                .help(help.map { $0 + (defaultValue != nil ? "（双击标题恢复默认）" : "") } ?? (defaultValue != nil ? "双击标题恢复默认" : ""))
            Slider(value: normalized, in: 0...1, onEditingChanged: sliderEditingChanged)
                .controlSize(.small)
            valueLabel
                .frame(width: 62, alignment: .trailing)
        }
        .frame(height: 22)
        .modifier(EditGestureTracker(active: $dragging))
    }

    private func sliderEditingChanged(_ on: Bool) {
        guard on != dragging else { return }
        dragging = on
        gesture.changed(on)
        onEditingChanged?(on)
    }

    @ViewBuilder private var valueLabel: some View {
        if editing {
            TextField("", text: $text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11).monospacedDigit())
                .multilineTextAlignment(.trailing)
                .focused($focused)
                .onSubmit(commit)
                .onExitCommand { editing = false }
                .onChange(of: focused) { _, f in if !f { commit() } }
                .onAppear { focused = true }
        } else {
            Text(formatted)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .contentShape(Rectangle())
                .onTapGesture {
                    text = String(format: "%.\(decimals)f", value * displayScale)
                    editing = true
                }
                .help("点一下可以直接输入数值")
        }
    }

    private var formatted: String {
        ValueFormat.string(value * displayScale, unit: unit, decimals: decimals,
                           signed: range.lowerBound < 0 && range.upperBound > 0)
    }

    private func commit() {
        guard editing else { return }
        if let v = ValueFormat.parse(text, unit: unit) {
            value = min(max(v / displayScale, range.lowerBound), range.upperBound)
        }
        editing = false
    }

    private var normalized: Binding<Double> {
        Binding(
            get: {
                let v = min(max(value, range.lowerBound), range.upperBound)
                if logarithmic, range.lowerBound > 0 {
                    return log(v / range.lowerBound) / log(range.upperBound / range.lowerBound)
                }
                return (v - range.lowerBound) / (range.upperBound - range.lowerBound)
            },
            set: { n in
                let v: Double
                if logarithmic, range.lowerBound > 0 {
                    v = range.lowerBound * pow(range.upperBound / range.lowerBound, n)
                } else {
                    v = range.lowerBound + n * (range.upperBound - range.lowerBound)
                }
                value = v
            }
        )
    }
}

/// 百分比滑杆（值域 0...1，显示 0...100%）
struct PercentSlider: View {
    let title: String
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    var defaultValue: Double? = nil
    var help: String? = nil
    var body: some View {
        ParamSlider(title: title, value: $value, range: range, unit: "%", decimals: 0,
                    defaultValue: defaultValue, help: help, displayScale: 100)
    }
}

/// 分组框：标题栏带开关和说明，内容可折叠
struct SectionBox<Content: View>: View {
    let title: String
    var systemImage: String? = nil
    var isOn: Binding<Bool>? = nil
    var help: String? = nil
    @ViewBuilder var content: () -> Content
    @State private var expanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button { withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() } } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                }
                .buttonStyle(.plain)
                if let img = systemImage {
                    Image(systemName: img).font(.system(size: 11)).foregroundStyle(Color.vocalAccent)
                }
                Text(title).font(.system(size: 12, weight: .semibold))
                if let help {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .help(help)
                }
                Spacer()
                if let isOn {
                    Toggle("", isOn: isOn).toggleStyle(.switch).controlSize(.mini).labelsHidden()
                }
            }
            if expanded {
                VStack(alignment: .leading, spacing: 4) { content() }
                    .disabled(isOn.map { !$0.wrappedValue } ?? false)
                    .opacity(isOn.map { $0.wrappedValue ? 1 : 0.45 } ?? 1)
                    .padding(.leading, 18)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.07)))
    }
}

/// 分组框里可以折叠的“更多”：默认收起，只露出一行（标题 + 收起时的当前值摘要），点一下展开。
/// 放不常用的参数（例如底噪压低的保持/释放/比例），让普通用户一眼只看到最重要的两三个。
struct MoreDisclosure<Content: View>: View {
    var title: String = "更多"
    /// 收起时在标题后面显示的当前值（例如“保持 80 ms · 释放 200 ms”），放不下时截断
    var summary: String? = nil
    @ViewBuilder var content: () -> Content
    /// nil = 用户还没点过，按环境默认（平时收起；调试截图可以注入展开）
    @State private var expanded: Bool? = nil
    @Environment(\.moreDisclosureExpandedByDefault) private var expandedByDefault

    private var isExpanded: Bool { expanded ?? expandedByDefault }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded = !isExpanded }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 10)
                    Text(title)
                        .font(.system(size: 11, weight: .medium))
                        .fixedSize()
                    if !isExpanded, let summary, !summary.isEmpty {
                        Text(summary)
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .frame(height: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "收起" : "展开更多参数")
            if isExpanded {
                VStack(alignment: .leading, spacing: 4) { content() }
            }
        }
    }
}

private struct MoreDisclosureExpandedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// “更多”默认是否展开（平时 false；调试截图里设成 true 以便检查展开后的排版）
    var moreDisclosureExpandedByDefault: Bool {
        get { self[MoreDisclosureExpandedKey.self] }
        set { self[MoreDisclosureExpandedKey.self] = newValue }
    }
}

/// 灰色的小号说明文字
struct HintText: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// 水平增益衰减/电平条
struct LevelBar: View {
    var value: Double            // 0...1
    var color: Color = .vocalAccent
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.08))
                RoundedRectangle(cornerRadius: 2).fill(color)
                    .frame(width: max(0, min(1, value)) * g.size.width)
            }
        }
        .frame(height: 5)
    }
}

extension Color {
    /// 全应用统一的强调色
    static let vocalAccent = Color(red: 0.98, green: 0.45, blue: 0.35)
    static let pitchOriginal = Color.secondary.opacity(0.55)
    static let pitchCorrected = Color(red: 0.98, green: 0.45, blue: 0.35)
    static let noteBlock = Color(red: 0.36, green: 0.62, blue: 0.98)
}
