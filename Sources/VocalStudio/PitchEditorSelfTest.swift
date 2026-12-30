import SwiftUI
import AppKit
import VocalPitch

// 【E 负责】调试用的交互自检（只在 --snapshot --view pitch-editor-selftest 时运行）：
// 给真正的编辑器窗口发合成的鼠标/键盘事件，检查单击选中、⇧ 加选、点空白取消、拖动吸附半音、⌥ 细调、
// 框选、↑ 升半音、Delete 恢复、双击恢复、标尺跳转、⇧ 拖出循环区是否正确。结果写到标准错误。
// （应用 target 不能被测试 target 依赖，所以用这种方式做端到端验证。）

@MainActor
enum PitchEditorSelfTest {
    static func schedule(_ state: AppState) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { run(state) }
    }

    private static var passed = 0
    private static var failed = 0

    private static func log(_ s: String) {
        FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
    }

    private static func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        if ok { passed += 1; log("selftest ✓ \(name)") } else { failed += 1; log("selftest ✗ \(name) \(detail())") }
    }

    private static func pump(_ s: Double) {
        let until = Date().addingTimeInterval(s)
        while Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    }

    static func run(_ state: AppState) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
              let content = window.contentView,
              let analysis = state.analysis else {
            log("selftest: 找不到窗口或数据"); return
        }
        let H = content.bounds.height, W = content.bounds.width
        let kw = PitchEditorView.keyboardWidth, rh = PitchEditorView.rulerHeight
        let canvas = CGSize(width: W - kw, height: H - rh)
        func geo() -> PitchEditorGeometry {
            PitchEditorGeometry(size: canvas, startTime: state.visibleStart, duration: state.visibleDuration,
                                lowMidi: state.visibleLowMidi, highMidi: state.visibleHighMidi)
        }
        let hop = analysis.track.frameDuration
        let notes = analysis.notes
        /// 音块中心在窗口里的位置（左上角为原点）
        func center(_ n: Note) -> CGPoint {
            let g = geo()
            let t = (Double(n.startFrame) + Double(n.endFrame)) / 2 * hop
            return CGPoint(x: kw + g.x(time: t), y: rh + g.y(midi: state.correctedCenter(of: n)))
        }
        func point(time t: Double, midi m: Double) -> CGPoint {
            let g = geo()
            return CGPoint(x: kw + g.x(time: t), y: rh + g.y(midi: m))
        }
        var eventNumber = 0
        func mouse(_ type: NSEvent.EventType, _ p: CGPoint, _ mods: NSEvent.ModifierFlags = [], clicks: Int = 1) {
            eventNumber += 1
            guard let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: p.x, y: H - p.y), modifierFlags: mods,
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: eventNumber, clickCount: clicks,
                                             pressure: type == .leftMouseUp ? 0 : 1) else { return }
            NSApp.sendEvent(e)
            pump(0.04)
        }
        func click(_ p: CGPoint, _ mods: NSEvent.ModifierFlags = [], clicks: Int = 1) {
            mouse(.leftMouseDown, p, mods, clicks: clicks)
            mouse(.leftMouseUp, p, mods, clicks: clicks)
        }
        func drag(_ a: CGPoint, _ b: CGPoint, _ mods: NSEvent.ModifierFlags = []) {
            mouse(.leftMouseDown, a, mods)
            for i in 1...8 {
                let f = CGFloat(i) / 8
                mouse(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f), mods)
            }
            mouse(.leftMouseUp, b, mods)
            pump(0.05)
        }
        func key(_ code: UInt16, _ chars: String, _ mods: NSEvent.ModifierFlags = []) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: mods,
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                               isARepeat: false, keyCode: code) else { continue }
                window.sendEvent(e)
                pump(0.04)
            }
        }
        guard notes.count > 8 else { log("selftest: 音符太少"); return }
        runMathChecks()
        pump(0.2)

        // 1. 单击选中
        click(center(notes[1]))
        check(state.selectedNoteIDs == [notes[1].id], "单击音块选中", "\(state.selectedNoteIDs)")
        // 2. ⇧ 加选
        click(center(notes[2]), .shift)
        check(state.selectedNoteIDs == [notes[1].id, notes[2].id], "⇧ 单击加选", "\(state.selectedNoteIDs)")
        // 3. ⌘ 单击切换（取消选中）
        click(center(notes[2]), .command)
        check(state.selectedNoteIDs == [notes[1].id], "⌘ 单击取消选中", "\(state.selectedNoteIDs)")
        // 4. 点空白取消选择
        click(point(time: 0.3, midi: state.visibleHighMidi - 1))
        check(state.selectedNoteIDs.isEmpty, "点空白取消选择", "\(state.selectedNoteIDs)")

        // 5. 拖动吸附：往上拖 1.2 个半音 → 目标 = round(显示位置 + 1.2)
        let n4 = notes[4]
        let shown4 = state.correctedCenter(of: n4)
        let p4 = center(n4)
        let up = CGFloat(1.2 * geo().pixelsPerSemitone)
        drag(p4, CGPoint(x: p4.x, y: p4.y - up))
        let t4 = state.noteEdit(for: n4.id).targetMidi
        check(t4 == (shown4 + 1.2).rounded(), "拖动吸附到半音", "得到 \(String(describing: t4))，应为 \((shown4 + 1.2).rounded())")
        check(abs(state.correctedCenter(of: n4) - (shown4 + 1.2).rounded()) < 1e-9, "拖动后音块完全对准新目标")

        // 5b. 慢慢拖（超过 0.6 秒、中途改了好几次目标）也只算一步撤销：撤销一次就回到拖动前
        let n5 = notes[5]
        let before5 = state.noteEdits[n5.id]
        let p5 = center(n5)
        let step5 = CGFloat(geo().pixelsPerSemitone)
        mouse(.leftMouseDown, p5)
        for i in 1...3 {
            // 每次改一个半音，中间停 0.7 秒（比 0.6 秒的“连续修改合并”窗口长）
            mouse(.leftMouseDragged, CGPoint(x: p5.x, y: p5.y - step5 * CGFloat(i)))
            pump(0.7)
        }
        mouse(.leftMouseUp, CGPoint(x: p5.x, y: p5.y - step5 * 3))
        pump(0.05)
        let after5 = state.noteEdits[n5.id]
        check(after5?.targetMidi != nil && after5 != before5, "慢慢拖动改了目标", "\(String(describing: after5))")
        state.undo()
        check(state.noteEdits[n5.id] == before5, "一次拖动 = 一步撤销", "撤销一次后 \(String(describing: state.noteEdits[n5.id]))")
        state.redo()
        check(state.noteEdits[n5.id] == after5, "重做回到拖动后的位置", "\(String(describing: state.noteEdits[n5.id]))")

        // 6. ⌥ 拖动自由微调（到音分）
        let n6 = notes[6]
        let shown6 = state.correctedCenter(of: n6)
        let p6 = center(n6)
        drag(p6, CGPoint(x: p6.x, y: p6.y - CGFloat(0.3 * geo().pixelsPerSemitone)), .option)
        let t6 = state.noteEdit(for: n6.id).targetMidi ?? .nan
        check(abs(t6 - (shown6 + 0.3)) < 0.02, "⌥ 拖动细调", "得到 \(t6)，应约为 \(shown6 + 0.3)")

        // 7. 框选（从第一个音左上方的空白拖到第三个音右下方）
        let s0 = Double(notes[0].startFrame) * hop, e2 = Double(notes[2].endFrame) * hop
        let lo = [0, 1, 2].map { state.correctedCenter(of: notes[$0]) }.min()!
        let hi = [0, 1, 2].map { state.correctedCenter(of: notes[$0]) }.max()!
        drag(point(time: s0 - 0.08, midi: hi + 1.2), point(time: e2 - 0.05, midi: lo - 1.2))
        check(Set([notes[0].id, notes[1].id, notes[2].id]).isSubset(of: state.selectedNoteIDs), "框选", "\(state.selectedNoteIDs)")

        // 8. 键盘：先单击选中一个音，↑ 升半音，Delete 恢复，Esc 取消选择
        click(center(notes[0]))
        let before = state.targetMidi(of: notes[0])
        key(126, String(UnicodeScalar(0xF700)!))
        check(abs(state.targetMidi(of: notes[0]) - (before + 1)) < 1e-9, "↑ 升半音", "\(before) → \(state.targetMidi(of: notes[0]))")
        key(51, "\u{7F}")
        check(state.noteEdits[notes[0].id] == nil, "Delete 恢复自动", "\(String(describing: state.noteEdits[notes[0].id]))")
        key(53, "\u{1B}")
        check(state.selectedNoteIDs.isEmpty, "Esc 取消选择", "\(state.selectedNoteIDs)")
        click(center(notes[2]))
        key(124, String(UnicodeScalar(0xF703)!))
        check(state.selectedNoteIDs == [notes[3].id], "→ 选下一个音", "\(state.selectedNoteIDs)")
        key(123, String(UnicodeScalar(0xF702)!), .shift)
        check(state.selectedNoteIDs == [notes[2].id, notes[3].id], "⇧← 往前加选", "\(state.selectedNoteIDs)")
        key(53, "\u{1B}")

        // 9. 双击恢复自动
        click(center(n4))
        click(center(n4), clicks: 2)
        check(state.noteEdits[n4.id] == nil, "双击恢复自动", "\(String(describing: state.noteEdits[n4.id]))")

        // 水平拖动不能改变音高。中心平移，边缘只移动对应边界。
        let timingNote = notes[2]
        state.selectedNoteIDs = [timingNote.id]
        let origin = center(timingNote)
        let time = state.noteTime(timingNote)
        let xStep = CGFloat(geo().pixelsPerSecond * 0.08)
        let targetPitch = state.targetMidi(of: timingNote)
        drag(origin, CGPoint(x: origin.x + xStep, y: origin.y))
        let shifted = state.noteTime(timingNote)
        check(abs(shifted.start - time.start - 0.08) < 0.016 && abs(shifted.end - time.end - 0.08) < 0.016,
              "水平拖动移动整音", "\(time) \(shifted)")
        check(state.targetMidi(of: timingNote) == targetPitch, "移动时间保留音高")
        state.undo()
        pump(0.1)
        check(state.noteTime(timingNote) == time, "撤销节奏拖动")
        let right = CGPoint(x: kw + geo().x(time: time.end) - 3, y: origin.y)
        drag(right, CGPoint(x: right.x + xStep, y: right.y))
        let stretched = state.noteTime(timingNote)
        check(abs(stretched.start - time.start) < 0.001 && abs(stretched.end - time.end - 0.08) < 0.016,
              "拉右边缘延长音符", "\(time) \(stretched)")
        state.undo()
        pump(0.1)
        let left = CGPoint(x: kw + geo().x(time: time.start) + 3, y: origin.y)
        drag(left, CGPoint(x: left.x + xStep, y: left.y))
        let shortened = state.noteTime(timingNote)
        check(abs(shortened.end - time.end) < 0.001 && abs(shortened.start - time.start - 0.08) < 0.016,
              "拉左边缘改变起音", "\(time) \(shortened)")
        state.undo()
        pump(0.1)

        // 10. 标尺：单击跳转、⇧ 拖出循环区
        let gr = geo()
        click(CGPoint(x: kw + gr.x(time: 3.0), y: rh / 2))
        check(abs(state.transport.currentTime - 3.0) < 0.05, "点标尺跳转播放位置", "\(state.transport.currentTime)")
        drag(CGPoint(x: kw + gr.x(time: 1.0), y: rh / 2), CGPoint(x: kw + gr.x(time: 2.0), y: rh / 2), .shift)
        check(state.transport.loopEnabled && abs(state.transport.loopStart - 1) < 0.05 && abs(state.transport.loopEnd - 2) < 0.05,
              "⇧ 拖标尺设循环区", "\(state.transport.loopEnabled) \(state.transport.loopStart)–\(state.transport.loopEnd)")

        // 11. 滚轮：⌘+滚轮以鼠标为中心缩放时间、横向滚动、⌥+滚轮纵向缩放、纵向滚动平移音高
        func scroll(_ p: CGPoint, dx: Int32, dy: Int32, flags: CGEventFlags = []) {
            let screen = window.convertPoint(toScreen: NSPoint(x: p.x, y: H - p.y))
            let primaryH = NSScreen.screens.first?.frame.height ?? 0
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
            cg.location = CGPoint(x: screen.x, y: primaryH - screen.y)
            cg.flags = flags
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
            guard let e = NSEvent(cgEvent: cg) else { return }
            NSApp.sendEvent(e)
            pump(0.05)
        }
        let anchorX = kw + canvas.width * 0.3
        let anchorT = geo().time(x: anchorX - kw)
        let dur0 = state.visibleDuration
        scroll(CGPoint(x: anchorX, y: rh + 100), dx: 0, dy: 40, flags: .maskCommand)
        let zoomed = state.visibleDuration < dur0 * 0.9
        check(zoomed, "⌘+滚轮缩放时间", "\(dur0) → \(state.visibleDuration)")
        if zoomed {
            check(abs(geo().time(x: anchorX - kw) - anchorT) < 0.02, "缩放以鼠标位置为中心", "\(anchorT) → \(geo().time(x: anchorX - kw))")
            let s0 = state.visibleStart, pps = geo().pixelsPerSecond
            scroll(CGPoint(x: anchorX, y: rh + 100), dx: -60, dy: 0)
            check(abs(state.visibleStart - (s0 + 60 / pps)) < 0.01, "横向滚动", "\(s0) → \(state.visibleStart)")
            let span0 = state.visibleHighMidi - state.visibleLowMidi
            scroll(CGPoint(x: anchorX, y: rh + 100), dx: 0, dy: 30, flags: .maskAlternate)
            check(state.visibleHighMidi - state.visibleLowMidi < span0 - 0.5, "⌥+滚轮纵向缩放", "\(span0) → \(state.visibleHighMidi - state.visibleLowMidi)")
            let low0 = state.visibleLowMidi, ppst = geo().pixelsPerSemitone
            scroll(CGPoint(x: anchorX, y: rh + 100), dx: 0, dy: -40)
            check(abs(state.visibleLowMidi - (low0 - 40 / ppst)) < 0.05, "纵向滚动平移音高", "\(low0) → \(state.visibleLowMidi)")
        }

        // 最后留一个“正在拖动”的音（不松开），截图里能看到拖动预览和音块上方的音高标签
        if let n = notes.first(where: { let c = center($0); return c.x > kw + 300 && c.x < W - 200 && c.y > rh + 80 && c.y < H - 40 }) {
            let c = center(n)
            mouse(.leftMouseDown, c)
            mouse(.leftMouseDragged, CGPoint(x: c.x, y: c.y - 10))
            mouse(.leftMouseDragged, CGPoint(x: c.x, y: c.y - CGFloat(1.1 * geo().pixelsPerSemitone)))
            pump(0.1)
        }

        log("selftest: \(passed) 项通过，\(failed) 项失败")
    }

    /// 纯函数检查：坐标换算、缩放锚点、范围限制、翻页、吸附、命中测试、刻度、曲线降采样
    static func runMathChecks() {
        func approx(_ a: Double, _ b: Double, _ eps: Double = 1e-9) -> Bool { abs(a - b) <= eps }
        let g = PitchEditorGeometry(size: CGSize(width: 1000, height: 500), startTime: 10, duration: 20, lowMidi: 50, highMidi: 75)
        check(approx(Double(g.x(time: 10)), 0) && approx(Double(g.x(time: 30)), 1000), "坐标：时间 → x")
        check(approx(g.time(x: g.x(time: 17.3)), 17.3) && approx(g.midi(y: g.y(midi: 61.37)), 61.37), "坐标：往返")
        check(approx(Double(g.y(midi: 75)), 0) && approx(Double(g.y(midi: 50)), 500), "坐标：音高 → y（上高下低）")
        let r = g.noteRect(start: 11, end: 12, center: 60, heightSemitones: 0.8)
        check(approx(Double(r.minX), 50) && approx(Double(r.width), 50) && approx(Double(r.height), 16)
              && approx(Double(r.midY), Double(g.y(midi: 60))), "音块矩形")

        let z = PitchEditorMath.zoomTime(start: 10, duration: 20, anchor: 15, factor: 2, total: 100)
        check(approx(z.duration, 10) && approx((15 - z.start) / z.duration, 0.25), "时间缩放锚点不动", "\(z)")
        let z2 = PitchEditorMath.zoomTime(start: 0, duration: 20, anchor: 0, factor: 0.1, total: 95)
        check(approx(z2.duration, 95) && approx(z2.start, 0), "缩小不超过全曲", "\(z2)")
        let z4 = PitchEditorMath.zoomTime(start: 10, duration: 1, anchor: 10.5, factor: 100, total: 95)
        check(approx(z4.duration, PitchEditorMath.minDuration) && approx((10.5 - z4.start) / z4.duration, 0.5), "最小时长且锚点不动", "\(z4)")
        let p = PitchEditorMath.zoomPitch(low: 50, high: 74, anchorMidi: 56, factor: 2)
        check(approx(p.high - p.low, 12) && approx((56 - p.low) / (p.high - p.low), 0.25), "音高缩放锚点不动", "\(p)")
        let fit = PitchEditorMath.fitPitchRange(minMidi: 55.4, maxMidi: 72.6)
        check(approx(fit.low, 52) && approx(fit.high, 76), "全曲音高上下各留 3 个半音", "\(fit)")
        let c2 = PitchEditorMath.clampTimeRange(start: 90, duration: 10, total: 95)
        check(approx(c2.start, 85), "可视范围右端夹紧", "\(c2)")

        check(PitchEditorMath.followPage(playhead: 15, start: 10, duration: 10, total: 95) == nil, "未到 90% 不翻页")
        let fp = PitchEditorMath.followPage(playhead: 19.2, start: 10, duration: 10, total: 95)
        check(fp.map { $0 > 18.5 && $0 < 19.2 } ?? false, "超过 90% 翻页", "\(String(describing: fp))")

        check(approx(PitchEditorMath.dragTarget(displayedCenter: 67.8, delta: 0.1, fine: false), 68), "拖动吸附到最近半音")
        check(approx(PitchEditorMath.dragTarget(displayedCenter: 67.8, delta: 0.123, fine: true), 67.92), "⌥ 自由到音分")
        let gt = PitchEditorMath.groupDragTargets(anchorID: 1, startTargets: [1: 68, 2: 63, 3: 70.3],
                                                  displayedCenters: [1: 67.8, 2: 63.1, 3: 70.2], delta: 1.1, fine: false)
        check(approx(gt[1]!, 69) && approx(gt[2]!, 64) && approx(gt[3]!, 71.3), "多选整体移动", "\(gt)")

        let cands: [(id: Int, rect: CGRect)] = [(1, CGRect(x: 0, y: 0, width: 50, height: 16)),
                                                (2, CGRect(x: 40, y: 0, width: 50, height: 16)),
                                                (3, CGRect(x: 200, y: 100, width: 2, height: 3))]
        check(PitchEditorMath.hitTest(CGPoint(x: 45, y: 8), candidates: cands) == 2, "重叠时点中上面的音")
        check(PitchEditorMath.hitTest(CGPoint(x: 10, y: 30), candidates: cands) == nil, "点空白")
        check(PitchEditorMath.hitTest(CGPoint(x: 203, y: 97), candidates: cands) == 3, "很小的音块放宽命中范围")
        check(PitchEditorMath.notesIntersecting(CGRect(x: 30, y: 5, width: 15, height: 2), candidates: cands) == [1, 2], "选框相交")

        check(PitchEditorMath.timeTicks(pixelsPerSecond: 100).major == 1, "刻度：100 像素/秒 → 1 秒")
        check(PitchEditorMath.formatTime(65, step: 1) == "1:05" && PitchEditorMath.formatTime(5.5, step: 0.5) == "0:05.5",
              "时间文字", PitchEditorMath.formatTime(5.5, step: 0.5))

        let hop = 256.0 / 44100
        var vals = [Float](repeating: .nan, count: 16384)
        for i in 100..<8000 { vals[i] = 60 + Float(sin(Double(i) * 0.4)) * 0.5 }
        for i in 8100..<16000 { vals[i] = 65 }
        vals[9000] = 77; vals[9001] = 77          // 两帧八度误判
        let full = PitchEditorGeometry(size: CGSize(width: 1000, height: 400), startTime: 0, duration: 95.1, lowMidi: 50, highMidi: 80)
        let t0 = Date()
        let segs = PitchEditorMath.curveSegments(values: vals, hopSeconds: hop, geometry: full)
        let ms = Date().timeIntervalSince(t0) * 1000
        let pts = segs.reduce(0) { $0 + $1.count }
        check(pts <= 2 * 1000 + 8, "全曲按像素降采样", "\(pts) 点")
        check(segs.allSatisfy { $0.allSatisfy { $0.y > full.y(midi: 70) } }, "八度误判的帧不画")
        check(segs.count == 3, "无声处和跳变处断开", "\(segs.count) 段")
        log(String(format: "selftest   （16384 帧全曲降采样 %.2f ms）", ms))
    }
}
