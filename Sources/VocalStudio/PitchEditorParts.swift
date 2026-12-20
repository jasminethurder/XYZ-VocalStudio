import SwiftUI
import AppKit
import VocalPitch

// 【E 负责】音高编辑器的组成部分：左侧钢琴键条、顶部时间标尺、播放头/循环区覆盖层、滚轮/捏合事件接收。

// MARK: - 钢琴键条

/// 竖放的钢琴键：键的“后端”在左（黑键从左边伸出来），弹奏的一端在右。
/// 白键浅色、整宽，相邻白键之间留一条细缝；黑键深色、窄一些（约 60% 宽），压在白键上；C 键上标音名（C3、C4…）。
/// 调内音在最右边有一条细色条（主音更醒目），悬停的键高亮并显示音名。
struct PitchEditorKeyboard: View, Equatable {
    var lowMidi: Double
    var highMidi: Double
    var key: MusicalKey
    var hoverMidi: Int?
    var dark: Bool

    var body: some View {
        Canvas(opaque: true, rendersAsynchronously: false) { ctx, size in
            let p = PitchEditorPalette(dark ? .dark : .light)
            let g = PitchEditorGeometry(size: size, startTime: 0, duration: 1, lowMidi: lowMidi, highMidi: highMidi)
            let w = size.width
            let rowH = CGFloat(g.pixelsPerSemitone)
            let markW: CGFloat = 3                      // 右边缘调内音色条的宽度
            let keyRight = w - markW                    // 键的右端（色条在它右边）
            let blackWidth = (keyRight * 0.60).rounded()
            let gap: CGFloat = rowH >= 7 ? 1 : (rowH >= 3.5 ? 0.5 : 0)   // 白键之间的缝
            let radius = min(3, max(0, rowH * 0.25))

            // 缝的颜色就是底色
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(p.keyGap))

            var whites = Path(), blacks = Path(), blackShine = Path(), marks = Path(), tonicMarks = Path()
            var hoverWhite: Path? = nil, hoverBlack: Path? = nil
            let rows = g.visibleSemitoneRows
            // 白键（往外多算一个键，保证边上的白键画完整）
            for m in (rows.lowerBound - 2)...(rows.upperBound + 2) where !PitchEditorLayout.isBlackKey(m) {
                let ext = PitchEditorMath.whiteKeyExtent(m)
                let top = g.y(midi: ext.top), bottom = g.y(midi: ext.bottom)
                guard bottom > -2, top < size.height + 2 else { continue }
                let r = CGRect(x: 0, y: top + gap / 2, width: keyRight, height: max(0.5, bottom - top - gap))
                let shape = PitchEditorKeyboard.keyShape(r, radius: radius)
                whites.addPath(shape)
                if m == hoverMidi { hoverWhite = shape }
            }
            // 黑键
            for m in rows where PitchEditorLayout.isBlackKey(m) {
                let top = g.y(midi: Double(m) + 0.5), bottom = g.y(midi: Double(m) - 0.5)
                let inset = min(0.75, rowH * 0.08)
                let r = CGRect(x: 0, y: top + inset, width: blackWidth, height: max(1, bottom - top - 2 * inset))
                let shape = PitchEditorKeyboard.keyShape(r, radius: min(2.5, radius))
                blacks.addPath(shape)
                if rowH >= 6 {
                    // 黑键上沿一道浅色高光，看起来有立体感
                    blackShine.addRect(CGRect(x: 1, y: r.minY + 1, width: max(0, r.width - 4), height: max(0.5, r.height * 0.18)))
                }
                if m == hoverMidi { hoverBlack = shape }
            }
            // 调内音色条
            for m in rows where key.scale != .chromatic {
                let pc = ((m % 12) + 12) % 12
                guard key.contains(pitchClass: pc) else { continue }
                let top = g.y(midi: Double(m) + 0.5), bottom = g.y(midi: Double(m) - 0.5)
                let r = CGRect(x: w - markW, y: top + 0.5, width: markW - 0.5, height: max(0.5, bottom - top - 1))
                if pc == key.tonic { tonicMarks.addRect(r) } else { marks.addRect(r) }
            }

            ctx.fill(Path(CGRect(x: keyRight, y: 0, width: markW, height: size.height)), with: .color(p.keyMarkColumn))
            ctx.fill(whites, with: .linearGradient(Gradient(colors: [p.whiteKeyBack, p.whiteKey]),
                                                   startPoint: CGPoint(x: 0, y: 0), endPoint: CGPoint(x: keyRight, y: 0)))
            // 悬停的白键先画（黑键要压在它上面）
            if let hs = hoverWhite { ctx.fill(hs, with: .color(Color.vocalAccent.opacity(0.85))) }
            ctx.fill(blacks, with: .linearGradient(Gradient(colors: [p.blackKey, p.blackKeyFront]),
                                                   startPoint: CGPoint(x: 0, y: 0), endPoint: CGPoint(x: blackWidth, y: 0)))
            ctx.fill(blackShine, with: .color(Color.white.opacity(dark ? 0.10 : 0.16)))
            if let hs = hoverBlack { ctx.fill(hs, with: .color(Color.vocalAccent.opacity(0.9))) }
            ctx.fill(marks, with: .color(Color.vocalAccent.opacity(0.40)))
            ctx.fill(tonicMarks, with: .color(Color.vocalAccent))

            // C 键标音名（白键 C 占 1.5 行高，行高 ≥ 5 时放得下）
            if rowH >= 5 {
                let fs = min(10, max(7.5, rowH * 0.8))
                for m in rows where ((m % 12) + 12) % 12 == 0 && m != hoverMidi {
                    let ext = PitchEditorMath.whiteKeyExtent(m)
                    let y = (g.y(midi: ext.top) + g.y(midi: ext.bottom)) / 2
                    let t = Text(PitchMath.noteName(m)).font(.system(size: fs, weight: .semibold)).foregroundColor(p.keyLabel)
                    ctx.draw(t, at: CGPoint(x: keyRight - 3, y: y), anchor: .trailing)
                }
            }
            if let hm = hoverMidi {
                let y = (g.y(midi: Double(hm) + 0.5) + g.y(midi: Double(hm) - 0.5)) / 2
                let fs = min(10.5, max(8.5, rowH * 0.8))
                let t = Text(PitchMath.noteName(hm)).font(.system(size: fs, weight: .bold)).foregroundColor(.white)
                ctx.draw(t, at: CGPoint(x: keyRight - 3, y: y), anchor: .trailing)
            }
            // 右边缘分隔线
            var edge = Path(); edge.move(to: CGPoint(x: w - 0.5, y: 0)); edge.addLine(to: CGPoint(x: w - 0.5, y: size.height))
            ctx.stroke(edge, with: .color(p.keyboardEdge), lineWidth: 1)
        }
    }

    /// 右端圆角、左端直角的键形（键从左边“伸出来”）
    static func keyShape(_ r: CGRect, radius: CGFloat) -> Path {
        let rr = min(radius, r.height / 2, r.width / 2)
        guard rr > 0.2 else { return Path(r) }
        return Path(roundedRect: r, cornerRadii: RectangleCornerRadii(topLeading: 0, bottomLeading: 0,
                                                                      bottomTrailing: rr, topTrailing: rr))
    }
}

// MARK: - 时间标尺

struct PitchEditorRuler: View {
    let state: AppState
    var total: Double
    var dark: Bool

    private enum Mode { case none, seek, newLoop, loopStart, loopEnd }
    @State private var mode: Mode = .none
    @State private var anchorTime: Double = 0

    var body: some View {
        GeometryReader { geo in
            let g = geometry(geo.size)
            ZStack(alignment: .topLeading) {
                PitchEditorRulerTicks(start: state.visibleStart, duration: state.visibleDuration,
                                      loopEnabled: state.transport.loopEnabled,
                                      loopStart: state.transport.loopStart, loopEnd: state.transport.loopEnd,
                                      dark: dark)
                    .equatable()
                PitchEditorRulerPlayhead(transport: state.transport, geometry: g, dark: dark)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in dragChanged(v, g) }
                .onEnded { v in dragEnded(v, g) })
            .help("点击或拖动：跳到这个位置。按住 ⇧ 拖动：设置循环区（拖动循环区两端可以调整）")
        }
    }

    private func geometry(_ size: CGSize) -> PitchEditorGeometry {
        PitchEditorGeometry(size: size, startTime: state.visibleStart, duration: state.visibleDuration, lowMidi: 0, highMidi: 1)
    }

    private func clampTime(_ t: Double) -> Double { min(max(t, 0), max(total, 0)) }

    private func dragChanged(_ v: DragGesture.Value, _ g: PitchEditorGeometry) {
        let t = clampTime(g.time(x: v.location.x))
        if mode == .none {
            let tr = state.transport
            let x0 = v.startLocation.x
            let hasLoop = tr.loopEnd > tr.loopStart + 1e-6
            let mods = PitchEditorModifiers.current()
            if hasLoop && tr.loopEnabled && abs(x0 - g.x(time: tr.loopStart)) <= 5 {
                mode = .loopStart
            } else if hasLoop && tr.loopEnabled && abs(x0 - g.x(time: tr.loopEnd)) <= 5 {
                mode = .loopEnd
            } else if mods.contains(.shift) || mods.contains(.option) {
                mode = .newLoop
                anchorTime = clampTime(g.time(x: x0))
            } else {
                mode = .seek
            }
        }
        let tr = state.transport
        switch mode {
        case .seek:
            state.seek(to: t)
        case .newLoop:
            if abs(v.translation.width) > 3 {
                setLoop(min(anchorTime, t), max(anchorTime, t))
            }
        case .loopStart:
            setLoop(min(t, tr.loopEnd - 0.1), tr.loopEnd)
        case .loopEnd:
            setLoop(tr.loopStart, max(t, tr.loopStart + 0.1))
        case .none:
            break
        }
    }

    private func dragEnded(_ v: DragGesture.Value, _ g: PitchEditorGeometry) {
        if mode == .newLoop && abs(v.translation.width) <= 3 {
            state.seek(to: clampTime(g.time(x: v.location.x)))
        }
        mode = .none
    }

    /// 设置循环区（AppState.setLoop 会顺便打开循环并同步到播放引擎）
    private func setLoop(_ a: Double, _ b: Double) {
        guard b - a >= 0.1 else { return }
        state.setLoop(start: a, end: b)
    }
}

/// 标尺刻度和循环条（不依赖播放位置，播放时不重画）
struct PitchEditorRulerTicks: View, Equatable {
    var start: Double
    var duration: Double
    var loopEnabled: Bool
    var loopStart: Double
    var loopEnd: Double
    var dark: Bool

    var body: some View {
        Canvas(opaque: true, rendersAsynchronously: false) { ctx, size in
            let p = PitchEditorPalette(dark ? .dark : .light)
            let g = PitchEditorGeometry(size: size, startTime: start, duration: duration, lowMidi: 0, highMidi: 1)
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(p.rulerBackground))
            let h = size.height

            // 循环区
            if loopEnd > loopStart {
                let x0 = g.x(time: loopStart), x1 = g.x(time: loopEnd)
                let r = CGRect(x: x0, y: h - 6, width: max(2, x1 - x0), height: 5)
                let c = loopEnabled ? Color.vocalAccent.opacity(0.85) : Color.secondary.opacity(0.45)
                ctx.fill(Path(roundedRect: r, cornerRadius: 2), with: .color(c))
                ctx.fill(Path(CGRect(x: x0, y: 0, width: max(2, x1 - x0), height: h)),
                         with: .color(loopEnabled ? Color.vocalAccent.opacity(0.10) : Color.secondary.opacity(0.06)))
            }

            let ticks = PitchEditorMath.timeTicks(pixelsPerSecond: g.pixelsPerSecond, minLabelSpacing: 58)
            var minor = Path(), major = Path()
            if ticks.minor * g.pixelsPerSecond >= 5 {
                for t in PitchEditorMath.tickPositions(start: start, end: start + duration, step: ticks.minor) {
                    let x = g.x(time: t).rounded() + 0.5
                    minor.move(to: CGPoint(x: x, y: h - 4)); minor.addLine(to: CGPoint(x: x, y: h))
                }
            }
            for t in PitchEditorMath.tickPositions(start: start - ticks.major, end: start + duration, step: ticks.major) {
                let x = g.x(time: t).rounded() + 0.5
                major.move(to: CGPoint(x: x, y: h - 9)); major.addLine(to: CGPoint(x: x, y: h))
                let label = Text(PitchEditorMath.formatTime(t, step: ticks.major))
                    .font(.system(size: 10, weight: .regular).monospacedDigit())
                    .foregroundColor(p.rulerText)
                ctx.draw(label, at: CGPoint(x: x + 4, y: h / 2 - 2), anchor: .leading)
            }
            ctx.stroke(minor, with: .color(p.rulerTick.opacity(0.6)), lineWidth: 1)
            ctx.stroke(major, with: .color(p.rulerTick), lineWidth: 1)
            var bottom = Path(); bottom.move(to: CGPoint(x: 0, y: h - 0.5)); bottom.addLine(to: CGPoint(x: size.width, y: h - 0.5))
            ctx.stroke(bottom, with: .color(p.keyboardEdge), lineWidth: 1)
        }
    }
}

/// 播放位置插值：transport 约 30 Hz 更新，这里用动画时钟在两次更新之间外推，播放头在 60 fps 下也平滑
@MainActor final class PitchEditorPlayClock {
    var lastTime: Double = 0
    var stamp: Date = .distantPast

    func update(_ t: Double) { lastTime = t; stamp = Date() }

    func time(now: Date, transport: TransportState) -> Double {
        guard transport.isPlaying else { return transport.currentTime }
        var t = lastTime + min(0.1, max(0, now.timeIntervalSince(stamp)))
        if transport.loopEnabled && transport.loopEnd > transport.loopStart && lastTime <= transport.loopEnd {
            t = min(t, transport.loopEnd)
        }
        return t
    }
}

struct PitchEditorRulerPlayhead: View {
    let transport: TransportState
    var geometry: PitchEditorGeometry
    var dark: Bool
    @State private var clock = PitchEditorPlayClock()

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: !transport.isPlaying)) { tl in
            let t = transport.isPlaying ? clock.time(now: tl.date, transport: transport) : transport.currentTime
            let x = geometry.x(time: t)
            Canvas(rendersAsynchronously: false) { ctx, size in
                guard x >= -6, x <= size.width + 6 else { return }
                var tri = Path()
                tri.move(to: CGPoint(x: x - 5, y: size.height - 8))
                tri.addLine(to: CGPoint(x: x + 5, y: size.height - 8))
                tri.addLine(to: CGPoint(x: x, y: size.height))
                tri.closeSubpath()
                ctx.fill(tri, with: .color(Color.vocalAccent))
            }
            .allowsHitTesting(false)
        }
        .onChange(of: transport.currentTime, initial: true) { _, t in clock.update(t) }
    }
}

// MARK: - 播放头 + 循环区覆盖层（只有这一层随播放位置重画）

struct PitchEditorTransportLayer: View {
    let state: AppState
    var size: CGSize
    var total: Double
    var dark: Bool
    @State private var clock = PitchEditorPlayClock()

    var body: some View {
        let tr = state.transport
        let g = PitchEditorGeometry(size: size, startTime: state.visibleStart, duration: state.visibleDuration,
                                    lowMidi: 0, highMidi: 1)
        let p = PitchEditorPalette(dark ? .dark : .light)
        ZStack(alignment: .topLeading) {
            // 剪辑删掉的部分：压暗 + 斜线（这里的音不会播放和导出）
            DeletedRegionsMask(gaps: state.timelineGaps, startTime: state.visibleStart, visibleDuration: state.visibleDuration,
                               label: "已删除 · 不播放也不导出", dark: dark)
                .equatable()
            if tr.loopEnd > tr.loopStart && tr.loopEnabled {
                let x0 = g.x(time: tr.loopStart), x1 = g.x(time: tr.loopEnd)
                if x1 > 0 && x0 < size.width {
                    Rectangle()
                        .fill(p.loopFill)
                        .overlay(alignment: .leading) { Rectangle().fill(p.loopEdge).frame(width: 1) }
                        .overlay(alignment: .trailing) { Rectangle().fill(p.loopEdge).frame(width: 1) }
                        .frame(width: max(1, x1 - x0), height: size.height)
                        .offset(x: x0)
                }
            }
            TimelineView(.animation(minimumInterval: nil, paused: !tr.isPlaying)) { tl in
                let t = tr.isPlaying ? clock.time(now: tl.date, transport: tr) : tr.currentTime
                let x = g.x(time: t)
                if x >= -2 && x <= size.width + 2 {
                    Rectangle()
                        .fill(p.playhead)
                        .frame(width: 1.5, height: size.height)
                        .shadow(color: .black.opacity(dark ? 0.6 : 0.15), radius: 1.5)
                        .offset(x: x - 0.75)
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .onChange(of: tr.currentTime, initial: true) { _, t in
            clock.update(t)
            follow(t)
        }
    }

    /// 播放跟随：超出右侧 90% 翻页
    private func follow(_ t: Double) {
        let tr = state.transport
        guard tr.isPlaying, tr.followPlayhead else { return }
        if let s = PitchEditorMath.followPage(playhead: t, start: state.visibleStart, duration: state.visibleDuration, total: total) {
            state.visibleStart = s
        }
    }
}

// MARK: - 滚轮 / 触控板 / 捏合

/// 透明的定位视图：自己不接收点击（hitTest 返回 nil），通过本地事件监视器拿到落在自己范围内的滚轮和捏合事件。
/// 视图离开窗口时移除监视器。
struct PitchEditorEventCatcher: NSViewRepresentable {
    var onScroll: (PitchEditorScroll) -> Void
    var onMagnify: (_ magnification: CGFloat, _ location: CGPoint) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let v = CatcherView()
        v.onScroll = onScroll
        v.onMagnify = onMagnify
        return v
    }

    func updateNSView(_ v: CatcherView, context: Context) {
        v.onScroll = onScroll
        v.onMagnify = onMagnify
    }

    static func dismantleNSView(_ v: CatcherView, coordinator: ()) {
        v.removeMonitor()
    }

    final class CatcherView: NSView {
        var onScroll: ((PitchEditorScroll) -> Void)?
        var onMagnify: ((CGFloat, CGPoint) -> Void)?
        private var monitor: Any?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .leftMouseDown, .leftMouseDragged,
                                                                  .leftMouseUp, .flagsChanged]) { [weak self] e in
                guard let self else { return e }
                return self.handle(e) ? nil : e
            }
        }

        func removeMonitor() {
            if let m = monitor { NSEvent.removeMonitor(m) }
            monitor = nil
        }

        deinit {
            if let m = monitor { NSEvent.removeMonitor(m) }
        }

        private func handle(_ e: NSEvent) -> Bool {
            // 鼠标/修饰键事件只记下修饰键（给拖动手势用），不拦截
            if e.type != .scrollWheel && e.type != .magnify {
                MainActor.assumeIsolated { PitchEditorModifiers.record(e) }
                return false
            }
            guard let w = window, !isHiddenOrHasHiddenAncestor else { return false }
            let p: NSPoint
            if let ew = e.window {
                guard ew === w else { return false }
                p = convert(e.locationInWindow, from: nil)
            } else {
                // 没有窗口信息的事件（程序合成的；真实的滚轮事件都带窗口），位置是屏幕坐标
                let screen = e.locationInWindow
                guard w.isVisible, w.frame.contains(screen) else { return false }
                p = convert(w.convertPoint(fromScreen: screen), from: nil)
            }
            guard bounds.contains(p) else { return false }
            switch e.type {
            case .scrollWheel:
                let scale: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 12
                let s = PitchEditorScroll(dx: e.scrollingDeltaX * scale, dy: e.scrollingDeltaY * scale,
                                          inverted: e.isDirectionInvertedFromDevice,
                                          precise: e.hasPreciseScrollingDeltas,
                                          command: e.modifierFlags.contains(.command),
                                          option: e.modifierFlags.contains(.option),
                                          location: p)
                onScroll?(s)
                return true
            case .magnify:
                onMagnify?(e.magnification, p)
                return true
            default:
                return false
            }
        }
    }
}

struct PitchEditorScroll {
    var dx: CGFloat
    var dy: CGFloat
    var inverted: Bool      // 系统“自然滚动”
    var precise: Bool       // 触控板/妙控鼠标
    var command: Bool
    var option: Bool
    var location: CGPoint   // 相对接收视图左上角
}
