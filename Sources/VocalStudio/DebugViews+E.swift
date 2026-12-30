import SwiftUI
import VocalPitch

// 【E 负责】在这里登记 E 的调试视图（--snapshot --view <名字>）：
//   pitch-editor        音高编辑器（没有打开工程时用约 20 秒的假数据）
//   pitch-inspector     检查器“修音”页（同上）
//   pitch-editor-full   音高编辑器缩放到全曲
//   pitch-editor-empty  没有分析结果时的空状态
//   pitch-inspector-one 检查器，只选中一个手动改过的音
//   pitch-editor-bench  测量画布重画耗时（写到标准错误）
//   pitch-editor-selftest 交互自检（合成鼠标/键盘事件，结果写到标准错误）
// 可以加 --fixture <pitchnet-reference.json> 用 PitchNet 的整首歌分析代替假数据。
extension DebugViews {
    static var e: [String: DebugViewEntry] {
        [
            "timing-editor": DebugViewEntry(prepare: { state in
                prepareE(state)
                guard let a = state.analysis else { return }
                if state.projectURL == nil {
                    var shifted = a
                    let frames = Int((0.09 / a.track.frameDuration).rounded())
                    for i in shifted.notes.indices {
                        shifted.notes[i].startFrame += frames
                        shifted.notes[i].endFrame += frames
                    }
                    shifted.track.frequencies.insert(contentsOf: [Float](repeating: 0, count: frames), at: 0)
                    let guide = TimingGuide(name: "节奏对比示例", analysis: shifted)
                    var setting = TimingSettings()
                    setting.align(a, to: guide)
                    state.updateTiming { $0 = setting }
                }
                state.visibleDuration = 5
                if let note = a.notes.dropFirst(2).first {
                    state.visibleStart = max(0, a.track.time(ofFrame: note.startFrame) - 1.5)
                    state.selectedNoteIDs = [note.id]
                }
            }, make: { AnyView(ContentView(state: $0)) }),
            "pitch-editor": DebugViewEntry(prepare: { prepareE($0) }, make: { AnyView(PitchEditorView(state: $0)) }),
            "pitch-inspector": DebugViewEntry(prepare: { prepareE($0) }, make: { state in
                AnyView(PitchInspectorView(state: state).background(Color(nsColor: .windowBackgroundColor)))
            }),
            "pitch-editor-full": DebugViewEntry(prepare: { state in
                prepareE(state)
                let total = state.analysis.map { Double($0.track.frameCount) * $0.track.frameDuration } ?? 10
                state.visibleStart = 0
                state.visibleDuration = total
            }, make: { AnyView(PitchEditorView(state: $0)) }),
            "pitch-editor-empty": DebugViewEntry(make: { AnyView(PitchEditorView(state: $0)) }),
            "pitch-inspector-one": DebugViewEntry(prepare: { state in
                prepareE(state)
                if let notes = state.analysis?.notes, notes.count > 5 { state.selectedNoteIDs = [notes[5].id] }
            }, make: { state in
                AnyView(PitchInspectorView(state: state).background(Color(nsColor: .windowBackgroundColor)))
            }),
            // 交互自检：发合成的鼠标/键盘事件，结果写到标准错误（建议 --wait 6）
            "pitch-editor-selftest": DebugViewEntry(prepare: { state in
                prepareE(state)
                state.selectedNoteIDs = []
                if let a = state.analysis { state.project?.noteEdits = [:]; _ = a }
                PitchEditorSelfTest.schedule(state)
            }, make: { AnyView(PitchEditorView(state: $0)) }),
            // 画布绘制耗时（全曲缩放，最坏情况），结果写到标准错误
            "pitch-editor-bench": DebugViewEntry(prepare: { state in
                prepareE(state)
                benchmark(state)
            }, make: { AnyView(PitchEditorView(state: $0)) }),
        ]
    }

    @MainActor private static func benchmark(_ state: AppState) {
        guard let a = state.analysis else { return }
        let total = Double(a.track.frameCount) * a.track.frameDuration
        let size = CGSize(width: 1056, height: 578)
        func run(_ label: String, start: Double, duration: Double) {
            state.visibleStart = start
            state.visibleDuration = duration
            func renderOnce() {
                let renderer = ImageRenderer(content: PitchEditorContentLayer(state: state, size: size, preview: [:], dark: true)
                    .frame(width: size.width, height: size.height))
                renderer.scale = 2
                _ = renderer.cgImage
            }
            renderOnce()
            let n = 30
            let t0 = Date()
            for i in 0..<n {
                state.visibleStart = start + Double(i % 2) * 0.01   // 每次都真的重画
                renderOnce()
            }
            let ms = Date().timeIntervalSince(t0) * 1000 / Double(n)
            let msg = String(format: "bench %@：%d 帧、%d 个音，每次重画 %.2f ms\n", label, a.track.frameCount, a.notes.count, ms)
            FileHandle.standardError.write(msg.data(using: .utf8)!)
        }
        run("全曲", start: 0, duration: total)
        run("12 秒", start: min(20, max(0, total - 12)), duration: min(12, total))
        state.visibleStart = 0
        state.visibleDuration = min(total, 12.5)
    }

    @MainActor private static func prepareE(_ state: AppState) {
        if state.analysis != nil {
            // 打开了真实工程：只摆一下选中和可视范围，方便看效果
            if let notes = state.analysis?.notes, notes.count > 4, state.selectedNoteIDs.isEmpty {
                state.selectedNoteIDs = [notes[2].id]
            }
            return
        }
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--fixture"), i + 1 < args.count,
           let a = PitchEditorDemoData.loadReference(path: args[i + 1]) {
            PitchEditorDemoData.install(a, into: state, name: "PitchNet 参考", demoEdits: true)
            state.visibleStart = 20
            state.visibleDuration = 14
            return
        }
        PitchEditorDemoData.install(PitchEditorDemoData.makeAnalysis(), into: state, name: "示例：抒情歌片段", demoEdits: true)
        // 调试开关：--e-hard 电音模式，--e-off 关闭修音，--e-chromatic 半音阶
        if args.contains("--e-hard") { state.project?.pitch.style = .hard }
        if args.contains("--e-off") { state.project?.pitch.enabled = false }
        if args.contains("--e-chromatic") { state.project?.pitch.key = .chromatic }
        if let p = state.project?.pitch, let a = state.analysis {
            state.correctedCurve = PitchCorrector.correctedMidiCurve(analysis: a, settings: p, edits: state.noteEdits)
        }
    }
}
