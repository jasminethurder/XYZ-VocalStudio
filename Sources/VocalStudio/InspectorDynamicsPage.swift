import SwiftUI
import VocalDSP

// 【F 负责】检查器“动态”页：底噪压低、轻声提升、压缩（带增益衰减表和压缩曲线）、齿音控制、刺耳控制。

struct InspectorDynamicsPage: View {
    @Bindable var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            NoiseGateSection(state: state)
            levelerSection
            compressorSection
            deEsserSection
            harshnessSection
            InspectorTipsBox(title: "怎么调", tips: [
                ("speaker.zzz", "不唱的地方听得到嘶嘶声、伴奏残留或口水声：打开底噪压低。字尾被吃掉了就把阈值调低一点。"),
                ("arrow.up.and.down", "主歌轻、副歌响差太多：先开轻声提升，再让压缩平时压 2–4 dB。"),
                ("gauge.with.needle", "看“正在压缩”的条：大部分时候在 2–5 dB 之间比较自然，一直很满就是压多了。"),
                ("waveform", "听起来扁、没劲：把起始调慢一点（15–30 ms），或者降低比例。"),
                ("mouth", "齿音控制压太多会像漏风；“正在压齿音”只在“丝、是”时动一下就对了。"),
            ])
        }
    }

    // MARK: 轻声提升

    private var levelerSection: some View {
        let d = LevelerSettings()
        return SectionBox(title: "轻声提升", systemImage: "arrow.up.forward",
                          isOn: $state.mixSettings.vocal.leveler.enabled,
                          help: "唱得轻的地方自动抬一点，响的地方不动。让主歌的轻声和副歌的高音音量更接近，又不会把声音压扁。") {
            ParamSlider(title: "起抬电平", value: $state.mixSettings.vocal.leveler.thresholdDb, range: -40 ... -10,
                        unit: " dB", decimals: 1, defaultValue: d.thresholdDb,
                        help: "比这个电平轻的歌声才会被抬。越高，被抬的部分越多。")
            ParamSlider(title: "最多抬升", value: $state.mixSettings.vocal.leveler.maxBoostDb, range: 0...8,
                        unit: " dB", decimals: 1, defaultValue: d.maxBoostDb,
                        help: "轻声最多抬多少。2 dB 左右很自然，太多会把气声和底噪也抬起来。")
            ParamSlider(title: "静音门限", value: $state.mixSettings.vocal.leveler.gateDb, range: -70 ... -35,
                        unit: " dB", decimals: 0, defaultValue: d.gateDb,
                        help: "比这个还小的声音当作没在唱（底噪、呼吸），不抬。")
            InspectorLiveMeters(state: state) { m in
                InspectorGRRow(title: "正在抬升", valueDb: m.levelerBoostDb, maxDb: 8,
                               color: Color(red: 0.36, green: 0.75, blue: 0.45), sign: "+")
            }
        }
    }

    // MARK: 压缩

    private var compressorSection: some View {
        let d = CompressorSettings()
        return SectionBox(title: "压缩", systemImage: "rectangle.compress.vertical",
                          isOn: $state.mixSettings.vocal.compressor.enabled,
                          help: "让音量起伏更平稳，声音更靠前、更紧凑。比例 2–3、衰减 2–5 dB 是比较自然的用法。") {
            CompressorCurveView(settings: state.mixSettings.vocal.compressor)
                .frame(height: 92)
                .padding(.bottom, 2)
            ParamSlider(title: "阈值", value: $state.mixSettings.vocal.compressor.thresholdDb, range: -50...0,
                        unit: " dB", decimals: 1, defaultValue: d.thresholdDb,
                        help: "超过这个电平才开始压。越低，被压的部分越多。")
            ParamSlider(title: "比例", value: $state.mixSettings.vocal.compressor.ratio, range: 1...20,
                        unit: ":1", decimals: 1, logarithmic: true, defaultValue: d.ratio,
                        help: "超出阈值的部分压成几分之一。2–3 比较自然，8 以上就压得很死了。")
            ParamSlider(title: "起始", value: $state.mixSettings.vocal.compressor.attackMs, range: 0.1...100,
                        unit: " ms", decimals: 1, logarithmic: true, defaultValue: d.attackMs,
                        help: "声音变大后多快开始压。慢一点能保留字头的力度，快一点更平稳。")
            ParamSlider(title: "释放", value: $state.mixSettings.vocal.compressor.releaseMs, range: 10...1000,
                        unit: " ms", decimals: 0, logarithmic: true, defaultValue: d.releaseMs,
                        help: "声音变小后多快松开。太快会忽大忽小，太慢会一直被压着。")
            ParamSlider(title: "拐点", value: $state.mixSettings.vocal.compressor.kneeDb, range: 0...18,
                        unit: " dB", decimals: 1, defaultValue: d.kneeDb,
                        help: "在阈值附近是慢慢开始压（大）还是一下子压（小）。大一点听起来更自然。")
            ParamSlider(title: "补偿增益", value: $state.mixSettings.vocal.compressor.makeupDb, range: 0...24,
                        unit: " dB", decimals: 1, defaultValue: d.makeupDb,
                        help: "压完以后整体补回来的音量。母带的自动响度会再统一调整，这里一般不用太多。")
            InspectorLiveMeters(state: state) { m in
                InspectorGRRow(title: "正在压缩", valueDb: m.compressorGRDb, maxDb: 12, color: .orange)
            }
        }
    }

    // MARK: 齿音控制

    private var deEsserSection: some View {
        let d = DeEsserSettings()
        return SectionBox(title: "齿音控制", systemImage: "mouth",
                          isOn: $state.mixSettings.vocal.deEsser.enabled,
                          help: "压住“丝、是、轻、七”这类字里刺耳的嘶嘶声。只在齿音出现的一瞬间压，平时不动。") {
            ParamSlider(title: "起始频率", value: $state.mixSettings.vocal.deEsser.frequency, range: 3000...10000,
                        unit: "Hz", decimals: 0, logarithmic: true, defaultValue: d.frequency,
                        help: "从多高的频率开始算齿音。女声一般 6–8 kHz，男声 4–6 kHz。")
            ParamSlider(title: "阈值", value: $state.mixSettings.vocal.deEsser.thresholdDb, range: -50...0,
                        unit: " dB", decimals: 1, defaultValue: d.thresholdDb,
                        help: "齿音超过这个电平才压。越低压得越勤。")
            ParamSlider(title: "最多衰减", value: $state.mixSettings.vocal.deEsser.maxReductionDb, range: 0...12,
                        unit: " dB", decimals: 1, defaultValue: d.maxReductionDb,
                        help: "最多压掉多少。高频提亮得多时要给大一些（内置预设用 12 dB，只在出现齿音的瞬间压，元音不受影响）；压得太狠会像漏风、大舌头。")
            InspectorLiveMeters(state: state) { m in
                InspectorGRRow(title: "正在压齿音", valueDb: m.deEsserGRDb, maxDb: 12,
                               color: Color(red: 0.36, green: 0.62, blue: 0.98))
            }
        }
    }

    // MARK: 刺耳控制

    private var harshnessSection: some View {
        let d = HarshnessSettings()
        return SectionBox(title: "刺耳控制", systemImage: "waveform.badge.minus",
                          isOn: $state.mixSettings.vocal.harshness.enabled,
                          help: "唱高音或用力时 2–4 kHz 容易发尖刺耳。这里只在这段突出时压下去，平时不动，比直接用均衡削更自然。") {
            ParamSlider(title: "频段下限", value: $state.mixSettings.vocal.harshness.lowHz, range: 800...6000,
                        unit: "Hz", decimals: 0, logarithmic: true, defaultValue: d.lowHz,
                        help: "要管的频段从这里开始。")
            ParamSlider(title: "频段上限", value: $state.mixSettings.vocal.harshness.highHz, range: 1500...10000,
                        unit: "Hz", decimals: 0, logarithmic: true, defaultValue: d.highHz,
                        help: "要管的频段到这里为止。")
            ParamSlider(title: "阈值", value: $state.mixSettings.vocal.harshness.thresholdDb, range: -50...0,
                        unit: " dB", decimals: 1, defaultValue: d.thresholdDb,
                        help: "这一段超过这个电平才压。越低压得越勤。")
            ParamSlider(title: "最多衰减", value: $state.mixSettings.vocal.harshness.maxReductionDb, range: 0...8,
                        unit: " dB", decimals: 1, defaultValue: d.maxReductionDb,
                        help: "最多压掉多少。1–3 dB 就能明显柔和，太多会发闷。")
            if state.mixSettings.vocal.harshness.lowHz >= state.mixSettings.vocal.harshness.highHz {
                Label("下限要比上限低", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }
            InspectorLiveMeters(state: state) { m in
                InspectorGRRow(title: "正在压刺耳", valueDb: m.harshnessGRDb, maxDb: 8,
                               color: Color(red: 0.64, green: 0.46, blue: 0.96))
            }
        }
    }
}

// MARK: - 底噪压低（动态页最上面）

/// 底噪压低：开关、阈值、最多压低，“更多”里放保持/释放/比例/唱起恢复，带实时衰减表。
/// 参数表界面和测试共用（P2_NoiseGateControlTests 按这张表逐个检查绑定和撤销）。
struct NoiseGateSection: View {
    @Bindable var state: AppState

    /// 一个滑杆：标题、对应的字段、范围、显示格式、说明
    struct Param: Identifiable {
        let title: String
        let keyPath: WritableKeyPath<NoiseGateSettings, Double>
        let range: ClosedRange<Double>
        let unit: String
        let decimals: Int
        var logarithmic: Bool = false
        let help: String
        var id: String { title }
    }

    static let title = "底噪压低"
    static let help = "人声停顿处的嘶嘶声、伴奏分离残留、口水声，在不唱的时候自动压低；一唱起来马上恢复，不影响歌声本身。"
    static let hint = "不唱的时候把分离残留、底噪和口水声压下去，唱的时候不起作用。阈值太高会吃掉轻声的字尾。"
    /// 实时衰减表的满格（= “最多压低”的上限，和同页其他表一样按参数上限画）
    static let meterMaxDb: Double = 24
    static let meterColor = Color(red: 0.22, green: 0.70, blue: 0.70)

    /// 一直显示的两个
    static let mainParams: [Param] = [
        Param(title: "阈值", keyPath: \.thresholdDb, range: -75 ... -30, unit: " dB", decimals: 1,
              help: "比这个电平还轻的声音当作“没在唱”，往下压。字尾、轻声被吃掉了就调低一点；停顿处还有杂音就调高一点。"),
        Param(title: "最多压低", keyPath: \.rangeDb, range: 0...24, unit: " dB", decimals: 1,
              help: "不唱的地方最多压低多少。6–12 dB 就很干净；压太多，停顿处会突然“死寂”，反而不自然。"),
    ]

    /// 收在“更多”里的
    static let moreParams: [Param] = [
        Param(title: "保持", keyPath: \.holdMs, range: 0...300, unit: " ms", decimals: 0,
              help: "声音变轻以后先等这么久再开始压，不会切掉字尾和换气的自然收尾。"),
        Param(title: "释放", keyPath: \.releaseMs, range: 20...1000, unit: " ms", decimals: 0, logarithmic: true,
              help: "开始压以后，多快压到最低。慢一点听不出“一下子没了”。"),
        Param(title: "比例", keyPath: \.ratio, range: 1...4, unit: ":1", decimals: 1,
              help: "低于阈值以后压得多狠：2 表示每再低 1 dB 就多压 1 dB；越大越像一刀切。"),
        Param(title: "唱起恢复", keyPath: \.attackMs, range: 0.5...20, unit: " ms", decimals: 1, logarithmic: true,
              help: "重新唱起来时多快恢复原来的音量。太慢会吃掉字头，一般 1–5 ms。"),
    ]

    static var allParams: [Param] { mainParams + moreParams }

    /// 开关的绑定（和同页其他段落一样直接绑到 state.mixSettings）
    var enabledBinding: Binding<Bool> { $state.mixSettings.vocal.noiseGate.enabled }

    /// 某个滑杆的绑定
    func binding(_ p: Param) -> Binding<Double> {
        $state.mixSettings.vocal.noiseGate[dynamicMember: p.keyPath]
    }

    /// “更多”收起时显示的当前值
    static func moreSummary(_ g: NoiseGateSettings) -> String {
        moreParams.prefix(3).map { p in
            p.title + " " + ValueFormat.string(g[keyPath: p.keyPath], unit: p.unit, decimals: p.decimals)
        }.joined(separator: " · ")
    }

    var body: some View {
        let d = NoiseGateSettings()
        SectionBox(title: Self.title, systemImage: "speaker.zzz", isOn: enabledBinding, help: Self.help) {
            HintText(Self.hint).padding(.bottom, 2)
            ForEach(Self.mainParams) { p in slider(p, d) }
            MoreDisclosure(title: "更多", summary: Self.moreSummary(state.mixSettings.vocal.noiseGate)) {
                ForEach(Self.moreParams) { p in slider(p, d) }
            }
            if state.mixSettings.vocal.noiseGate.rangeDb < 0.05 {
                Label("“最多压低”是 0，现在不起作用", systemImage: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            InspectorLiveMeters(state: state) { m in
                InspectorGRRow(title: "正在压低", valueDb: m.noiseGateGRDb, maxDb: Self.meterMaxDb, color: Self.meterColor)
            }
        }
    }

    private func slider(_ p: Param, _ d: NoiseGateSettings) -> some View {
        ParamSlider(title: p.title, value: binding(p), range: p.range, unit: p.unit, decimals: p.decimals,
                    logarithmic: p.logarithmic, defaultValue: d[keyPath: p.keyPath], help: p.help)
    }
}

// MARK: - 压缩曲线小图（输入电平 → 输出电平，软拐点）

struct CompressorCurveView: View {
    let settings: CompressorSettings
    @Environment(\.colorScheme) private var scheme

    private static let lo: Double = -60
    private static let hi: Double = 0

    /// 压缩器静态曲线（软拐点公式），不含补偿增益
    static func output(_ x: Double, _ s: CompressorSettings) -> Double {
        let t = s.thresholdDb, r = max(s.ratio, 1), w = max(s.kneeDb, 0)
        let over = x - t
        if w > 0 && abs(over) <= w / 2 {
            return x + (1 / r - 1) * pow(over + w / 2, 2) / (2 * w)
        }
        return over <= 0 ? x : t + over / r
    }

    /// 曲线左上角的说明（“阈值 −18 dB · 比例 1.5:1”，负号用“−”）
    static func caption(_ s: CompressorSettings) -> String {
        "阈值 " + ValueFormat.string(s.thresholdDb, unit: " dB", decimals: 0)
            + " · 比例 " + ValueFormat.string(s.ratio, unit: ":1", decimals: 1)
    }

    var body: some View {
        Canvas { ctx, size in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)
            let lo = Self.lo, hi = Self.hi
            func px(_ db: Double) -> CGFloat { rect.minX + rect.width * CGFloat((db - lo) / (hi - lo)) }
            func py(_ db: Double) -> CGFloat { rect.maxY - rect.height * CGFloat((min(max(db, lo), hi + 6) - lo) / (hi - lo)) }

            let bg = RoundedRectangle(cornerRadius: 5).path(in: rect)
            ctx.fill(bg, with: .color(Color.primary.opacity(scheme == .dark ? 0.05 : 0.035)))
            ctx.stroke(bg, with: .color(Color.primary.opacity(0.08)), lineWidth: 1)

            var c = ctx
            c.clip(to: bg)
            // 网格（每 12 dB）
            for db in stride(from: lo + 12, to: hi, by: 12) {
                var g = Path()
                g.move(to: CGPoint(x: px(db), y: rect.minY)); g.addLine(to: CGPoint(x: px(db), y: rect.maxY))
                g.move(to: CGPoint(x: rect.minX, y: py(db))); g.addLine(to: CGPoint(x: rect.maxX, y: py(db)))
                c.stroke(g, with: .color(Color.primary.opacity(0.06)), lineWidth: 0.5)
            }
            // 1:1 参考线
            var diag = Path()
            diag.move(to: CGPoint(x: px(lo), y: py(lo))); diag.addLine(to: CGPoint(x: px(hi), y: py(hi)))
            c.stroke(diag, with: .color(Color.primary.opacity(0.18)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            // 阈值竖线
            var th = Path()
            th.move(to: CGPoint(x: px(settings.thresholdDb), y: rect.minY))
            th.addLine(to: CGPoint(x: px(settings.thresholdDb), y: rect.maxY))
            c.stroke(th, with: .color(Color.orange.opacity(0.45)), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            // 曲线
            var curve = Path()
            let n = 120
            for i in 0...n {
                let x = lo + (hi - lo) * Double(i) / Double(n)
                let y = Self.output(x, settings) + settings.makeupDb
                let p = CGPoint(x: px(x), y: py(y))
                if i == 0 { curve.move(to: p) } else { curve.addLine(to: p) }
            }
            var fill = curve
            fill.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            fill.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            fill.closeSubpath()
            c.fill(fill, with: .linearGradient(Gradient(colors: [Color.orange.opacity(0.20), Color.orange.opacity(0.02)]),
                                                startPoint: CGPoint(x: 0, y: rect.minY), endPoint: CGPoint(x: 0, y: rect.maxY)))
            c.stroke(curve, with: .color(.orange), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))

            // 文字
            let labelColor = Color.secondary
            c.draw(Text("输入 →").font(.system(size: 9)).foregroundColor(labelColor),
                   at: CGPoint(x: rect.maxX - 4, y: rect.maxY - 3), anchor: .bottomTrailing)
            c.draw(Text("↑ 输出").font(.system(size: 9)).foregroundColor(labelColor),
                   at: CGPoint(x: rect.minX + 5, y: rect.minY + 3), anchor: .topLeading)
            c.draw(Text(Self.caption(settings)).font(.system(size: 9).monospacedDigit()).foregroundColor(Color.orange),
                   at: CGPoint(x: rect.minX + 5, y: rect.minY + 16), anchor: .topLeading)
        }
        .accessibilityLabel("压缩曲线")
    }
}
