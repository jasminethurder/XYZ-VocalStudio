import SwiftUI
import VocalDSP

// 【F 负责】检查器“混音”页：人声、伴奏（含让位）、母带（自动响度、真峰值上限、限幅器）。

struct InspectorMixPage: View {
    @Bindable var state: AppState

    private var hasBacking: Bool { state.project?.hasBacking ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            presetLine
            if hasBacking { balanceControls }
            vocalSection
            backingSection
            masterSection
            InspectorTipsBox(title: "怎么调", tips: [
                ("person.and.background.dotted", "人声听不清：先把伴奏降 1–2 dB，或者加一点“人声频段让位”。"),
                ("speaker.wave.2", "发到网上用 −14（流媒体）；想和流行歌一样响用 −12，再响容易失去动态。"),
                ("waveform.path", "真峰值上限 −1 dB 比较稳妥，转成手机格式也不会破音。"),
                ("arrow.left.arrow.right", "用顶部的“处理后 / 原声”对比，两者自动对齐响度，比较的是音色而不是音量。"),
            ])
        }
    }

    // MARK: 当前预设

    private var presetLine: some View {
        HStack(spacing: 6) {
            Image(systemName: "wand.and.stars")
                .foregroundStyle(Color.vocalAccent)
            Text("当前预设：")
                .foregroundStyle(.secondary)
            Text(state.inspectorPresetName)
                .fontWeight(.medium)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11.5))
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.vocalAccent.opacity(0.08)))
        .help("在顶部工具栏的预设菜单里可以换预设，或把现在的设置存为自己的预设。")
    }

    private var balanceControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button { state.autoSetInputLevels() } label: {
                    Label("一键平衡", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(AccentButtonStyle(height: 30, horizontalPadding: 12))
                .help("按演唱段重新匹配两轨输入电平，保留音量推子和效果设置。可以撤销。")
                Spacer(minLength: 2)
                Button("伴奏 −2 dB") { adjustBacking(-2) }
                    .disabled(state.mixSettings.backing.volumeDb <= -60)
                Button("＋2 dB") { adjustBacking(2) }
                    .disabled(state.mixSettings.backing.volumeDb >= 12)
                    .accessibilityLabel("伴奏提高 2 分贝")
            }.controlSize(.small)
            HintText("人声偏小先点一键平衡，再微调伴奏。")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.vocalAccent.opacity(0.07)))
    }

    private func adjustBacking(_ amount: Double) {
        let current = state.mixSettings.backing.volumeDb
        state.mixSettings.backing.volumeDb = max(-60, min(12, current + amount))
    }

    // MARK: 人声

    private var vocalSection: some View {
        SectionBox(title: "人声", systemImage: "music.mic",
                   help: "人声通道最后的音量和左右位置。") {
            ParamSlider(title: "音量", value: $state.mixSettings.vocal.volumeDb, range: -60...12,
                        unit: " dB", decimals: 1, defaultValue: 0,
                        help: "人声整体的大小（连同混响、延迟一起）。")
            InspectorPanSlider(title: "声像", value: $state.mixSettings.vocal.pan,
                               help: "人声在左右的位置。主唱一般放正中间。")
            ParamSlider(title: "输入电平", value: $state.mixSettings.vocal.inputTrimDb, range: -30...30,
                        unit: " dB", decimals: 1,
                        help: "进入效果器之前的电平。导入时已自动设定，让歌唱段平均约 −20 dBFS，压缩、齿音等阈值才对得上。一般不用动。")
            if !hasBacking {
                Button("重新自动设定") { state.autoSetInputLevels() }
                    .controlSize(.small)
                    .help("按歌唱段的平均电平重新计算人声输入电平")
            }
        }
    }

    // MARK: 伴奏

    @ViewBuilder private var backingSection: some View {
        if hasBacking {
            let d = BackingSettings()
            SectionBox(title: "伴奏", systemImage: "pianokeys",
                       help: "伴奏的音量，以及你唱的时候伴奏自动“让位”：只让出和人声打架的频段，停下来马上恢复。") {
                ParamSlider(title: "音量", value: $state.mixSettings.backing.volumeDb, range: -60...12,
                            unit: " dB", decimals: 1, defaultValue: d.volumeDb,
                            help: "伴奏整体的大小。人声听不清时，先试着把伴奏降 1–2 dB。")
                ParamSlider(title: "输入电平", value: $state.mixSettings.backing.inputTrimDb, range: -30...30,
                            unit: " dB", decimals: 1,
                            help: "独立双轨按歌声出现时的响度匹配。点“一键平衡”可按当前效果重新计算。")
                InspectorSubHeading("唱歌时让位")
                InspectorToggleRow(title: "自动让位", isOn: $state.mixSettings.backing.duckingEnabled,
                                   help: "你唱的时候伴奏自动让出一点，停下来就恢复。只作用在伴奏的中间部分，左右的宽度不受影响。")
                Group {
                    ParamSlider(title: "低中频让位", value: $state.mixSettings.backing.duckLowMidDb, range: 0...6,
                                unit: " dB", decimals: 1, defaultValue: d.duckLowMidDb,
                                help: "唱字时伴奏的 155–460 Hz 最多让出多少。让人声的厚度露出来。")
                    ParamSlider(title: "人声频段让位", value: $state.mixSettings.backing.duckPresenceDb, range: 0...6,
                                unit: " dB", decimals: 1, defaultValue: d.duckPresenceDb,
                                help: "唱字时伴奏的 1–4.5 kHz 最多让出多少。字会更清楚。", titleWidth: 76)
                    ParamSlider(title: "整体让位", value: $state.mixSettings.backing.duckBroadbandDb, range: 0...6,
                                unit: " dB", decimals: 1, defaultValue: d.duckBroadbandDb,
                                help: "唱字时伴奏整体压低多少。一般 0–1 dB，多了会听出伴奏一抽一抽的。")
                }
                .disabled(!state.mixSettings.backing.duckingEnabled)
                .opacity(state.mixSettings.backing.duckingEnabled ? 1 : 0.45)
                InspectorSubHeading("音色")
                ParamSlider(title: "高频架", value: $state.mixSettings.backing.highShelfDb, range: -6...6,
                            unit: " dB", decimals: 1, defaultValue: d.highShelfDb,
                            help: "伴奏 6 kHz 以上的高频。降一点能把空气感让给人声。")
            }
        } else {
            SectionBox(title: "伴奏", systemImage: "pianokeys") {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    HintText("这个工程只有人声，没有伴奏。如果录音里本来混着伴奏，可以重新导入并选择“带伴奏（自动分离）”；或者用“分别导入人声和伴奏”。")
                }
            }
        }
    }

    // MARK: 母带

    static let loudnessChoices: [(lufs: Double, name: String)] = [
        (-16, "安静"), (-14, "流媒体"), (-12, "偏响"), (-9, "很响"),
    ]

    /// 目标响度按钮上的数字（“−14”，负号用“−”）
    static func loudnessLabel(_ lufs: Double) -> String {
        ValueFormat.number(lufs, decimals: 0)
    }

    /// 目标响度按钮的悬停说明
    static func loudnessHelp(_ lufs: Double, name: String) -> String {
        "目标响度 " + ValueFormat.string(lufs, unit: " LUFS", decimals: 0) + "（\(name)）"
    }

    /// “自定义”格子里的数字
    static func customLoudnessLabel(_ lufs: Double) -> String {
        ValueFormat.number(lufs, decimals: 1)
    }

    private var masterSection: some View {
        let d = MasterSettings()
        return SectionBox(title: "母带", systemImage: "speaker.wave.3",
                          help: "整首歌最后一道：把响度调到合适的大小，并防止破音。") {
            InspectorToggleRow(title: "自动响度", isOn: $state.mixSettings.master.normalize,
                               help: "试听和导出时自动把整首歌调到目标响度，不用自己找音量。")
            Group {
                loudnessPicker
                ParamSlider(title: "目标响度", value: $state.mixSettings.master.targetLUFS, range: -23 ... -8,
                            unit: " LUFS", decimals: 1, defaultValue: d.targetLUFS,
                            help: "整首歌的平均响度。−14 是音乐平台的常用标准，−12 偏响、更有冲击力，数值越接近 0 越响。")
                    .padding(.top, 2)
                makeupLine
            }
            .disabled(!state.mixSettings.master.normalize)
            .opacity(state.mixSettings.master.normalize ? 1 : 0.45)
            ParamSlider(title: "真峰值上限", value: $state.mixSettings.master.ceilingDbTP, range: -3 ... -0.1,
                        unit: " dBTP", decimals: 1, defaultValue: d.ceilingDbTP,
                        help: "声音最高不超过这里（dBTP），防止在手机、平台转码后破音。−1 比较稳妥。")
            InspectorToggleRow(title: "限幅器", isOn: $state.mixSettings.master.limiterEnabled,
                               help: "挡住偶尔冒出来的过大峰值。建议一直开着。")
        }
    }

    /// 自动响度算出来的补偿量（后台测量）
    private var makeupLine: some View {
        HStack(spacing: 6) {
            if state.isMeasuringLoudness {
                ProgressView().controlSize(.mini)
                Text("正在测量整首歌的响度…")
            } else {
                Image(systemName: "dial.low")
                Text(String(format: "为了达到目标，整体%@ %.1f dB", state.makeupGainDb >= 0 ? "提升" : "降低", abs(state.makeupGainDb)))
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .frame(height: 18)
        .help("改完参数后会在后台重新测量整首歌的响度，自动算出需要整体提升或降低多少。")
    }

    private var loudnessPicker: some View {
        let current = state.mixSettings.master.targetLUFS
        return HStack(spacing: 4) {
            ForEach(Self.loudnessChoices, id: \.lufs) { choice in
                let on = abs(current - choice.lufs) < 0.05
                Button {
                    state.mixSettings.master.targetLUFS = choice.lufs
                } label: {
                    VStack(spacing: 0) {
                        Text(Self.loudnessLabel(choice.lufs))
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        Text(choice.name)
                            .font(.system(size: 10))
                    }
                    .foregroundStyle(on ? Color.vocalAccent : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(on ? Color.vocalAccent.opacity(0.14) : Color.primary.opacity(0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(on ? Color.vocalAccent.opacity(0.6) : Color.primary.opacity(0.07), lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Self.loudnessHelp(choice.lufs, name: choice.name))
            }
            let custom = !Self.loudnessChoices.contains { abs(current - $0.lufs) < 0.05 }
            VStack(spacing: 0) {
                Text(custom ? Self.customLoudnessLabel(current) : "—")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                Text("自定义")
                    .font(.system(size: 10))
            }
            .foregroundStyle(custom ? Color.vocalAccent : Color.secondary.opacity(0.7))
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(custom ? Color.vocalAccent.opacity(0.14) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(custom ? Color.vocalAccent.opacity(0.6) : Color.primary.opacity(0.07),
                            style: StrokeStyle(lineWidth: 1, dash: custom ? [] : [3, 2]))
            )
            .help("用下面的滑杆自己设定")
        }
    }
}
