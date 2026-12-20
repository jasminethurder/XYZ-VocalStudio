import SwiftUI
import VocalDSP

// 【F 负责】检查器“音色”页：低切、均衡（EQ 频段列表）、颗粒感（饱和）。

struct InspectorTonePage: View {
    @Bindable var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ToneMatchSection(state: state)
            lowCutSection
            EQBandListSection(state: state)
            saturationSection
            InspectorTipsBox(title: "怎么调", tips: [
                ("speaker.slash", "发闷、像隔着东西：把 300–500 Hz（闷/箱声）降 2–3 dB。"),
                ("text.bubble", "字不清楚、被伴奏盖住：2–4 kHz（清晰）提 1–2 dB。"),
                ("exclamationmark.triangle", "高音刺耳：先试“动态”页的刺耳控制；不够再把 2.5–4 kHz 降一点。"),
                ("wind", "嘶嘶的齿音：交给“动态”页的齿音控制，比直接削 6–8 kHz 自然。"),
                ("sparkles", "想要空气感：10 kHz 高架提 1–3 dB；太薄就给 150–250 Hz（厚度）加一点。"),
                ("ear", "小幅度、宽一点（Q 小）通常更自然。调完用顶部的“原声”对比一下。"),
            ])
        }
    }

    // MARK: 低切

    private var lowCutSection: some View {
        SectionBox(title: "低切", systemImage: "line.diagonal.arrow",
                   isOn: $state.mixSettings.vocal.highPassEnabled,
                   help: "去掉人声里用不上的低频：喷麦、空调嗡嗡声、桌子震动。几乎所有人声都建议打开。") {
            ParamSlider(title: "频率", value: $state.mixSettings.vocal.highPassHz, range: EQRanges.lowCutHz,
                        unit: "Hz", decimals: 0, logarithmic: true,
                        defaultValue: VocalChainSettings().highPassHz,
                        help: "这个频率以下的声音会被切掉。人声一般 70–100 Hz，男低音可以低一点。")
            HintText("斜率 24 dB/倍频程。也可以左右拖曲线上的灰色菱形。")
        }
    }

    // MARK: 颗粒感

    private var saturationSection: some View {
        let d = SaturationSettings()
        return SectionBox(title: "颗粒感", systemImage: "flame",
                          isOn: $state.mixSettings.vocal.saturation.enabled,
                          help: "给声音加一点细腻的颗粒和温暖感（柔和饱和），让人声更有质感、更贴耳。") {
            PercentSlider(title: "推动", value: $state.mixSettings.vocal.saturation.drive, defaultValue: d.drive,
                          help: "饱和的强度。越大颗粒越明显，太大会发毛。")
            PercentSlider(title: "混合", value: $state.mixSettings.vocal.saturation.mix, defaultValue: d.mix,
                          help: "处理后的声音混回去多少。小一点更自然。")
            InspectorBalanceSlider(title: "性格", value: $state.mixSettings.vocal.saturation.warmth,
                                   leftLabel: "颗粒", rightLabel: "温暖", defaultValue: d.warmth,
                                   help: "偏左：更有颗粒、更亮；偏右：更温暖、更圆润。")
            ParamSlider(title: "频段下限", value: $state.mixSettings.vocal.saturation.lowHz, range: 40...1000,
                        unit: "Hz", decimals: 0, logarithmic: true, defaultValue: d.lowHz,
                        help: "只给这个频率以上的部分加颗粒。")
            ParamSlider(title: "频段上限", value: $state.mixSettings.vocal.saturation.highHz, range: 500...12000,
                        unit: "Hz", decimals: 0, logarithmic: true, defaultValue: d.highHz,
                        help: "只给这个频率以下的部分加颗粒。上限低一点，高音不容易发毛。")
        }
    }
}

// MARK: - 均衡（EQ）频段列表

struct EQBandListSection: View {
    @Bindable var state: AppState
    @State private var focus = EQFocus.shared

    private var eq: EQSettings { state.mixSettings.vocal.eq }

    var body: some View {
        SectionBox(title: "均衡（EQ）", systemImage: "slider.horizontal.3",
                   isOn: $state.mixSettings.vocal.eq.enabled,
                   help: "调声音的明暗厚薄。每一段管一个频率范围，往上是加强、往下是削弱。圆点颜色、编号和中间的曲线图对应，也可以直接在曲线上拖动。") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(eq.bands.enumerated()), id: \.element.id) { index, band in
                    EQBandCard(index: index, band: band,
                               selected: focus.selectedBandID == band.id,
                               update: { mutate in updateBand(band.id, mutate) },
                               remove: { removeBand(band.id) },
                               select: { focus.selectedBandID = band.id })
                    .id(band.id)
                }
                HStack(spacing: 8) {
                    Button { zeroAll() } label: {
                        Label("全部归零", systemImage: "arrow.counterclockwise")
                    }
                    .help("把所有频段的增益都设回 0 dB（频率和宽窄不变）")
                    Button { addBand() } label: {
                        Label("添加", systemImage: "plus")
                    }
                    .disabled(eq.bands.count >= EQSettings.maxBands)
                    .help("在空出来的频率上添加一个钟形频段（最多 \(EQSettings.maxBands) 段）")
                    Spacer(minLength: 0)
                    Menu {
                        Button("恢复默认的 6 个频段") { restoreDefaults() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("更多")
                }
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
    }

    private func updateBand(_ id: UUID, _ mutate: (inout EQBand) -> Void) {
        var s = state.mixSettings
        guard let i = s.vocal.eq.bands.firstIndex(where: { $0.id == id }) else { return }
        mutate(&s.vocal.eq.bands[i])
        state.mixSettings = s
    }

    private func removeBand(_ id: UUID) {
        var s = state.mixSettings
        s.vocal.eq.bands.removeAll { $0.id == id }
        state.mixSettings = s
        if focus.selectedBandID == id { focus.selectedBandID = nil }
    }

    private func zeroAll() {
        var s = state.mixSettings
        for i in s.vocal.eq.bands.indices { s.vocal.eq.bands[i].gainDb = 0 }
        state.mixSettings = s
    }

    private func addBand() {
        var s = state.mixSettings
        guard s.vocal.eq.bands.count < EQSettings.maxBands else { return }
        let f = s.vocal.eq.suggestedNewBandFrequency()
        let band = EQBand(kind: .peak, frequency: f, gainDb: 0, q: 1.0, label: EQSettings.suggestedLabel(for: f))
        s.vocal.eq.bands.append(band)
        state.mixSettings = s
        focus.selectedBandID = band.id
    }

    private func restoreDefaults() {
        var s = state.mixSettings
        s.vocal.eq.bands = EQSettings.defaultBands
        state.mixSettings = s
    }
}

/// 一个频段的紧凑卡片：开关、彩色编号圆点、用途名、类型；频率 / 增益 / 宽窄
struct EQBandCard: View {
    let index: Int
    let band: EQBand
    let selected: Bool
    let update: ((inout EQBand) -> Void) -> Void
    let remove: () -> Void
    let select: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let color = EQPalette.color(index)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Toggle("", isOn: binding(\.enabled))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .help("开关这个频段")
                EQBandDot(index: index, enabled: band.enabled, size: 15)
                Text(band.inspectorLabel)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text(summary)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                kindMenu
            }
            .frame(height: 22)
            if band.enabled {
                ParamSlider(title: "频率", value: binding(\.frequency), range: EQRanges.frequency,
                            unit: "Hz", decimals: 0, logarithmic: true,
                            defaultValue: EQSettings.defaultBandForReset(at: index)?.frequency,
                            help: "这一段的中心位置（切类型时是开始切的位置）。", titleWidth: 34)
                if band.isCutType {
                    slopePicker
                } else {
                    ParamSlider(title: "增益", value: binding(\.gainDb), range: EQRanges.gain,
                                unit: " dB", decimals: 1, defaultValue: 0,
                                help: "往上加强、往下削弱这一段。小幅度（±3 dB 以内）最自然。", titleWidth: 34)
                }
                ParamSlider(title: "宽窄", value: binding(\.q), range: EQRanges.q,
                            unit: "", decimals: 2, logarithmic: true,
                            defaultValue: band.kind == .peak ? 1.0 : 0.707,
                            help: band.isCutType
                                ? "切口处的弯折程度。0.71 最平滑，大了会在切口处鼓起一个包。"
                                : "影响的范围（Q 值）。数值小 = 范围宽、柔和；数值大 = 范围窄、精准。", titleWidth: 34)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(selected ? color.opacity(scheme == .dark ? 0.13 : 0.10) : Color.primary.opacity(scheme == .dark ? 0.035 : 0.025))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(selected ? color.opacity(0.7) : Color.primary.opacity(0.06), lineWidth: selected ? 1.2 : 1)
        )
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { select() })
        .contextMenu {
            Button(band.enabled ? "关闭这个频段" : "打开这个频段") { update { $0.enabled.toggle() } }
            if !band.isCutType { Button("增益归零") { update { $0.gainDb = 0 } } }
            Button("重置这个频段") { reset() }
            Divider()
            Button("删除这个频段", role: .destructive) { remove() }
        }
    }

    private var summary: String {
        guard band.enabled else { return "已关闭" }
        if band.isCutType { return "\(band.slopeDbPerOct) dB/倍频程" }
        return EQFormat.db(band.gainDb)
    }

    private var kindMenu: some View {
        Menu {
            ForEach(EQBandKind.allCases, id: \.self) { k in
                Button {
                    update { b in
                        let wasCut = b.isCutType
                        b.kind = k
                        if b.isCutType != wasCut { b.q = k == .peak ? 1.0 : 0.707 }
                        if k == .peak && wasCut { b.q = 1.0 }
                    }
                } label: {
                    if k == band.kind { Label(k.displayName, systemImage: "checkmark") } else { Text(k.displayName) }
                }
            }
        } label: {
            Text(band.kind.displayName).font(.system(size: 11))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("频段类型：钟形 = 只动一小段；低架/高架 = 某个频率以下/以上整体加减；低切/高切 = 切掉")
    }

    private var slopePicker: some View {
        HStack(spacing: 8) {
            Text("斜率")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .leading)
            Picker("", selection: binding(\.slopeDbPerOct)) {
                Text("柔和（12 dB/倍频程）").tag(12)
                Text("陡峭（24 dB/倍频程）").tag(24)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
        }
        .frame(height: 22)
        .help("切得有多陡。")
    }

    private func reset() {
        update { b in
            if let d = EQSettings.defaultBandForReset(at: index) {
                b.kind = d.kind; b.frequency = d.frequency; b.gainDb = d.gainDb; b.q = d.q
                b.slopeDbPerOct = d.slopeDbPerOct; b.enabled = true
                if b.label.isEmpty { b.label = d.label }
            } else {
                b.gainDb = 0
                b.q = b.kind == .peak ? 1.0 : 0.707
                b.enabled = true
            }
        }
    }

    private func binding<T>(_ kp: WritableKeyPath<EQBand, T>) -> Binding<T> {
        Binding(get: { band[keyPath: kp] }, set: { v in update { $0[keyPath: kp] = v } })
    }
}
