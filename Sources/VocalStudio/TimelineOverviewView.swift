import SwiftUI
import AppKit
import VocalCore

// 【D 负责】时间线概览：整首歌的伴奏波形（淡色）+ 人声波形 + 编辑器可视范围框 + 循环区 + 播放头。
// 交互：点击/拖动 = 跳转播放位置；拖动方框 = 移动编辑区；拖方框左右边 = 缩放编辑区；
//      在上方刻度条拖动 = 新建循环区；拖循环条 = 整体移动循环区；拖循环条两端 = 改循环区长短。

/// 概览的命中测试和拖动计算（纯函数，便于测试）
enum OverviewHit {
    enum Mode: Equatable { case none, scrub, moveFrame, resizeLeft, resizeRight, loopNew, loopMove, loopStart, loopEnd }

    static let edgeGrab: CGFloat = 6
    static let minLoop: Double = 0.1

    static func hasLoop(start: Double, end: Double) -> Bool { end - start > 0.01 }

    /// 鼠标按下的位置决定这次拖动做什么
    static func mode(at p: CGPoint, width w: CGFloat, duration dur: Double, rulerHeight: CGFloat,
                     visibleStart: Double, visibleDuration: Double,
                     loopStart: Double, loopEnd: Double, option: Bool = false) -> Mode {
        let w = max(w, 1), dur = max(dur, 0.001)
        func x(_ t: Double) -> CGFloat { CGFloat(t / dur) * w }
        if p.y < rulerHeight || option {
            if hasLoop(start: loopStart, end: loopEnd) {
                let lx0 = x(loopStart), lx1 = x(loopEnd)
                // 循环区太窄时两端的抓取范围不重叠：优先给离得近的那一端
                let d0 = abs(p.x - lx0), d1 = abs(p.x - lx1)
                if min(d0, d1) <= edgeGrab { return d0 <= d1 ? .loopStart : .loopEnd }
                if p.x > lx0 && p.x < lx1 { return .loopMove }
            }
            return .loopNew
        }
        let x0 = x(visibleStart)
        let x1 = max(x(visibleStart + visibleDuration), x0 + 6)
        if abs(p.x - x0) <= edgeGrab { return .resizeLeft }
        if abs(p.x - x1) <= edgeGrab { return .resizeRight }
        if p.x > x0 && p.x < x1 { return .moveFrame }
        return .scrub
    }

    /// 整体移动循环区：保持长度，限制在 [0, duration] 内
    static func movedLoop(start: Double, end: Double, by dt: Double, duration: Double) -> (Double, Double) {
        let len = max(end - start, 0)
        let s = min(max(start + dt, 0), max(0, duration - len))
        return (s, s + len)
    }

    /// 拖循环区左端到 t
    static func loopWithStart(_ t: Double, end: Double) -> (Double, Double) {
        (min(max(t, 0), end - minLoop), end)
    }

    /// 拖循环区右端到 t
    static func loopWithEnd(_ t: Double, start: Double, duration: Double) -> (Double, Double) {
        (start, max(min(t, duration), start + minLoop))
    }
}

struct TimelineOverviewView: View {
    @Bindable var state: AppState
    @Environment(\.colorScheme) private var colorScheme
    @State private var mode: OverviewHit.Mode = .none
    @State private var startVisible: Double = 0
    @State private var startDuration: Double = 0
    @State private var startLoop: (Double, Double) = (0, 0)

    static let rulerHeight: CGFloat = 16
    static let edgeGrab: CGFloat = OverviewHit.edgeGrab

    var body: some View {
        GeometryReader { g in
            let w = max(g.size.width, 1)
            let dur = max(state.transport.duration, 0.001)
            ZStack(alignment: .topLeading) {
                OverviewWaveformCanvas(vocal: state.tunedOverview ?? state.vocalOverview,
                                       backing: state.backingOverview,
                                       duration: dur,
                                       rulerHeight: Self.rulerHeight)
                    .equatable()
                // 剪辑删掉的部分压暗（波形区，刻度条不压）
                DeletedRegionsMask(gaps: state.timelineGaps, startTime: 0, visibleDuration: dur,
                                   topInset: Self.rulerHeight, dark: colorScheme == .dark)
                    .equatable()
                OverviewRangeLayer(visibleStart: state.visibleStart, visibleDuration: state.visibleDuration,
                                   loopEnabled: state.transport.loopEnabled,
                                   loopStart: state.transport.loopStart, loopEnd: state.transport.loopEnd,
                                   duration: dur, rulerHeight: Self.rulerHeight)
                OverviewPlayhead(transport: state.transport, duration: dur)
            }
            .contentShape(Rectangle())
            .gesture(dragGesture(width: w, duration: dur))
            .onContinuousHover { phase in updateCursor(phase, width: w, duration: dur) }
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.55))
        .help("点击跳转播放位置；拖动方框移动下方编辑区，拖方框两边可缩放；在顶部刻度条上拖出一段 = 循环区（拖循环条可以移动，拖两端改长短；L 开关循环）")
    }

    // MARK: 坐标

    private func time(_ x: CGFloat, _ w: CGFloat, _ dur: Double) -> Double {
        // 窗口压到 0 宽时 x / w 是 NaN/∞：不要把它写进播放位置或可视范围
        guard w > 0, dur.isFinite, dur > 0 else { return 0 }
        let t = Double(x / w) * dur
        guard t.isFinite else { return 0 }
        return min(max(t, 0), dur)
    }

    private func hitMode(_ p: CGPoint, _ w: CGFloat, _ dur: Double) -> OverviewHit.Mode {
        OverviewHit.mode(at: p, width: w, duration: dur, rulerHeight: Self.rulerHeight,
                         visibleStart: state.visibleStart, visibleDuration: state.visibleDuration,
                         loopStart: state.transport.loopStart, loopEnd: state.transport.loopEnd,
                         option: NSEvent.modifierFlags.contains(.option))
    }

    // MARK: 拖动

    private func dragGesture(width w: CGFloat, duration dur: Double) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { v in
                guard w > 0, dur.isFinite, dur > 0 else { return }       // 0 宽 / 空工程：下面会除以 w
                if mode == .none {
                    mode = hitMode(v.startLocation, w, dur)
                    startVisible = state.visibleStart
                    startDuration = state.visibleDuration
                    startLoop = (state.transport.loopStart, state.transport.loopEnd)
                    if mode == .scrub { seek(time(v.startLocation.x, w, dur)) }
                }
                let moved = abs(v.translation.width) > 2 || abs(v.translation.height) > 2
                switch mode {
                case .scrub:
                    seek(time(v.location.x, w, dur))
                case .moveFrame:
                    let dt = Double(v.translation.width / w) * dur
                    state.visibleStart = min(max(startVisible + dt, 0), max(0, dur - state.visibleDuration))
                case .resizeLeft:
                    let end = startVisible + startDuration
                    let s = min(max(time(v.location.x, w, dur), 0), end - minVisible(dur))
                    state.visibleStart = s
                    state.visibleDuration = end - s
                case .resizeRight:
                    let e = max(min(time(v.location.x, w, dur), dur), startVisible + minVisible(dur))
                    state.visibleDuration = e - startVisible
                case .loopNew:
                    if moved {
                        let a = time(v.startLocation.x, w, dur), b = time(v.location.x, w, dur)
                        state.setLoop(start: min(a, b), end: max(a, b))
                    }
                case .loopMove:
                    if moved {
                        let dt = Double(v.translation.width / w) * dur
                        let r = OverviewHit.movedLoop(start: startLoop.0, end: startLoop.1, by: dt, duration: dur)
                        state.setLoop(start: r.0, end: r.1)
                    }
                case .loopStart:
                    if moved {
                        let r = OverviewHit.loopWithStart(time(v.location.x, w, dur), end: startLoop.1)
                        state.setLoop(start: r.0, end: r.1)
                    }
                case .loopEnd:
                    if moved {
                        let r = OverviewHit.loopWithEnd(time(v.location.x, w, dur), start: startLoop.0, duration: dur)
                        state.setLoop(start: r.0, end: r.1)
                    }
                case .none:
                    break
                }
                if moved { setDragCursor() }
            }
            .onEnded { v in
                let moved = abs(v.translation.width) > 2 || abs(v.translation.height) > 2
                if !moved {
                    switch mode {
                    case .moveFrame, .resizeLeft, .resizeRight, .loopNew, .loopMove, .loopStart, .loopEnd:
                        seek(time(v.location.x, w, dur))
                    default:
                        break
                    }
                }
                mode = .none
                NSCursor.arrow.set()
            }
    }

    private func minVisible(_ dur: Double) -> Double { min(1.0, dur) }

    private func seek(_ t: Double) {
        state.seek(to: t)
        // 跳到编辑区外面时，把编辑区挪过去（播放头放在左边 1/4 处）
        if t < state.visibleStart || t > state.visibleStart + state.visibleDuration {
            let dur = state.transport.duration
            state.visibleStart = min(max(t - state.visibleDuration * 0.25, 0), max(0, dur - state.visibleDuration))
        }
    }

    private func setDragCursor() {
        switch mode {
        case .moveFrame, .loopMove: NSCursor.closedHand.set()
        case .resizeLeft, .resizeRight, .loopStart, .loopEnd: NSCursor.resizeLeftRight.set()
        default: break
        }
    }

    private func updateCursor(_ phase: HoverPhase, width w: CGFloat, duration dur: Double) {
        guard mode == .none else { return }
        switch phase {
        case .active(let p):
            switch hitMode(p, w, dur) {
            case .resizeLeft, .resizeRight, .loopStart, .loopEnd: NSCursor.resizeLeftRight.set()
            case .moveFrame, .loopMove: NSCursor.openHand.set()
            default: NSCursor.arrow.set()
            }
        case .ended:
            NSCursor.arrow.set()
        }
    }
}

// MARK: - 波形（只在波形或尺寸变化时重画）

struct OverviewWaveformCanvas: View, Equatable {
    let vocal: WaveformOverview?
    let backing: WaveformOverview?
    let duration: Double
    let rulerHeight: CGFloat

    static func == (a: Self, b: Self) -> Bool {
        a.duration == b.duration && a.rulerHeight == b.rulerHeight && a.vocal == b.vocal && a.backing == b.backing
    }

    var body: some View {
        Canvas { ctx, size in
            let laneTop = rulerHeight
            let laneH = max(size.height - laneTop - 2, 1)
            let mid = laneTop + laneH / 2 + 1

            // 刻度条
            ctx.fill(Path(CGRect(x: 0, y: 0, width: size.width, height: rulerHeight)),
                     with: .color(Color.primary.opacity(0.05)))
            drawTicks(ctx, size: size)

            // 中线
            ctx.fill(Path(CGRect(x: 0, y: mid - 0.25, width: size.width, height: 0.5)), with: .color(Color.primary.opacity(0.12)))

            if let backing {
                let path = Self.envelopePath(backing, duration: duration, width: size.width, mid: mid, halfHeight: laneH / 2 * 0.95)
                ctx.fill(path, with: .color(Color.secondary.opacity(0.28)))
            }
            if let vocal {
                let path = Self.envelopePath(vocal, duration: duration, width: size.width, mid: mid, halfHeight: laneH / 2 * 0.9)
                ctx.fill(path, with: .color(Color.vocalAccent.opacity(0.85)))
            }
        }
    }

    private func drawTicks(_ ctx: GraphicsContext, size: CGSize) {
        guard duration > 0, size.width > 10 else { return }
        let pxPerSec = Double(size.width) / duration
        let steps: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600]
        let step = steps.first { $0 * pxPerSec >= 56 } ?? 600
        var t = 0.0
        while t <= duration {
            let x = CGFloat(t * pxPerSec)
            ctx.fill(Path(CGRect(x: x, y: rulerHeight - 5, width: 1, height: 5)), with: .color(Color.primary.opacity(0.3)))
            let label = Text(TimeFormat.clock(t)).font(.system(size: 9).monospacedDigit()).foregroundColor(.secondary)
            ctx.draw(label, at: CGPoint(x: x + 3, y: rulerHeight / 2 - 1), anchor: .leading)
            // 次刻度
            let minor = step / 5
            if minor * pxPerSec >= 8 {
                for k in 1..<5 {
                    let xm = CGFloat((t + Double(k) * minor) * pxPerSec)
                    if xm > size.width { break }
                    ctx.fill(Path(CGRect(x: xm, y: rulerHeight - 3, width: 0.5, height: 3)), with: .color(Color.primary.opacity(0.2)))
                }
            }
            t += step
        }
    }

    /// 每个像素列取 min/max，连成一个上下包络的封闭图形（按整体峰值归一化）
    static func envelopePath(_ o: WaveformOverview, duration: Double, width: CGFloat, mid: CGFloat, halfHeight: CGFloat) -> Path {
        var path = Path()
        let n = o.bucketCount
        guard n > 0, width > 1, duration > 0 else { return path }
        var peak: Float = 1e-6
        for i in 0..<n { peak = max(peak, max(abs(o.mins[i]), abs(o.maxs[i]))) }
        let scale = CGFloat(1 / peak) * halfHeight
        let cols = Int(width.rounded(.up))
        let bucketsPerSec = 1 / o.bucketDuration
        var tops = [CGFloat](repeating: mid, count: cols)
        var bottoms = [CGFloat](repeating: mid, count: cols)
        o.mins.withUnsafeBufferPointer { mins in
            o.maxs.withUnsafeBufferPointer { maxs in
                for c in 0..<cols {
                    let t0 = Double(c) / Double(width) * duration
                    let t1 = Double(c + 1) / Double(width) * duration
                    var b0 = Int(t0 * bucketsPerSec)
                    var b1 = Int(t1 * bucketsPerSec)
                    if b0 >= n { break }
                    b0 = max(0, b0)
                    b1 = min(n, max(b1, b0 + 1))
                    var lo: Float = 0, hi: Float = 0
                    for b in b0..<b1 {
                        if mins[b] < lo { lo = mins[b] }
                        if maxs[b] > hi { hi = maxs[b] }
                    }
                    // 至少 0.5 像素，保证安静处也有一条细线
                    tops[c] = mid - max(CGFloat(hi) * scale, 0.5)
                    bottoms[c] = mid - min(CGFloat(lo) * scale, -0.5)
                }
            }
        }
        path.move(to: CGPoint(x: 0, y: tops[0]))
        for c in 1..<cols { path.addLine(to: CGPoint(x: CGFloat(c), y: tops[c])) }
        for c in stride(from: cols - 1, through: 0, by: -1) { path.addLine(to: CGPoint(x: CGFloat(c), y: bottoms[c])) }
        path.closeSubpath()
        return path
    }
}

// MARK: - 可视范围框 + 循环区

struct OverviewRangeLayer: View {
    let visibleStart: Double
    let visibleDuration: Double
    let loopEnabled: Bool
    let loopStart: Double
    let loopEnd: Double
    let duration: Double
    let rulerHeight: CGFloat

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            func x(_ t: Double) -> CGFloat { CGFloat(t / duration) * w }

            // 循环区：刻度条上一条半透明色带（下面的时间刻度仍看得清）+ 两端把手 + 波形区淡色
            if OverviewHit.hasLoop(start: loopStart, end: loopEnd) {
                let x0 = x(loopStart), x1 = max(x(loopEnd), x0 + 2)
                let color = loopEnabled ? Color.vocalAccent : Color.secondary
                ctx.fill(Path(CGRect(x: x0, y: rulerHeight, width: x1 - x0, height: size.height - rulerHeight)),
                         with: .color(color.opacity(loopEnabled ? 0.08 : 0.04)))
                let band = CGRect(x: x0, y: 1, width: x1 - x0, height: rulerHeight - 2)
                ctx.fill(Path(roundedRect: band, cornerRadius: 3), with: .color(color.opacity(loopEnabled ? 0.30 : 0.14)))
                ctx.stroke(Path(roundedRect: band.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 3),
                           with: .color(color.opacity(loopEnabled ? 0.75 : 0.35)), lineWidth: 1)
                for hx in [x0, x1] {
                    ctx.fill(Path(roundedRect: CGRect(x: hx - 1.5, y: 1, width: 3, height: rulerHeight - 2), cornerRadius: 1.5),
                             with: .color(color.opacity(loopEnabled ? 0.95 : 0.45)))
                    // 循环区边界延伸到波形区的细线
                    ctx.fill(Path(CGRect(x: hx - 0.5, y: rulerHeight, width: 1, height: size.height - rulerHeight)),
                             with: .color(color.opacity(loopEnabled ? 0.45 : 0.2)))
                }
            }

            // 编辑区以外稍微压暗
            let fx0 = x(visibleStart)
            let fx1 = max(x(visibleStart + visibleDuration), fx0 + 6)
            let top = rulerHeight
            ctx.fill(Path(CGRect(x: 0, y: top, width: fx0, height: size.height - top)), with: .color(Color.black.opacity(0.06)))
            ctx.fill(Path(CGRect(x: fx1, y: top, width: max(0, w - fx1), height: size.height - top)), with: .color(Color.black.opacity(0.06)))

            // 可视范围框
            let frame = CGRect(x: fx0 + 0.75, y: top + 0.75, width: fx1 - fx0 - 1.5, height: size.height - top - 1.5)
            ctx.fill(Path(roundedRect: frame, cornerRadius: 4), with: .color(Color.vocalAccent.opacity(0.07)))
            ctx.stroke(Path(roundedRect: frame, cornerRadius: 4), with: .color(Color.vocalAccent.opacity(0.9)), lineWidth: 1.5)
            // 两边的拖动把手
            for hx in [frame.minX, frame.maxX] {
                let handle = CGRect(x: hx - 2, y: frame.midY - 9, width: 4, height: 18)
                ctx.fill(Path(roundedRect: handle, cornerRadius: 2), with: .color(Color.vocalAccent))
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 播放头（单独的视图，只有它跟着 30 Hz 刷新）

struct OverviewPlayhead: View {
    let transport: TransportState
    let duration: Double

    var body: some View {
        GeometryReader { g in
            let x = CGFloat(min(max(transport.currentTime / duration, 0), 1)) * g.size.width
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(Color.primary.opacity(0.85))
                    .frame(width: 1.5, height: g.size.height)
                    .offset(x: x - 0.75)
                Path { p in
                    p.move(to: CGPoint(x: x - 5, y: 0))
                    p.addLine(to: CGPoint(x: x + 5, y: 0))
                    p.addLine(to: CGPoint(x: x, y: 7))
                    p.closeSubpath()
                }
                .fill(Color.primary.opacity(0.85))
            }
        }
        .allowsHitTesting(false)
    }
}
