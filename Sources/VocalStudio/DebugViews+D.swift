import SwiftUI
import VocalCore
import VocalDSP
import VocalPitch
import UpdateKit

// 【D 负责】在这里登记 D 的调试视图（--snapshot --view <名字>）
//   main          主窗口（带 --project 时显示工程，否则是欢迎页）
//   welcome       欢迎页（无工程）
//   main-demo     用内存里合成的演示工程显示完整主界面（不需要任何文件）
//   main-tone / main-dynamics / main-space / main-mix   检查器切到对应页（没有 --project 时用演示工程）
//   main-dynamics-gate  动态页，底噪压低按默认预设打开
//   main-busy     进度面板（有进度）；main-busy-indeterminate 不知道进度时（导出前先等修音更新）
//   main-original A/B 切到原声、修音渲染中、人声静音等状态
//   import-choice / export-sheet / save-preset          各个对话框
//   preset-picker / preset-picker-modified             预设选择面板（每个预设带一句说明；改动过时有“恢复原始设置”）
//   main-loop     循环区打开（概览刻度条上的循环条）、中间区切到频响曲线时修音渲染状态显示在播放条
//   main-clips    剪辑过的工程（裁掉开头结尾、删掉中间一段、一处只拆分），选中一个片段；main-clips-gap 选中删掉的部分
//   drop-hint / welcome-drop                           拖文件进窗口时的高亮提示（有工程 / 欢迎页）
//   update-available / update-ready-busy / update-downloading   软件更新窗口；main-update 顶栏上的“新版本”提示
extension DebugViews {
    static var d: [String: DebugViewEntry] {
        [
            "sing-library": DebugViewEntry(prepare: { $0.openSingingRoom() },
                make: { AnyView(ContentView(state: $0)) }),
            "sing-local": DebugViewEntry(prepare: { s in
                s.openSingingRoom()
                s.singing?.shelf = .library
            }, make: { AnyView(ContentView(state: $0)) }),
            "sing-ai": DebugViewEntry(prepare: { s in
                s.openSingingRoom()
                if let query = SnapshotRunner.value("--query", CommandLine.arguments) {
                    s.singing?.query = query
                    s.singing?.backingMode = .harmony
                    s.singing?.search(extract: true)
                }
            }, make: { AnyView(ContentView(state: $0)) }),
            "sing-search": DebugViewEntry(prepare: { s in
                s.openSingingRoom()
                if let query = SnapshotRunner.value("--query", CommandLine.arguments) {
                    s.singing?.query = query
                    s.singing?.searchOriginals = false
                    s.singing?.search()
                }
            }, make: { AnyView(ContentView(state: $0)) }),
            "sing-compare": DebugViewEntry(prepare: { s in
                s.openSingingRoom()
                guard let room = s.singing, let item = room.local.first else { return }
                room.draft = item.draft
                room.lyrics = SongLyrics(item.lrc)
                room.waveform = item.waveform
                room.position = min(item.duration, 110)
            }, make: { AnyView(ContentView(state: $0)) }),
            "sing-stage": DebugViewEntry(prepare: { s in
                s.openSingingRoom()
                let lrc = """
                [00:02.00]路灯亮起的时候
                [00:06.00]风吹开窗边的信
                [00:10.00]小船停在远方
                [00:14.00]我把这首歌唱给你听
                [00:18.00]等明天的第一束光
                [00:22.00]落在你的肩膀
                [00:26.00]列车经过了山岗
                """
                s.singing?.draft = RecordingDraft(title: "窗边的信", duration: 198, versions: 2, selected: 2, lrc: lrc)
                s.singing?.lyrics = SongLyrics(lrc)
                s.singing?.position = 15.8
                s.singing?.waveform = s.singing?.local.first?.waveform ?? []
            }, make: { AnyView(ContentView(state: $0)) }),
            "main": DebugViewEntry(make: { AnyView(ContentView(state: $0)) }),
            "welcome": DebugViewEntry(prepare: { $0.closeProject() }, make: { AnyView(ContentView(state: $0)) }),
            "main-demo": DebugViewEntry(prepare: { DemoProject.ensure($0) }, make: { AnyView(ContentView(state: $0)) }),
            "main-tone": DebugViewEntry(prepare: { s in
                DemoProject.ensure(s)
                s.inspectorTab = .tone
                s.centerView = .eqCurve
            }, make: { AnyView(ContentView(state: $0)) }),
            "main-dynamics": DebugViewEntry(prepare: { s in
                DemoProject.ensure(s)
                s.inspectorTab = .dynamics
            }, make: { AnyView(ContentView(state: $0)) }),
            // 动态页，底噪压低按默认预设打开（旧工程里没有这一项、是关着的；新导入的录音会是这样）
            "main-dynamics-gate": DebugViewEntry(prepare: { s in
                DemoProject.ensure(s)
                s.inspectorTab = .dynamics
                var m = s.mixSettings
                m.vocal.noiseGate = PresetLibrary.defaultPreset.mix.vocal.noiseGate
                m.vocal.noiseGate.enabled = true
                s.mixSettings = m
            }, make: { AnyView(ContentView(state: $0)) }),
            "main-space": DebugViewEntry(prepare: { s in
                DemoProject.ensure(s)
                s.inspectorTab = .space
            }, make: { AnyView(ContentView(state: $0)) }),
            "main-mix": DebugViewEntry(prepare: { s in
                DemoProject.ensure(s)
                s.inspectorTab = .mix
            }, make: { AnyView(ContentView(state: $0)) }),
            "main-busy": DebugViewEntry(prepare: { s in
                DemoProject.ensure(s)
                s.busy = BusyState(title: "正在分离人声和伴奏…", detail: "用本机的 Demucs 模型把人声单独拿出来，一首歌大约 1–3 分钟",
                                   progress: 0.42, cancellable: true)
            }, make: { AnyView(ContentView(state: $0)) }),
            "main-busy-indeterminate": DebugViewEntry(prepare: { s in
                DemoProject.ensure(s)
                s.busy = BusyState(title: "正在导出…", detail: "先把修音更新到最新", progress: nil, cancellable: true)
            }, make: { AnyView(ContentView(state: $0)) }),
            "main-original": DebugViewEntry(prepare: { s in
                DemoProject.ensure(s)
                s.abMode = .original
                s.isRenderingTune = true
                s.vocalMuted = true
                s.transport.loopEnabled = true
                s.transport.loopStart = 4
                s.transport.loopEnd = 9
                s.transport.currentTime = 6.3
                if let notes = s.analysis?.notes, notes.count > 6 { s.selectedNoteIDs = [notes[5].id, notes[6].id] }
            }, make: { AnyView(ContentView(state: $0)) }),
            // 剪辑过的工程：裁掉开头和结尾、删掉中间一段（像去掉间奏），另有一处只拆分没删；选中一个片段（有 --project 时用那个工程）
            "main-clips": DebugViewEntry(prepare: { s in
                DemoProject.ensure(s)
                DemoProject.applyDemoClips(s)
                if let c = s.timelineClips.dropFirst().first { s.selectClip(1); s.seek(to: c.start + c.duration * 0.4) }
            }, make: { AnyView(ContentView(state: $0)) }),
            // 同上，但选中的是删掉的部分（剪辑条上出现“恢复这段”）
            "main-clips-gap": DebugViewEntry(prepare: { s in
                DemoProject.ensure(s)
                DemoProject.applyDemoClips(s)
                if let g = s.timelineGaps.dropFirst().first { s.selectGap(at: g.start + g.duration / 2) }
            }, make: { AnyView(ContentView(state: $0)) }),
            "import-choice": DebugViewEntry(make: { s in
                AnyView(DialogPreview { ImportChoiceSheet(state: s, url: URL(fileURLWithPath: "/Users/me/Music/我的翻唱-小情歌.m4a")) })
            }),
            "export-sheet": DebugViewEntry(prepare: { DemoProject.ensure($0) }, make: { s in
                AnyView(DialogPreview { ExportSheet(state: s) })
            }),
            "update-available": DebugViewEntry(prepare: { _ in
                Updater.shared.setPhaseForSnapshot(.available(Updater.snapshotManifest))
            }, make: { _ in AnyView(DialogPreview { UpdateView() }) }),
            "update-downloading": DebugViewEntry(prepare: { _ in
                Updater.shared.setPhaseForSnapshot(.downloading(Updater.snapshotManifest, 0.42))
            }, make: { _ in AnyView(DialogPreview { UpdateView() }) }),
            "update-ready-busy": DebugViewEntry(prepare: { s in
                s.busy = BusyState(title: "正在导出…", progress: 0.3)
                Updater.shared.quitBlocker = { Updater.busyReason(s.busy) }
                Updater.shared.setPhaseForSnapshot(.ready(Updater.snapshotManifest))
            }, make: { _ in AnyView(DialogPreview { UpdateView() }) }),
            "main-update": DebugViewEntry(prepare: { s in
                DemoProject.ensure(s)
                Updater.shared.setPhaseForSnapshot(.available(Updater.snapshotManifest))
            }, make: { AnyView(ContentView(state: $0)) }),
            "save-preset": DebugViewEntry(prepare: { DemoProject.ensure($0) }, make: { s in
                AnyView(DialogPreview { SavePresetSheet(state: s) })
            }),
            "preset-picker": DebugViewEntry(prepare: { DemoProject.ensure($0) }, make: { s in
                AnyView(DialogPreview { PresetPickerView(state: s) })
            }),
            "preset-picker-modified": DebugViewEntry(prepare: { s in
                DemoProject.ensure(s)
                var m = s.mixSettings
                m.vocal.reverb.levelDb += 3
                s.mixSettings = m
            }, make: { s in
                AnyView(DialogPreview { PresetPickerView(state: s) })
            }),
            "main-loop": DebugViewEntry(prepare: { s in
                DemoProject.ensure(s)
                s.setLoop(start: min(s.transport.duration * 0.35, s.transport.duration), end: min(s.transport.duration * 0.5, s.transport.duration))
                s.seek(to: s.transport.duration * 0.4)
                s.inspectorTab = .tone
                s.centerView = .eqCurve
                s.isRenderingTune = true
                s.backingMuted = true
            }, make: { AnyView(ContentView(state: $0)) }),
            "drop-hint": DebugViewEntry(prepare: { DemoProject.ensure($0) }, make: { s in
                AnyView(ZStack { ContentView(state: s); DropHintOverlay() })
            }),
            "welcome-drop": DebugViewEntry(prepare: { $0.closeProject() }, make: { s in
                AnyView(WelcomeView(state: s, dropTargeted: true))
            }),
        ]
    }
}

/// 把对话框内容放在窗口中间预览（截图用；真实使用时它们是 sheet）
struct DialogPreview<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        ZStack {
            Color.black.opacity(0.15)
            content()
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .windowBackgroundColor)))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .shadow(color: .black.opacity(0.3), radius: 20, y: 6)
        }
    }
}

/// 合成一个演示工程（降 A 大调的一小段旋律 + 简单和弦伴奏），只放在内存里，不写任何文件
@MainActor
enum DemoProject {
    static func ensure(_ state: AppState) {
        guard !state.hasProject else { return }
        install(state)
    }

    /// 演示剪辑：在 6%、35%、50%、70%、90% 处拆开，删掉开头、中间一段和结尾（只用公开的剪辑操作，和用户点按钮一样）
    static func applyDemoClips(_ state: AppState) {
        let d = state.recordingDuration
        guard d > 2 else { return }
        for f in [0.06, 0.35, 0.5, 0.7, 0.9] { state.splitClip(at: d * f) }
        state.deleteClips([0, 2, 5])
        state.clearTimelineSelection()
    }

    static func install(_ state: AppState) {
        let sr = 44100.0
        let hop = 256
        let duration = 24.0
        let n = Int(duration * sr)
        // (MIDI, 开始秒, 时长秒, 跑调音分)
        let melody: [(Int, Double, Double, Double)] = [
            (68, 0.60, 0.55, -28), (70, 1.20, 0.45, 15), (72, 1.70, 0.90, -35), (70, 2.70, 0.40, 22),
            (68, 3.15, 1.10, -12), (65, 4.45, 0.50, 30), (67, 5.00, 0.45, -20), (68, 5.50, 1.30, 8),
            (72, 7.10, 0.50, -40), (73, 7.65, 0.45, 18), (75, 8.15, 1.20, -25), (73, 9.45, 0.40, 35),
            (72, 9.90, 0.55, -15), (70, 10.50, 1.40, 12), (68, 12.30, 0.50, -30), (70, 12.85, 0.45, 20),
            (72, 13.35, 0.50, -10), (77, 13.90, 1.10, -45), (75, 15.05, 0.50, 25), (73, 15.60, 0.45, -18),
            (72, 16.10, 1.50, 10), (70, 17.95, 0.50, -22), (68, 18.50, 0.50, 28), (67, 19.05, 0.45, -16),
            (68, 19.55, 2.40, -8),
        ]
        var vocal = [Float](repeating: 0, count: n)
        let frames = n / hop + 1
        var freqs = [Float](repeating: 0, count: frames)
        var conf = [Float](repeating: 0, count: frames)
        var rms = [Float](repeating: -90, count: frames)
        var notes: [Note] = []
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func noise() -> Float {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: seed >> 11) % 2000) / 1000 - 1
        }
        for (idx, (midi, start, len, cents)) in melody.enumerated() {
            let s0 = Int(start * sr), s1 = min(n, Int((start + len) * sr))
            var phase = 0.0
            for i in s0..<s1 {
                let t = Double(i - s0) / sr
                let vib = t > 0.3 ? 0.35 * sin(2 * .pi * 5.4 * t) * min(1, (t - 0.3) / 0.3) : 0
                let glide = t < 0.06 ? -0.6 * (1 - t / 0.06) : 0
                let m = Double(midi) + cents / 100 + vib + glide
                let f = 440 * pow(2, (m - 69) / 12)
                phase += 2 * .pi * f / sr
                let env = min(1, t / 0.04) * min(1, (len - t) / 0.08)
                var v = 0.0
                for h in 1...6 { v += sin(phase * Double(h)) / Double(h * h) }
                vocal[i] = Float(0.22 * env * v) + noise() * 0.002
            }
            let f0 = Int((start / (Double(hop) / sr)).rounded()), f1 = min(frames, Int(((start + len) / (Double(hop) / sr)).rounded()))
            for fr in f0..<f1 {
                let t = Double(fr * hop) / sr - start
                let vib = t > 0.3 ? 0.35 * sin(2 * .pi * 5.4 * t) * min(1, (t - 0.3) / 0.3) : 0
                let glide = t < 0.06 ? -0.6 * (1 - max(t, 0) / 0.06) : 0
                freqs[fr] = Float(440 * pow(2, (Double(midi) + cents / 100 + vib + glide - 69) / 12))
                conf[fr] = 0.92
                rms[fr] = -19
            }
            notes.append(Note(id: idx, startFrame: f0, endFrame: f1, detectedMidi: Double(midi) + cents / 100))
        }
        // 和弦伴奏：A♭ – D♭ – E♭ – Fm，每个 3 秒循环
        let chords: [[Double]] = [[56, 60, 63, 68], [61, 65, 68, 73], [63, 67, 70, 75], [65, 68, 72, 77]]
        var left = [Float](repeating: 0, count: n)
        var right = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sr
            let ci = Int(t / 3) % chords.count
            let local = t.truncatingRemainder(dividingBy: 3)
            let env = 0.5 + 0.5 * exp(-local * 1.2)
            var l = 0.0, r = 0.0
            for (k, m) in chords[ci].enumerated() {
                let f = 440 * pow(2, (m - 69) / 12)
                let v = sin(2 * .pi * f * t) * 0.045 * env
                if k % 2 == 0 { l += v * 1.2; r += v * 0.8 } else { l += v * 0.8; r += v * 1.2 }
            }
            let bass = sin(2 * .pi * 440 * pow(2, (chords[ci][0] - 12 - 69) / 12) * t) * 0.08 * env
            left[i] = Float(l + bass)
            right[i] = Float(r + bass)
        }
        let track = PitchTrack(sampleRate: sr, hopSize: hop, frequencies: freqs, confidence: conf, rmsDb: rms)
        let key = MusicalKey(tonic: 8, scale: .major)
        let analysis = VocalAnalysis(track: track, notes: notes, detectedKey: key,
                                     breaths: [BreathRegion(startSample: Int(6.85 * sr), endSample: Int(7.05 * sr), confidence: 0.8)],
                                     activeRMSDb: -19, peakDb: -3)
        var project = Project(name: "演示：小情歌", sampleRate: sr, hasBacking: true, separated: true,
                              sourceFileName: "小情歌.m4a", presetID: PresetLibrary.defaultPresetID)
        project.pitch.key = key
        project.mix.vocal.inputTrimDb = AppState.autoTrim(activeRMSDb: -19)
        project.mix.backing.inputTrimDb = project.mix.vocal.inputTrimDb
        PresetLibrary.defaultPreset.apply(to: &project)
        project.noteEdits[9] = NoteEdit(targetMidi: 74)
        project.noteEdits[17] = NoteEdit(bypass: true)
        state.installInMemory(project: project, analysis: analysis, vocal: vocal, tuned: nil,
                              backing: AudioData(channels: [left, right], sampleRate: sr))
        state.seek(to: 3.4)
        state.selectedNoteIDs = [9]
    }
}
