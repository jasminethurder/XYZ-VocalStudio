import SwiftUI
import AppKit
import VocalCore

struct RecordingStage: View {
    @Bindable var state: AppState
    @Bindable var room: SingingRoom
    @State private var showLyrics = false
    @State private var showDevices = false
    @State private var scrub: Double?

    var body: some View {
        VStack(spacing: 12) {
            header
            routes
            stageStatus.frame(height: 28)
            RollingLyrics(room: room, open: { showLyrics = true })
            HStack {
                if let punch = room.punch {
                    Text("补录  \(TimeFormat.precise(punch.lowerBound)) — \(TimeFormat.precise(punch.upperBound))")
                        .foregroundStyle(Color.vocalAccent)
                    Button("取消选段") { room.punch = nil }.disabled(!room.idle)
                } else if room.hasTake {
                    Picker("试听版本", selection: Binding(get: { room.draft?.selected ?? 1 }, set: { room.draft?.selected = $0 })) {
                        ForEach(1...max(1,room.draft?.versions ?? 1), id: \.self) { Text("第 \($0) 版").tag($0) }
                    }.labelsHidden().frame(width: 108).disabled(!room.idle)
                    Toggle("试听人声", isOn: $room.review).disabled(!room.idle)
                    Button("补录当前句") { room.selectLine(room.lineIndex, repair: true) }
                        .disabled(room.lineIndex < 0 || !room.idle)
                } else {
                    Picker("伴奏调性", selection: Binding(get: { room.draft?.semitones ?? 0 }, set: { room.shift($0) })) {
                        ForEach(-6...6, id: \.self) { n in
                            Text(n == 0 ? "原调" : "\(n > 0 ? "+" : "")\(n) 半音").tag(n)
                        }
                    }.frame(width: 160).disabled(!room.idle)
                    if let item = room.currentBacking, room.alternate != nil {
                        Picker("伴奏版本", selection: Binding(get: { item.mode }, set: { mode in
                            if mode != item.mode { room.switchBacking() }
                        })) {
                            ForEach(BackingMode.allCases, id: \.self) { Text($0.label).tag($0) }
                        }.pickerStyle(.segmented).labelsHidden().frame(width: 185)
                            .disabled(room.mode == .testing).help("在当前位置切换两版伴奏")
                    }
                }
                Spacer()
                Text(room.lyricStatus).foregroundStyle(.secondary).lineLimit(1)
                if !room.lyrics.lines.isEmpty {
                    Button { nudge(0.1) } label: { Image(systemName: "minus") }.help("歌词提前 0.1 秒")
                    Text(String(format: "歌词 %+.1f 秒", 0 - (room.draft?.lyricOffset ?? 0))).monospacedDigit()
                    Button { nudge(-0.1) } label: { Image(systemName: "plus") }.help("歌词推迟 0.1 秒")
                }
            }
            .buttonStyle(SoftButtonStyle(height: 27)).frame(height: 30).disabled(room.active)
            HStack(spacing: 16) {
                Text(TimeFormat.precise(scrub ?? room.position))
                timeline.disabled(room.active || room.mode == .testing)
                Text(TimeFormat.clock(room.duration))
            }.monospacedDigit().foregroundStyle(.secondary)
            controls.disabled(room.mode == .testing)
        }
        .padding(.horizontal, 52).padding(.top, 22).padding(.bottom, 28)
        .frame(maxWidth: 1250)
        .task {
            for await _ in StudioDevice.changes() { room.devicesChanged() }
        }
    }

    @ViewBuilder private var timeline: some View {
        if room.waveform.isEmpty {
            Slider(value: Binding(get: { scrub ?? room.position }, set: { scrub = $0 }),
                   in: 0...max(0.01,room.duration)) { editing in
                if !editing, let value = scrub { room.seek(value); scrub = nil }
            }.accessibilityLabel("播放位置")
        } else {
            GeometryReader { geo in
                let fraction = (scrub ?? room.position) / max(0.01, room.duration)
                ZStack(alignment: .leading) {
                    StudioWaveform(values: room.waveform, progress: fraction).padding(.vertical, 4)
                    if let interval = room.punch {
                        Rectangle().fill(Color.mint.opacity(0.2))
                            .frame(width: geo.size.width * (interval.upperBound - interval.lowerBound) / room.duration)
                            .offset(x: geo.size.width * interval.lowerBound / room.duration)
                    }
                    Capsule().fill(.white).frame(width: 2).shadow(color: .blue, radius: 3)
                        .offset(x: fraction * max(0, geo.size.width - 2))
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                    scrub = max(0, min(1, event.location.x / max(1, geo.size.width))) * room.duration
                }.onEnded { _ in
                    if let value = scrub { room.seek(value); scrub = nil }
                })
            }.frame(height: 42)
                .accessibilityElement().accessibilityLabel("播放位置")
                .accessibilityValue(TimeFormat.precise(room.position))
                .accessibilityAdjustableAction { direction in room.seek(room.position + (direction == .increment ? 5 : -5)) }
        }
    }

    private var routes: some View {
        HStack(spacing: 14) {
            deviceMenu(input: true)
            Divider().frame(height: 18)
            deviceMenu(input: false)
            Spacer()
            Button { room.refreshDevices() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.plain).disabled(!room.idle).help("刷新设备列表")
            Button { room.record(test: true) } label: {
                Label(room.mode == .testing ? "结束试音" : "试音 8 秒", systemImage: room.mode == .testing ? "stop.fill" : "waveform")
            }.buttonStyle(SoftButtonStyle(height: 30, horizontalPadding: 14))
                .disabled(!room.idle && room.mode != .testing)
                .help("播放伴奏并检测麦克风电平，不保存声音，不改变录音起点")
        }
        .padding(.vertical, 9).padding(.horizontal, 18)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
    }

    private func deviceMenu(input: Bool) -> some View {
        let selected = input ? room.input : room.output
        let devices = input ? room.inputs : room.outputs
        let id = input ? room.options.input : room.options.output
        return Menu {
            Button("系统默认") { selectDevice(0, input: input) }
            Divider()
            ForEach(devices) { d in
                Button { selectDevice(d.id, input: input) } label: {
                    if d.id == id { Label(d.name, systemImage: "checkmark") }
                    else { Text(d.name) }
                }
            }
        } label: {
            Label((input ? "收音   " : "播放   ") + (selected?.name ?? "已断开，请重选"),
                  systemImage: input ? "mic.fill" : "headphones")
                .lineLimit(1).truncationMode(.middle)
        }.menuStyle(.borderlessButton).menuIndicator(.visible)
            .tint(selected == nil ? Color.orange : .white)
            .frame(maxWidth: 310, alignment: .leading)
            .disabled(!room.idle)
    }

    private func selectDevice(_ id: UInt32, input: Bool) {
        room.refreshDevices()
        if input { room.options.input = id; room.options.channel = 0 }
        else { room.options.output = id; room.options.monitor = false }
        room.status = ""
    }

    private var header: some View {
        HStack(spacing: 14) {
            Button { room.leave() } label: { Label("曲库", systemImage: "chevron.left") }
            Divider().frame(height: 26)
            VStack(alignment: .leading, spacing: 4) {
                Text(room.draft?.title ?? "").font(.system(size: 19, weight: .semibold)).lineLimit(1)
                if let song = room.draft?.song, song.source == .practice {
                    Link("伴奏之家 · 带水印试听版 ↗", destination: song.page)
                        .font(.callout).foregroundStyle(.orange)
                } else {
                    let artist = room.draft?.song?.artist ?? "本地伴奏"
                    Text(room.currentBacking.map { "\(artist)  ·  \($0.mode.label)  ·  本地曲库" } ?? artist)
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if let song = room.draft?.song {
                Button { room.favorite(song) } label: {
                    Image(systemName: room.favorites.contains(where: { $0.key == song.key }) ? "heart.fill" : "heart")
                }.help("收藏伴奏")
            }
            Spacer()
            Button { showLyrics.toggle() } label: {
                Label(room.lyricBusy ? "匹配中…" : "歌词", systemImage: "quote.bubble")
            }.popover(isPresented: $showLyrics) { lyricPanel }
            Button { room.refreshDevices(); showDevices.toggle() } label: {
                Label(room.options.monitor ? "设备 · 耳返已开" : "录音设置", systemImage: "slider.horizontal.3")
            }
            .disabled(!room.idle)
            .popover(isPresented: $showDevices) { RecordingSettings(room: room) }
        }
        .buttonStyle(SoftButtonStyle(height: 34, horizontalPadding: 14))
        .disabled(room.active)
        .padding(.bottom, 8)
    }

    private func nudge(_ amount: Double) {
        let offset = room.draft?.lyricOffset ?? 0
        room.draft?.lyricOffset = max(-120,min(120,((offset + amount) * 10).rounded()/10))
        room.punch = nil
        room.saveLyrics()
    }

    @ViewBuilder private var stageStatus: some View {
        if room.mode == .recording || room.mode == .testing {
            HStack(spacing: 15) {
                Circle().fill(room.mode == .testing ? Color.mint : .red).frame(width: 9, height: 9)
                Text(room.mode == .testing ? "请对着麦克风说话 · 不保存" : room.countdown > 0 ? "准备  \(room.countdown)" : room.position < (room.punch?.lowerBound ?? 0) ? "补录前奏" : "正在录音")
                    .foregroundStyle(room.mode == .testing ? Color.mint : Color.studioBlue).font(.headline)
                Canvas { context, size in
                    for (i, peak) in room.peaks.reversed().enumerated() {
                        let h = max(2, min(1, CGFloat(peak).squareRoot()) * size.height)
                        let rect = CGRect(x: size.width - CGFloat(i + 1) * 3, y: (size.height-h)/2, width: 2, height: h)
                        context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(peak > 0.97 ? .red : .mint))
                    }
                }.frame(width: 360, height: 34)
                Text(room.level > 0.97 ? "过载" : String(format: "%.0f dB", 20 * log10(max(0.0001,room.level))))
                    .monospacedDigit().foregroundStyle(.secondary).frame(width: 57)
            }
        } else if room.mode == .saving || room.requesting {
            ProgressView().controlSize(.small)
        } else {
            let text = room.mode == .preview ? (room.review && room.hasTake ? "正在试听人声和伴奏" : "正在试听伴奏")
                     : room.status.isEmpty ? "戴好耳机，录音前有 3 秒倒计时" : room.status
            Label(text, systemImage: room.mode == .preview ? "waveform" : "headphones").foregroundStyle(.secondary)
        }
    }

    private var controls: some View {
        ZStack {
            HStack(spacing: 20) {
                Button { room.seek(0) } label: { Image(systemName: "backward.end.fill").font(.title3) }
                    .disabled(room.active)
                Button { room.play() } label: {
                    Label(room.mode == .preview ? "暂停" : "试听", systemImage: room.mode == .preview ? "pause.fill" : "play.fill")
                }.disabled(room.active)
                Button {
                    if room.mode == .recording { room.stopRecording() }
                    else { room.record() }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: room.mode == .recording ? "stop.fill" : "record.circle")
                        Text(recordLabel)
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 156, height: 54)
                    .background(room.mode == .recording ? LinearGradient(colors: [.pink, .red], startPoint: .top, endPoint: .bottom) : VocalStyle.accentGradient, in: Capsule())
                    .shadow(color: Color.vocalAccent.opacity(0.24), radius: 14, y: 5)
                }.buttonStyle(.plain).disabled(room.mode == .saving || room.requesting)
                Button { room.record(restart: true) } label: { Label("重唱", systemImage: "arrow.counterclockwise") }
                    .disabled(!room.hasTake || room.active)
                    .help("从头录制一个新版本，原版仍然保留")
            }
            HStack {
                Image(systemName: "speaker.wave.2.fill")
                Text("伴奏")
                Slider(value: Binding(get: { room.volume }, set: { room.volume = $0 }), in: 0...1)
                    .frame(width: 116)
                Spacer()
                Button {
                    if room.mode == .recording { room.stopRecording { state.mixRecording() } }
                    else { room.stopPreview(); state.mixRecording() }
                } label: { Label("完成并混音", systemImage: "wand.and.stars") }
                    .buttonStyle(AccentButtonStyle(height: 40, horizontalPadding: 18))
                    .disabled(room.mode == .recording ? room.countdown > 0 : (!room.hasTake || room.active))
            }
        }
        .buttonStyle(SoftButtonStyle(height: 36, horizontalPadding: 14))
        .frame(height: 78)
    }

    private var recordLabel: String {
        if room.mode == .saving { return "正在保存…" }
        if room.mode == .preview { return "从此处录音" }
        if room.mode == .recording { return room.countdown > 0 ? "取消倒计时" : "暂停录音" }
        if room.punch != nil { return "开始补录" }
        return room.hasTake && room.position > 0 && room.position < room.duration ? "继续录音" : "开始录音"
    }

    private var lyricPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("同步歌词").font(.headline)
            HStack {
                TextField("歌名和歌手", text: $room.lyricQuery).onSubmit { room.findLyrics() }
                Button("搜索") { room.findLyrics() }.disabled(room.lyricBusy)
            }
            if let draft = room.draft, !draft.lyricTitle.isEmpty {
                Text("当前 · \(draft.lyricTitle)").lineLimit(2).foregroundStyle(Color.vocalAccent)
            }
            if !room.choices.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(room.choices) { choice in
                            Button {
                                room.use(choice)
                                showLyrics = false
                            } label: {
                                HStack {
                                    Text(choice.label).lineLimit(1)
                                    Spacer()
                                    Text(TimeFormat.clock(choice.duration)).monospacedDigit().foregroundStyle(.secondary)
                                }.padding(9).background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                            }.buttonStyle(.plain)
                        }
                    }
                }.frame(height: min(CGFloat(room.choices.count) * 43, 205))
            }
            Text(room.lyricStatus.isEmpty ? "按歌名搜索 LRCLIB，不上传音频。" : room.lyricStatus)
                .foregroundStyle(.secondary).font(.caption)
            HStack {
                Button("导入 LRC…") { room.importLyrics() }
                Spacer()
                Button("重置偏移") { room.draft?.lyricOffset = 0; room.punch = nil; room.saveLyrics() }
            }
        }.padding(20).frame(width: 375)
    }
}

private struct RollingLyrics: View {
    @Bindable var room: SingingRoom
    let open: () -> Void

    var body: some View {
        GeometryReader { g in
            let index = room.lineIndex
            let focus = max(0,index)
            let lines = room.lyrics.lines
            let step = min(82, g.size.height / 5.5)
            ZStack {
                if lines.isEmpty {
                    VStack(spacing: 18) {
                        Image(systemName: "music.quarternote.3").font(.system(size: 46, weight: .light)).foregroundStyle(Color.vocalAccent)
                        Text(room.lyricBusy ? "正在匹配歌词…" : "可以开始唱了").font(.system(size: 28, weight: .semibold))
                        if !room.active {
                            Button("搜索歌词或导入 LRC") { open() }.buttonStyle(SoftButtonStyle(height: 34))
                        }
                    }
                } else {
                    ForEach(max(0,focus-4)..<min(lines.count, focus+5), id: \.self) { i in
                        Button { room.selectLine(i, repair: false) } label: {
                            line(lines[i], active: i == index)
                                .font(.system(size: i == focus ? 37 : 24, weight: i == focus ? .bold : .medium))
                                .lineLimit(1).minimumScaleFactor(0.45)
                                .padding(.horizontal, 26).frame(width: g.size.width, height: step)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .opacity(i == focus ? 1 : abs(i-focus) == 1 ? 0.62 : 0.32)
                        .offset(y: CGFloat(i-focus) * step)
                        .allowsHitTesting(!room.active)
                        .contextMenu {
                            Button("从这一句试听") { room.selectLine(i, repair: false); if room.idle { room.play() } }
                            Button("只补录这一句") { room.selectLine(i, repair: true) }.disabled(!room.hasTake)
                        }
                    }
                    if let seconds = room.lyrics.countdown(at: room.lyricTime), room.countdown == 0 {
                        Text("\(seconds) 秒后进入下一句").font(.headline).foregroundStyle(Color.vocalAccent)
                            .offset(y: -step * 0.56)
                    }
                }
            }
            .frame(width: g.size.width, height: g.size.height)
            .animation(.easeInOut(duration: 0.26), value: index)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0),.init(color: .black, location: 0.15),
                                          .init(color: .black, location: 0.85),.init(color: .clear, location: 1)],
                                  startPoint: .top, endPoint: .bottom))
        }
        .clipped()
        .background(EllipticalGradient(colors: [Color.vocalAccent.opacity(0.13), .clear],
                                       center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5))
    }

    private func line(_ line: SongLyrics.Line, active: Bool) -> Text {
        if active, !line.words.isEmpty {
            return line.words.reduce(Text("")) { result, word in
                result + Text(verbatim: word.text).foregroundColor(word.time <= room.lyricTime ? .studioBlue : .white)
            }
        }
        return Text(verbatim: line.text).foregroundColor(active ? .studioBlue : .white)
    }
}

private struct RecordingSettings: View {
    @Bindable var room: SingingRoom

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("录音设置").font(.headline)
                Spacer()
                Button("Mac 麦克风 + 系统输出") { room.useMacMic() }
                    .disabled(!room.inputs.contains(where: \.builtIn))
            }
            Picker("麦克风", selection: $room.options.input) {
                Text("系统默认").tag(UInt32(0))
                ForEach(room.inputs) { Text($0.name).tag($0.id) }
            }
            .onChange(of: room.options.input) { room.options.channel = 0 }
            if let channels = room.input?.channels, channels > 1 {
                Picker("麦克风通道", selection: $room.options.channel) {
                    ForEach(0..<channels, id: \.self) { Text("通道 \($0+1)").tag($0) }
                }
            }
            Picker("耳机或声卡", selection: $room.options.output) {
                Text("系统默认").tag(UInt32(0))
                ForEach(room.outputs) { Text($0.name).tag($0.id) }
            }
            .onChange(of: room.options.output) { room.options.monitor = false }
            Divider()
            Toggle("录音时开启耳返", isOn: $room.options.monitor)
            Text("请先戴好耳机，外放会产生啸叫。混响只用于耳返。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Text("耳返混响")
                Slider(value: $room.options.reverb, in: 0...60)
            }.disabled(!room.options.monitor)
            Text("本次录音人声提前 \(Int(room.advanceMS)) 毫秒").monospacedDigit()
            Slider(value: $room.advanceMS, in: -500...500, step: 5)
            Text("已按设备时间戳对齐。若人声偏晚，向右微调后再录制。")
                .font(.caption).foregroundStyle(.secondary)
            Button("重置微调") { room.advanceMS = 0 }
        }.padding(20).frame(width: 360)
    }
}
