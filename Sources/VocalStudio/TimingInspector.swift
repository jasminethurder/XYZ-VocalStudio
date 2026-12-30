import SwiftUI
import VocalPitch

struct TimingInspector: View {
    @Bindable var state: AppState
    @State private var library: [LocalBacking] = []
    @Environment(\.colorScheme) private var scheme

    private var settings: TimingSettings { state.timing }
    private var tint: Color { scheme == .dark ? .mint : Color(red: 0, green: 0.47, blue: 0.4) }
    private var selection: Set<Int> { state.selectedNoteIDs }

    var body: some View {
        SectionBox(title: "节奏修正", systemImage: "metronome",
                   isOn: Binding(get: { settings.enabled }, set: { value in state.updateTiming { $0.enabled = value } }),
                   help: "按照同版参考人声调整抢拍、拖拍和音长。关闭可对比原来的演唱节奏。") {
            VStack(alignment: .leading, spacing: 8) {
                if let reference = settings.guide {
                    HStack(spacing: 7) {
                        Image(systemName: "waveform").foregroundStyle(tint)
                        Text(reference.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            .truncationMode(.middle).help(reference.name)
                        Spacer(minLength: 2)
                        guideMenu
                    }
                    HStack {
                        Text("匹配 \(settings.matches.count) 个音").foregroundStyle(.secondary)
                        Spacer()
                        Toggle("参考轨迹", isOn: Binding(get: { settings.showGuide }, set: { value in
                            state.updateTiming { $0.showGuide = value }
                        })).toggleStyle(.checkbox).foregroundStyle(tint)
                    }.font(.system(size: 11.5))
                    PercentSlider(title: "对齐强度", value: Binding(get: { settings.strength }, set: { value in
                        state.updateTiming(coalesce: true) { $0.strength = value }
                    }), defaultValue: 0.6, help: "只调整自动匹配的音。手动定好的时间优先。")
                    if settings.matches.isEmpty { HintText("未找到同版音符，请换参考或手动调整。") }
                } else {
                    HStack {
                        Label("按参考人声对齐", systemImage: "waveform")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        guideMenu
                    }
                    HintText("选择前奏一致的原曲或干声。也可以直接拖动音块。")
                }
                if !selection.isEmpty {
                    Divider()
                    selectedControls
                } else {
                    HintText("左右拖动移拍，拖音块两端调整时长。")
                }
                if !settings.manual.isEmpty {
                    HStack {
                        Text("手动调整 \(settings.manual.count) 个音").foregroundStyle(.secondary)
                        Spacer()
                        Button("清除全部手调") { state.resetTiming(selectedOnly: false) }.buttonStyle(.link)
                    }.font(.system(size: 11))
                }
            }.padding(.vertical, 3)
        }
        .task(id: state.projectURL) {
            let root = state.projectsDirectory.appendingPathComponent("本地曲库")
            library = await AppState.offMain {
                LocalBacking.list(in: root).filter {
                    FileManager.default.fileExists(atPath: $0.directory(in: root).appendingPathComponent(TimingReference.metadata).path)
                }
            }
        }
    }

    private var guideMenu: some View {
        Menu {
            if !library.isEmpty {
                Menu("从本地曲库选取") {
                    ForEach(library) { item in
                        Button(item.title + " · " + item.mode.label) {
                            let root = state.projectsDirectory.appendingPathComponent("本地曲库")
                            if let guide = TimingReference.read(item.directory(in: root)) {
                                state.useTimingGuide(guide)
                            } else { state.showNotice("参考已移动或不可用，请重新导入。") }
                        }
                    }
                }
                Divider()
            }
            Button("导入参考干声…") { state.chooseTimingGuide(separate: false) }
            Button("从原曲分离参考人声…") { state.chooseTimingGuide(separate: true) }
                .disabled(!state.separationAvailable)
            if settings.guide != nil {
                Divider()
                Button("移除参考，保留手调") {
                    state.updateTiming { $0.guide = nil; $0.matches = [:] }
                }
            }
        } label: {
            Text(settings.guide == nil ? "导入参考" : "更换")
        }.fixedSize().controlSize(.small)
    }

    private var selectedControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            if selection.count == 1, let analysis = state.analysis,
               let note = analysis.notes.first(where: { selection.contains($0.id) }) {
                let current = state.noteTime(note)
                let original = analysis.track.time(ofFrame: note.startFrame)
                HStack {
                    Text(String(format: "起音 %+.0f ms", (current.start - original) * 1000))
                    Spacer()
                    Text(String(format: "音长 %.0f ms", (current.end - current.start) * 1000))
                }.font(.system(size: 11.5, weight: .medium).monospacedDigit())
                if let index = settings.matches[note.id], let guide = settings.guide, guide.events.indices.contains(index) {
                    let delta = Int(((original - guide.events[index].start) * 1000).rounded())
                    Text(abs(delta) < 10 ? "原起音与参考基本一致" : "原起音比参考\(delta > 0 ? "晚" : "早") \(abs(delta)) ms")
                        .font(.system(size: 11)).foregroundStyle(tint)
                }
            } else {
                Text("已选 \(selection.count) 个音").font(.callout)
            }
            HStack(spacing: 5) {
                adjust("提前", -0.01, .move)
                adjust("推迟", 0.01, .move)
                adjust("缩短", -0.01, .end)
                adjust("拉长", 0.01, .end)
                Button { state.resetTiming(selectedOnly: true) } label: { Image(systemName: "arrow.uturn.backward") }
                    .disabled(selection.isDisjoint(with: settings.manual.keys)).help("恢复选中音的自动时间")
            }.controlSize(.small)
            HintText("每次 10 毫秒。按 ⌥ ← / → 也可以微调。")
        }
    }

    private func adjust(_ label: String, _ step: Double, _ handle: AppState.TimingHandle) -> some View {
        Button(label) { state.adjustTiming(state.selectedTimes(), by: step, handle: handle, coalesce: true) }
            .help(label + " 10 毫秒")
    }
}
