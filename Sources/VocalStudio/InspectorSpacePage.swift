import SwiftUI
import VocalDSP

// 【F 负责】检查器“空间”页：近场房间、主混响、延迟。每个参数都有一句白话说明。

struct InspectorSpacePage: View {
    @Bindable var state: AppState
    @AppStorage("inspector.songBPM") private var songBPM: Double = 75

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            EffectReverbSection(
                title: "近场房间", systemImage: "square.split.bottomrightquarter",
                help: "很短、很轻的小房间反射，让声音“贴耳但不干”。像在一间安静的小屋里对着你唱。",
                hint: "很轻就够了，听不出“有混响”但声音不再发干，就是对的。",
                settings: $state.mixSettings.vocal.room,
                defaults: ReverbSettings.defaultRoom)
            EffectReverbSection(
                title: "主混响", systemImage: "sparkles",
                help: "歌声后面的余音，营造空间感。抒情歌一般 1–2 秒，湿声比干声低 18–24 dB 比较自然。",
                hint: "混响太大会让人声变远、字变糊。先调衰减时间，再用湿声电平决定多少。",
                settings: $state.mixSettings.vocal.reverb,
                defaults: ReverbSettings())
            delaySection
            spaceSummary
            InspectorTipsBox(title: "怎么调", tips: [
                ("person.wave.2", "想要贴耳、在耳边唱：近场房间开着，主混响短一点（1–1.5 秒）、轻一点（−22 dB 左右）。"),
                ("music.note.house", "抒情大气：主混响 1.8–2.5 秒，预延迟 50–80 ms 让字不糊。"),
                ("text.bubble", "字被混响糊住：加大预延迟，或者打开“唱歌时避让”。"),
                ("repeat", "延迟适合副歌和长音结尾，配合避让才不会乱。"),
            ])
        }
    }

    // MARK: 延迟

    private var delaySection: some View {
        let d = DelaySettings()
        return SectionBox(title: "延迟", systemImage: "repeat",
                          isOn: $state.mixSettings.vocal.delay.enabled,
                          help: "在字尾后面加左右分开的回声，副歌更开阔。配合“唱歌时避让”，唱字时几乎听不到，停下来才冒出来。") {
            ParamSlider(title: "左声道时间", value: $state.mixSettings.vocal.delay.leftMs, range: 1...2000,
                        unit: " ms", decimals: 0, logarithmic: true, defaultValue: d.leftMs,
                        help: "左边的回声晚多久出现。")
            ParamSlider(title: "右声道时间", value: $state.mixSettings.vocal.delay.rightMs, range: 1...2000,
                        unit: " ms", decimals: 0, logarithmic: true, defaultValue: d.rightMs,
                        help: "右边的回声晚多久出现。左右不一样，声音会更宽。")
            PercentSlider(title: "反馈", value: $state.mixSettings.vocal.delay.feedback, range: 0...0.85,
                          defaultValue: d.feedback,
                          help: "回声重复几次。越大重复越多，太大会一直嗡嗡响。")
            ParamSlider(title: "低切", value: $state.mixSettings.vocal.delay.lowCutHz, range: 20...2000,
                        unit: "Hz", decimals: 0, logarithmic: true, defaultValue: d.lowCutHz,
                        help: "去掉回声里的低频，避免浑浊。")
            ParamSlider(title: "高切", value: $state.mixSettings.vocal.delay.highCutHz, range: 1000...20000,
                        unit: "Hz", decimals: 0, logarithmic: true, defaultValue: d.highCutHz,
                        help: "去掉回声里的高频，让回声更暗、更靠后，不和人声抢。")
            ParamSlider(title: "电平", value: $state.mixSettings.vocal.delay.levelDb, range: -60...0,
                        unit: " dB", decimals: 1, defaultValue: d.levelDb,
                        help: "回声有多大声（相对干声）。−24 dB 左右若隐若现。")
            ParamSlider(title: "唱歌时避让", value: $state.mixSettings.vocal.delay.duckingDb, range: 0...18,
                        unit: " dB", decimals: 1, defaultValue: d.duckingDb,
                        help: "唱字时把回声压低多少，停顿时再回升。字更清楚，尾音照样有回声。")
            tempoHint
        }
    }

    private var tempoHint: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("歌曲速度")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 76, alignment: .leading)
                TextField("", value: $songBPM, format: .number.precision(.fractionLength(0)))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11).monospacedDigit())
                    .multilineTextAlignment(.trailing)
                    .frame(width: 46)
                Text("BPM")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Menu {
                    Button("左 1/8 · 右 附点 1/8（最常用）") { setDelayBeats(0.5, 0.75) }
                    Button("左 1/4 · 右 附点 1/4（更舒展）") { setDelayBeats(1, 1.5) }
                    Button("左右都是 1/4") { setDelayBeats(1, 1) }
                    Button("左 1/16 · 右 1/8（短促）") { setDelayBeats(0.25, 0.5) }
                } label: {
                    Text("卡到拍子上").font(.system(size: 11.5))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("按歌曲速度自动算好左右回声的时间")
            }
            .frame(height: 22)
            HintText("填上歌曲每分钟几拍（BPM），回声就能卡在节拍上，听起来更整齐。不知道速度可以不管。")
        }
    }

    private func setDelayBeats(_ left: Double, _ right: Double) {
        let beatMs = 60000 / min(max(songBPM, 30), 300)
        var s = state.mixSettings
        s.vocal.delay.leftMs = min(max((beatMs * left).rounded(), 1), 2000)
        s.vocal.delay.rightMs = min(max((beatMs * right).rounded(), 1), 2000)
        state.mixSettings = s
    }

    // MARK: 合计

    /// 页底的合计说明（“房间 −26 dB · 混响 −23 dB，合计约比干声低 21.2 dB。”，负号用“−”）
    static func summaryText(_ v: VocalChainSettings) -> String {
        var parts: [String] = []
        if v.room.enabled { parts.append("房间 " + ValueFormat.string(v.room.levelDb, unit: " dB", decimals: 0)) }
        if v.reverb.enabled { parts.append("混响 " + ValueFormat.string(v.reverb.levelDb, unit: " dB", decimals: 0)) }
        if v.delay.enabled { parts.append("延迟 " + ValueFormat.string(v.delay.levelDb, unit: " dB", decimals: 0)) }
        let lin = [v.room, v.reverb].filter(\.enabled).map { dbToGain($0.levelDb) }
            + (v.delay.enabled ? [dbToGain(v.delay.levelDb)] : [])
        guard !parts.isEmpty, !lin.isEmpty else { return "现在完全没有空间效果（干声）。" }
        let total = gainToDb(sqrt(lin.map { $0 * $0 }.reduce(0, +)))
        return parts.joined(separator: " · ") + "，合计约比干声低 " + ValueFormat.string(-total, unit: " dB", decimals: 1) + "。"
    }

    private var spaceSummary: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "info.circle").foregroundStyle(.tertiary)
            Text(Self.summaryText(state.mixSettings.vocal))
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 2)
    }
}

// MARK: - 混响参数组（近场房间和主混响共用）

struct EffectReverbSection: View {
    let title: String
    let systemImage: String
    let help: String
    let hint: String
    @Binding var settings: ReverbSettings
    let defaults: ReverbSettings

    var body: some View {
        SectionBox(title: title, systemImage: systemImage, isOn: $settings.enabled, help: help) {
            HintText(hint).padding(.bottom, 2)
            InspectorSubHeading("时间")
            ParamSlider(title: "预延迟", value: $settings.preDelayMs, range: 0...200,
                        unit: " ms", decimals: 0, defaultValue: defaults.preDelayMs,
                        help: "声音发出后多久才出现混响。长一点字更清楚，短一点更融在一起。")
            ParamSlider(title: "衰减时间", value: $settings.decaySeconds, range: 0.1...8,
                        unit: " s", decimals: 2, logarithmic: true, defaultValue: defaults.decaySeconds,
                        help: "余音拖多长。越长越空旷，太长会把字糊在一起。")
            ParamSlider(title: "高频衰减比", value: $settings.highDecayRatio, range: 0.1...1,
                        unit: "", decimals: 2, defaultValue: defaults.highDecayRatio,
                        help: "高频余音比低频短多少。越小混响越暗、越柔；越大越亮。0.5 左右最常用。")
            InspectorSubHeading("质感")
            PercentSlider(title: "大小", value: $settings.size, defaultValue: defaults.size,
                          help: "空间的大小感。小 = 小房间，大 = 大厅。")
            PercentSlider(title: "扩散", value: $settings.diffusion, defaultValue: defaults.diffusion,
                          help: "回声的密度。高 = 平滑地连成一片；低 = 能听出一次次的反射。")
            PercentSlider(title: "宽度", value: $settings.width, defaultValue: defaults.width,
                          help: "混响左右展开的程度。0 = 都在正中间，100% = 最宽。")
            ParamSlider(title: "低切", value: $settings.lowCutHz, range: 20...1000,
                        unit: "Hz", decimals: 0, logarithmic: true, defaultValue: defaults.lowCutHz,
                        help: "去掉混响里的低频，避免发闷、发浑。")
            ParamSlider(title: "高切", value: $settings.highCutHz, range: 1000...20000,
                        unit: "Hz", decimals: 0, logarithmic: true, defaultValue: defaults.highCutHz,
                        help: "去掉混响里的高频，混响更柔、不刺耳，也不会把齿音放大。")
            InspectorSubHeading("多少")
            ParamSlider(title: "湿声电平", value: $settings.levelDb, range: -60...0,
                        unit: " dB", decimals: 1, defaultValue: defaults.levelDb,
                        help: "混响有多大声（相对干声）。−20 dB 左右比较自然，−26 dB 以下只是一点点。")
            ParamSlider(title: "唱歌时避让", value: $settings.duckingDb, range: 0...12,
                        unit: " dB", decimals: 1, defaultValue: defaults.duckingDb,
                        help: "唱字时把混响压低多少，停顿时再回升。字更清楚，尾音照样有空间。")
        }
    }
}
