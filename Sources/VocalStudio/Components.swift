import SwiftUI
import AppKit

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
                    // 小圆角色块里的图标（和欢迎页入口卡片同一种做法）
                    Image(systemName: img)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.vocalAccent)
                        .frame(width: 20, height: 20)
                        .background(RoundedRectangle(cornerRadius: VocalStyle.radiusSmall, style: .continuous)
                            .fill(Color.vocalAccent.opacity(0.13)))
                }
                Text(title).font(.system(size: 12.5, weight: .semibold))
                if let help {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .help(help)
                }
                Spacer()
                if let isOn {
                    Toggle(title, isOn: isOn).toggleStyle(.accentSwitchOnly).controlSize(.mini)
                }
            }
            if expanded {
                VStack(alignment: .leading, spacing: 4) { content() }
                    .disabled(isOn.map { !$0.wrappedValue } ?? false)
                    .opacity(isOn.map { $0.wrappedValue ? 1 : 0.45 } ?? 1)
                    .padding(.leading, 18)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: VocalStyle.radiusCard, style: .continuous).fill(VocalStyle.cardFill))
        .overlay(RoundedRectangle(cornerRadius: VocalStyle.radiusCard, style: .continuous).strokeBorder(VocalStyle.cardStroke))
        .shadow(color: .black.opacity(0.035), radius: 1.5, y: 0.5)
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
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(color)
                    .frame(width: max(0, min(1, value)) * g.size.width)
            }
        }
        .frame(height: 5)
    }
}

extension Color {
    /// 全应用统一的强调色（默认主题：偏蓝）
    static let vocalAccent = Color(red: 0.23, green: 0.46, blue: 0.96)
    /// 强调色往靛蓝走的深色端：图标小方块的斜向渐变用
    static let vocalAccentDeep = Color(red: 0.40, green: 0.32, blue: 0.92)
    static let pitchOriginal = Color.secondary.opacity(0.55)
    /// 修音后的音高曲线：保持暖色，和蓝色音块、强调色区分开
    static let pitchCorrected = Color(red: 0.98, green: 0.45, blue: 0.35)
    static let noteBlock = Color(red: 0.36, green: 0.62, blue: 0.98)
}

// MARK: - 视觉规范（以剪辑条 / 剪辑轨为参照：圆角色块、强调色渐变、小胶囊标签）
// 圆角：胶囊里的小块 6 · 工具条按钮 7 · 分段切换外框 / 小卡片 8 · 分组框和对话框里的卡片 10。
// 工具条分两层：顶栏和播放条用 chrome，剪辑条和中间区切换条用 strip；内容区（检查器、编辑器）在它们中间。

enum VocalStyle {
    static let radiusSmall: CGFloat = 6
    static let radiusButton: CGFloat = 7
    static let radiusMedium: CGFloat = 8
    static let radiusCard: CGFloat = 10
    /// 顶栏 / 播放条上按钮的统一高度（A/B 开关、预设按钮、导出按钮对齐）
    static let toolbarControlHeight: CGFloat = 28

    /// 顶栏、播放条（最外层工具条）的底色
    static let chrome = adaptive(light: (0.988, 0.986, 0.984, 1), dark: (0.165, 0.165, 0.172, 1))
    /// 剪辑条、中间区切换条（第二层工具条）的底色
    static let strip = adaptive(light: (0.960, 0.958, 0.956, 1), dark: (0.138, 0.138, 0.145, 1))
    /// 卡片（分组框、对话框里的选项和说明）：浅色下是白卡片，深色下比底色亮一点
    static let cardFill = adaptive(light: (1, 1, 1, 0.82), dark: (1, 1, 1, 0.045))
    static let cardStroke = adaptive(light: (0, 0, 0, 0.07), dark: (1, 1, 1, 0.07))
    /// 凹进去的“槽”（时间读数、表头、分段切换的底）
    static let well = adaptive(light: (0, 0, 0, 0.045), dark: (1, 1, 1, 0.055))

    /// 强调色渐变（主按钮、播放键、开关）：上亮下深，和剪辑轨上的片段同一个方向
    static let accentGradient = LinearGradient(
        colors: [Color(red: 0.40, green: 0.62, blue: 1.0), Color.vocalAccent],
        startPoint: .top, endPoint: .bottom)

    private static func adaptive(light: (Double, Double, Double, Double), dark: (Double, Double, Double, Double)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: c.3)
        })
    }
}

/// 工具条上的普通按钮：淡灰色圆角底，悬停加深（和剪辑条的小按钮同一个样子，高一点）
struct SoftButtonStyle: ButtonStyle {
    var height: CGFloat = VocalStyle.toolbarControlHeight
    var horizontalPadding: CGFloat = 10

    func makeBody(configuration: Configuration) -> some View {
        SoftButtonBody(configuration: configuration, height: height, horizontalPadding: horizontalPadding)
    }
}

private struct SoftButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let height: CGFloat
    let horizontalPadding: CGFloat
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VocalStyle.radiusButton, style: .continuous)
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .background(shape.fill(Color.primary.opacity(fill)))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.05)))
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.4)
            .onHover { hover = $0 }
    }

    private var fill: Double {
        guard enabled else { return 0.05 }
        if configuration.isPressed { return 0.14 }
        return hover ? 0.10 : 0.06
    }
}

/// 主按钮（导出等）：强调色渐变 + 白字 + 上沿高光，窗口不在前台时也保持珊瑚色
struct AccentButtonStyle: ButtonStyle {
    var height: CGFloat = VocalStyle.toolbarControlHeight
    var horizontalPadding: CGFloat = 14

    func makeBody(configuration: Configuration) -> some View {
        AccentButtonBody(configuration: configuration, height: height, horizontalPadding: horizontalPadding)
    }
}

private struct AccentButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let height: CGFloat
    let horizontalPadding: CGFloat
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VocalStyle.radiusButton, style: .continuous)
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .background {
                shape.fill(VocalStyle.accentGradient)
                    .overlay(shape.fill(Color.black.opacity(configuration.isPressed ? 0.12 : 0)))
                    .overlay(shape.fill(Color.white.opacity(hover && enabled && !configuration.isPressed ? 0.08 : 0)))
                    .overlay(shape.strokeBorder(LinearGradient(colors: [Color.white.opacity(0.35), Color.white.opacity(0)],
                                                               startPoint: .top, endPoint: .center), lineWidth: 1))
            }
            .shadow(color: Color.vocalAccent.opacity(enabled ? 0.30 : 0), radius: 3, y: 1)
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.45)
            .onHover { hover = $0 }
    }
}

extension ButtonStyle where Self == SoftButtonStyle {
    static var soft: SoftButtonStyle { SoftButtonStyle() }
}

extension ButtonStyle where Self == AccentButtonStyle {
    static var accent: AccentButtonStyle { AccentButtonStyle() }
}

/// 分段切换（和右侧检查器的页签同一个样子）：浅灰底槽；选中项浅色下是白底、深色下是强调色淡底，
/// 外加强调色描边和文字。regular 用在工具条上（高 26），small 用在检查器的行里（高 20）。
struct AccentSegmentedControl<Value: Hashable>: View {
    struct Item {
        let value: Value
        let title: String
        var systemImage: String? = nil
    }

    enum Size { case regular, small }

    @Binding var selection: Value
    let items: [Item]
    var size: Size = .regular
    /// 每段等宽、撑满可用宽度（检查器行里用）；否则按文字宽度
    var fillsWidth = false

    @Namespace private var ns
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items.indices, id: \.self) { i in
                segment(items[i])
            }
        }
        .padding(size == .small ? 2 : 3)
        .background(RoundedRectangle(cornerRadius: size == .small ? VocalStyle.radiusSmall + 1 : VocalStyle.radiusMedium,
                                     style: .continuous)
            .fill(Color.primary.opacity(scheme == .dark ? 0.07 : 0.06)))
        .opacity(enabled ? 1 : 0.5)
    }

    private func segment(_ item: Item) -> some View {
        let on = item.value == selection
        let fontSize: CGFloat = size == .small ? 11.5 : 12
        return Button {
            guard selection != item.value else { return }
            withAnimation(.snappy(duration: 0.18)) { selection = item.value }
        } label: {
            HStack(spacing: 4) {
                if let img = item.systemImage {
                    Image(systemName: img)
                        .font(.system(size: fontSize - 1, weight: on ? .semibold : .regular))
                }
                Text(item.title)
                    .font(.system(size: fontSize, weight: on ? .semibold : .regular))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(on ? Color.vocalAccent : Color.secondary)
            .padding(.horizontal, size == .small ? 8 : 11)
            .frame(maxWidth: fillsWidth ? .infinity : nil)
            .frame(height: size == .small ? 20 : 26)
            .background {
                if on {
                    SegmentSelectionBackground(radius: VocalStyle.radiusSmall, dark: scheme == .dark)
                        .matchedGeometryEffect(id: "selection", in: ns)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// 分段切换 / 检查器页签里选中那一段的底
struct SegmentSelectionBackground: View {
    var radius: CGFloat = VocalStyle.radiusSmall
    let dark: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(dark ? Color.vocalAccent.opacity(0.20) : Color.white)
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .stroke(Color.vocalAccent.opacity(dark ? 0.45 : 0.55), lineWidth: 1))
            .shadow(color: .black.opacity(dark ? 0 : 0.08), radius: 1.5, y: 0.5)
    }
}

/// 开关：打开是强调色渐变、关闭是灰色，窗口不在前台时也一眼看得出开没开。
/// 大小跟 controlSize（mini 26×15，small 31×18，其余 38×22）。showsLabel = false 时只画开关（相当于 labelsHidden）。
struct AccentSwitchToggleStyle: ToggleStyle {
    var showsLabel = true

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            if showsLabel { configuration.label }
            AccentSwitchTrack(isOn: configuration.$isOn)
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

extension ToggleStyle where Self == AccentSwitchToggleStyle {
    /// 标题 + 开关
    static var accentSwitch: AccentSwitchToggleStyle { AccentSwitchToggleStyle() }
    /// 只有开关（标题只给辅助功能读）
    static var accentSwitchOnly: AccentSwitchToggleStyle { AccentSwitchToggleStyle(showsLabel: false) }
}

private struct AccentSwitchTrack: View {
    @Binding var isOn: Bool
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let h: CGFloat = controlSize == .mini ? 15 : (controlSize == .small ? 18 : 22)
        let w: CGFloat = (h * 1.72).rounded()
        let knob = h - 4
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule()
                .fill(isOn ? AnyShapeStyle(VocalStyle.accentGradient)
                           : AnyShapeStyle(Color.primary.opacity(scheme == .dark ? 0.22 : 0.15)))
            Circle()
                .fill(Color.white)
                .shadow(color: .black.opacity(0.28), radius: 1, y: 0.5)
                .frame(width: knob, height: knob)
                .padding(2)
        }
        .frame(width: w, height: h)
        .overlay(Capsule().strokeBorder(Color.black.opacity(isOn ? 0.05 : 0.08), lineWidth: 0.5))
        .opacity(enabled ? 1 : 0.45)
        .contentShape(Capsule())
        .onTapGesture {
            guard enabled else { return }
            withAnimation(.snappy(duration: 0.16)) { isOn.toggle() }
        }
    }
}

/// 对话框的标题区：强调色渐变的圆角图标 + 标题 + 一句说明（欢迎页图标的小号版）
struct SheetHeader: View {
    let systemImage: String
    let title: String
    var subtitle: String? = nil
    /// 说明只占一行、太长时中间省略（例如文件名）
    var subtitleSingleLine = false

    var body: some View {
        HStack(alignment: subtitle == nil ? .center : .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(LinearGradient(colors: [Color.vocalAccent, Color.vocalAccentDeep],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 36, height: 36)
            .shadow(color: Color.vocalAccent.opacity(0.3), radius: 5, y: 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                if let subtitle {
                    if subtitleSingleLine {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}
