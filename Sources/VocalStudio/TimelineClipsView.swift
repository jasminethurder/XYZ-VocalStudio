import SwiftUI
import AppKit
import VocalCore

// 【剪辑】像剪视频一样拆分、删除片段（非破坏，数据见 VocalCore/TimelineEdit.swift）：
// - 剪辑条（TimelineEditBar）：拆分 ⌘B、删除 ⌫、只留选中、恢复这段、恢复整段，右边显示片段数和成品时长。
// - 剪辑轨（ClipTrackView）：和上面的时间线概览用同一条横轴（整首录音）。每个保留的片段是一个带迷你波形的圆角块，
//   删掉的部分是斜线空隙。单击片段 = 选中并把播放头放到那里；拖片段两头 = 改开头/结尾（一次拖动一步撤销）；
//   在片段上拖动 = 移动播放头；单击空隙 = 选中（可以“恢复这段”），双击空隙 = 直接恢复；右键有更多操作。

/// 剪辑轨的命中测试（纯函数，便于测试）
enum ClipHit {
    enum Target: Equatable {
        case none
        case clip(Int)
        case leftEdge(Int)
        case rightEdge(Int)
        case gap(Double)       // 删掉的部分（记点到的时间）
    }

    static let edgeGrab: CGFloat = 6

    static func x(_ t: Double, width: CGFloat, duration: Double) -> CGFloat {
        guard duration > 0 else { return 0 }
        return CGFloat(t / duration) * width
    }

    static func time(_ x: CGFloat, width: CGFloat, duration: Double) -> Double {
        guard width > 0, duration.isFinite, duration > 0 else { return 0 }
        let t = Double(x / width) * duration
        return t.isFinite ? min(max(t, 0), duration) : 0
    }

    /// 鼠标在 x 处按下时点中了什么。片段边缘优先（相邻两段共用的边界按鼠标在哪一边决定是哪一段的边）
    static func hit(x px: CGFloat, width w: CGFloat, duration dur: Double, clips: [TimelineClip]) -> Target {
        guard w > 0, dur > 0 else { return .none }
        var best: (target: Target, d: CGFloat)?
        for (i, c) in clips.enumerated() {
            let x0 = x(c.start, width: w, duration: dur), x1 = x(c.end, width: w, duration: dur)
            let adjacentLeft = i > 0 && abs(clips[i - 1].end - c.start) < 1e-9
            let adjacentRight = i + 1 < clips.count && abs(clips[i + 1].start - c.end) < 1e-9
            // 片段很窄时两头的抓取范围不能超过它的一半，否则点中间也变成拖边
            let grab = min(edgeGrab, max(2, (x1 - x0) / 3))
            let d0 = abs(px - x0), d1 = abs(px - x1)
            if d0 <= grab && !(px < x0 && adjacentLeft) {
                let d = px >= x0 ? d0 - 0.01 : d0
                if best == nil || d < best!.d { best = (.leftEdge(i), d) }
            }
            if d1 <= grab && !(px > x1 && adjacentRight) {
                let d = px < x1 ? d1 - 0.01 : d1
                if best == nil || d < best!.d { best = (.rightEdge(i), d) }
            }
        }
        if let best { return best.target }
        let t = time(px, width: w, duration: dur)
        if let i = clips.firstIndex(where: { $0.contains(t) }) { return .clip(i) }
        if t >= dur, let last = clips.indices.last, abs(clips[last].end - dur) < 1e-9 { return .clip(last) }
        return .gap(t)
    }
}

// MARK: - 剪辑条

struct TimelineEditBar: View {
    @Bindable var state: AppState

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "scissors")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.vocalAccent)
                Text("剪辑")
                    .font(.system(size: 12, weight: .semibold))
            }
            .padding(.trailing, 4)
            .help("像剪视频一样：把播放头放到要切开的地方按 ⌘B 拆分，选中不要的片段按 ⌫ 删除。删掉的部分只是不播放、不导出，原始录音还在，随时可以恢复。")

            ClipToolButton(systemImage: "scissors", title: "拆分", shortcut: "⌘B",
                           help: "在播放头处把片段一分为二（⌘B）。播放头离片段两头要至少 0.1 秒。") {
                state.splitClip()
            }
            .disabled(!state.canSplitAtPlayhead)

            ClipToolButton(systemImage: "trash", title: deleteTitle, shortcut: "⌫",
                           help: "删除选中的片段（⌫）：播放时跳过、导出时不要，前后自动接上。原始录音不会被删，可以随时恢复。") {
                state.deleteSelectedClips()
            }
            .disabled(!state.canDeleteSelectedClips)

            ClipToolButton(systemImage: "rectangle.dashed.and.paperclip", title: "只留选中",
                           help: "只保留选中的片段，其余全部删掉（比如只发布其中一段）") {
                state.keepOnlySelectedClips()
            }
            .disabled(state.selectedClipIndices.isEmpty || state.selectedClipIndices.count >= state.timelineClips.count)

            if let gap = state.selectedGap {
                ClipToolButton(systemImage: "arrow.uturn.backward", title: "恢复这段", prominent: true,
                               help: "把这段删掉的部分（\(TimelineClipFormat.duration(gap.duration))）恢复回来，和两边的片段无缝接上") {
                    state.restoreGap(at: gap.start + gap.duration / 2)
                }
                .transition(.opacity)
            }

            Divider().frame(height: 16).padding(.horizontal, 2)

            ClipToolButton(systemImage: "arrow.counterclockwise", title: "恢复整段",
                           help: "取消所有拆分和删除，恢复成完整的录音（可以 ⌘Z 撤销）") {
                state.restoreAllClips()
            }
            .disabled(!state.isTimelineEdited)

            Spacer(minLength: 10)

            summary
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        .animation(.easeOut(duration: 0.12), value: state.selectedGap)
    }

    private var deleteTitle: String {
        state.selectedClipIndices.count > 1 ? "删除 \(state.selectedClipIndices.count) 段" : "删除"
    }

    @ViewBuilder private var summary: some View {
        if state.isTimelineEdited {
            let count = state.timelineClips.count
            HStack(spacing: 6) {
                Text("\(count) 个片段")
                    .foregroundStyle(.secondary)
                Text("·").foregroundStyle(.tertiary)
                HStack(spacing: 3) {
                    Text("成品")
                        .foregroundStyle(.secondary)
                    Text(TimelineClipFormat.duration(state.keptDuration))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.vocalAccent)
                }
                if state.timelineRemovesAudio {
                    Text("·").foregroundStyle(.tertiary)
                    Text("删掉 \(TimelineClipFormat.duration(state.recordingDuration - state.keptDuration))")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 11).monospacedDigit())
            .help("播放和导出都只用保留的片段，按时间顺序接起来；片段之间的接缝自动做 20 毫秒交叉淡化，不会咔哒")
        } else {
            Text("把播放头放到要切开的地方按 ⌘B 拆分，选中片段按 ⌫ 删除")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
    }
}

/// 剪辑条上的小按钮：图标 + 文字（+ 淡色快捷键）
struct ClipToolButton: View {
    let systemImage: String
    let title: String
    var shortcut: String? = nil
    var prominent = false
    let help: String
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(prominent ? AnyShapeStyle(Color.white.opacity(0.75)) : AnyShapeStyle(.tertiary))
                }
            }
            .foregroundStyle(prominent ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 6).fill(background))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.38)
        .onHover { hover = $0 }
        .help(help)
    }

    private var background: Color {
        if prominent { return Color.vocalAccent.opacity(hover && enabled ? 1 : 0.88) }
        return Color.primary.opacity(hover && enabled ? 0.10 : 0.055)
    }
}

enum TimelineClipFormat {
    /// 片段时长：不到 1 分钟“12.3 秒”，否则“2:05”
    static func duration(_ t: Double) -> String {
        let t = max(0, t.isFinite ? t : 0)
        if t < 60 { return String(format: "%.1f 秒", floor(t * 10) / 10) }
        return TimeFormat.clock(t)
    }
}

// MARK: - 剪辑轨

struct ClipTrackView: View {
    @Bindable var state: AppState
    @Environment(\.colorScheme) private var scheme
    @State private var dragTarget: ClipHit.Target = .none
    @State private var dragActive = false
    @State private var dragMoved = false
    @State private var hoverTarget: ClipHit.Target = .none
    @State private var hoverTime: Double = 0
    @State private var lastGapClick: (time: Double, at: Date)?

    var body: some View {
        GeometryReader { g in
            let w = max(g.size.width, 1)
            let dur = max(state.recordingDuration, 0.001)
            let clips = state.timelineClips
            ZStack(alignment: .topLeading) {
                ClipTrackCanvas(clips: clips, gaps: state.timelineGaps, duration: dur,
                                selected: state.selectedClipIndices, selectedGap: state.selectedGap,
                                hoverClip: hoverClipIndex,
                                vocal: state.tunedOverview ?? state.vocalOverview, backing: state.backingOverview,
                                dark: scheme == .dark)
                    .equatable()
                ClipTrackPlayhead(transport: state.transport, duration: dur)
            }
            .contentShape(Rectangle())
            .gesture(dragGesture(width: w, duration: dur, clips: clips))
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    hoverTime = ClipHit.time(p.x, width: w, duration: dur)
                    if !dragActive {
                        hoverTarget = ClipHit.hit(x: p.x, width: w, duration: dur, clips: clips)
                        updateCursor()
                    }
                case .ended:
                    if !dragActive {
                        hoverTarget = .none
                        NSCursor.arrow.set()
                    }
                }
            }
            .contextMenu { contextMenu }
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.35))
        .help("剪辑轨：单击片段选中（并把播放头放到那里），拖片段两头改开头和结尾，双击斜线部分恢复删掉的内容。右键有更多操作。")
    }

    private var hoverClipIndex: Int? {
        switch hoverTarget {
        case .clip(let i), .leftEdge(let i), .rightEdge(let i): return i
        default: return nil
        }
    }

    // MARK: 拖动

    private func dragGesture(width w: CGFloat, duration dur: Double, clips: [TimelineClip]) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { v in
                if !dragActive {
                    dragActive = true
                    dragTarget = ClipHit.hit(x: v.startLocation.x, width: w, duration: dur, clips: clips)
                    dragMoved = false
                    switch dragTarget {
                    case .leftEdge(let i), .rightEdge(let i):
                        state.beginEditGesture()
                        state.selectClip(i)
                    default:
                        break
                    }
                }
                if abs(v.translation.width) > 2 { dragMoved = true }
                let t = ClipHit.time(v.location.x, width: w, duration: dur)
                switch dragTarget {
                case .leftEdge(let i):
                    if dragMoved { state.setClipBounds(i, start: t) }
                    NSCursor.resizeLeftRight.set()
                case .rightEdge(let i):
                    if dragMoved { state.setClipBounds(i, end: t) }
                    NSCursor.resizeLeftRight.set()
                case .clip, .gap:
                    if dragMoved { state.seek(to: t) }
                case .none:
                    break
                }
            }
            .onEnded { v in
                let t = ClipHit.time(v.location.x, width: w, duration: dur)
                switch dragTarget {
                case .leftEdge, .rightEdge:
                    state.endEditGesture()
                case .clip(let i):
                    if !dragMoved {
                        let mods = NSEvent.modifierFlags
                        state.selectClip(i, extend: mods.contains(.shift) || mods.contains(.command))
                        state.seek(to: t)
                    }
                case .gap(let gt):
                    if !dragMoved {
                        if let last = lastGapClick, Date().timeIntervalSince(last.at) < 0.4,
                           state.timelineGaps.contains(where: { $0.start <= last.time && last.time <= $0.end && $0.start <= gt && gt <= $0.end }) {
                            state.restoreGap(at: gt)
                            lastGapClick = nil
                        } else {
                            state.selectGap(at: gt)
                            lastGapClick = (gt, Date())
                        }
                    }
                case .none:
                    break
                }
                dragTarget = .none
                dragActive = false
                dragMoved = false
                hoverTarget = ClipHit.hit(x: v.location.x, width: w, duration: dur, clips: state.timelineClips)
                updateCursor()
            }
    }

    private func updateCursor() {
        switch hoverTarget {
        case .leftEdge, .rightEdge: NSCursor.resizeLeftRight.set()
        default: NSCursor.arrow.set()
        }
    }

    // MARK: 右键菜单（按鼠标所在的位置）

    @ViewBuilder private var contextMenu: some View {
        let t = hoverTime
        let clips = state.timelineClips
        if let i = clips.firstIndex(where: { $0.contains(t) }) {
            Button("在这里拆分") { state.seek(to: t); state.splitClip(at: t) }
                .disabled(!TimelineEdit.canSplit(state.project?.clips, at: t, duration: state.recordingDuration))
            Button("删除片段 \(i + 1)") { state.deleteClips([i]) }
                .disabled(clips.count <= 1)
            Button("只保留片段 \(i + 1)") { state.keepOnlyClips([i]) }
                .disabled(clips.count <= 1)
            Button("从片段 \(i + 1) 开头播放") {
                state.seek(to: clips[i].start)
                if !state.transport.isPlaying { state.play() }
            }
        } else if state.timelineGaps.contains(where: { $0.start <= t && t <= $0.end }) {
            Button("恢复这段删掉的部分") { state.restoreGap(at: t) }
        }
        Divider()
        Button("恢复整段（取消所有剪辑）") { state.restoreAllClips() }
            .disabled(!state.isTimelineEdited)
    }
}

// MARK: - 剪辑轨画面（只在片段、选择、波形或尺寸变化时重画）

struct ClipTrackCanvas: View, Equatable {
    let clips: [TimelineClip]
    let gaps: [TimelineClip]
    let duration: Double
    let selected: Set<Int>
    let selectedGap: TimelineClip?
    let hoverClip: Int?
    let vocal: WaveformOverview?
    let backing: WaveformOverview?
    let dark: Bool

    static func == (a: Self, b: Self) -> Bool {
        a.clips == b.clips && a.gaps == b.gaps && a.duration == b.duration && a.selected == b.selected
            && a.selectedGap == b.selectedGap && a.hoverClip == b.hoverClip && a.dark == b.dark
            && a.vocal == b.vocal && a.backing == b.backing
    }

    static let inset: CGFloat = 4

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            func x(_ t: Double) -> CGFloat { ClipHit.x(t, width: w, duration: duration) }
            let top = Self.inset, bottom = size.height - Self.inset
            let h = bottom - top

            // 轨道底
            ctx.fill(Path(CGRect(x: 0, y: top - 1, width: w, height: h + 2)),
                     with: .color(Color.primary.opacity(dark ? 0.05 : 0.035)))

            // 删掉的部分：斜线 + 虚线框 + 文字
            for gap in gaps {
                let x0 = x(gap.start), x1 = x(gap.end)
                guard x1 - x0 >= 0.5 else { continue }
                let r = CGRect(x: x0 + 1, y: top + 1, width: max(0.5, x1 - x0 - 2), height: h - 2)
                let isSel = selectedGap.map { abs($0.start - gap.start) < 1e-9 } ?? false
                var hatch = ctx
                hatch.clip(to: Path(roundedRect: r, cornerRadius: 4))
                hatch.fill(Path(r), with: .color(Color.secondary.opacity(isSel ? 0.10 : 0.05)))
                Self.drawHatch(hatch, in: r, spacing: 6,
                               color: isSel ? Color.vocalAccent.opacity(0.45) : Color.secondary.opacity(dark ? 0.30 : 0.24))
                if r.width > 4 {
                    ctx.stroke(Path(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 4),
                               with: .color(isSel ? Color.vocalAccent.opacity(0.9) : Color.secondary.opacity(0.38)),
                               style: StrokeStyle(lineWidth: isSel ? 1.5 : 1, dash: [3, 2.5]))
                }
                let label = isSel ? "双击恢复" : "已删除"
                if r.width > 54 {
                    let text = Text(label).font(.system(size: 9.5, weight: .medium))
                        .foregroundColor(isSel ? Color.vocalAccent : Color.secondary)
                    let bg = CGRect(x: r.midX - 26, y: r.midY - 8, width: 52, height: 16)
                    ctx.fill(Path(roundedRect: bg, cornerRadius: 8), with: .color(Color(nsColor: .windowBackgroundColor).opacity(0.9)))
                    ctx.draw(text, at: CGPoint(x: r.midX, y: r.midY), anchor: .center)
                }
            }

            // 波形（整条算一次，按片段裁剪）
            let mid = top + h / 2 + 1
            let vocalPath = vocal.map { OverviewWaveformCanvas.envelopePath($0, duration: duration, width: w, mid: mid, halfHeight: (h / 2 - 3) * 0.95) }
            let backingPath = backing.map { OverviewWaveformCanvas.envelopePath($0, duration: duration, width: w, mid: mid, halfHeight: (h / 2 - 3)) }

            for (i, c) in clips.enumerated() {
                var x0 = x(c.start), x1 = x(c.end)
                // 相邻片段（拆分过、没删东西）之间留 2 pt 缝，看得出是两段
                if i > 0, abs(clips[i - 1].end - c.start) < 1e-9 { x0 += 1 }
                if i + 1 < clips.count, abs(clips[i + 1].start - c.end) < 1e-9 { x1 -= 1 }
                let r = CGRect(x: x0, y: top, width: max(1, x1 - x0), height: h)
                let isSel = selected.contains(i)
                let isHover = hoverClip == i
                let shape = Path(roundedRect: r, cornerRadius: 5)

                // 底色：强调色渐变
                let topColor = Color.vocalAccent.opacity(isSel ? (dark ? 0.50 : 0.42) : (dark ? 0.30 : 0.22))
                let bottomColor = Color.vocalAccent.opacity(isSel ? (dark ? 0.34 : 0.28) : (dark ? 0.18 : 0.12))
                ctx.fill(shape, with: .linearGradient(Gradient(colors: [topColor, bottomColor]),
                                                       startPoint: CGPoint(x: r.midX, y: r.minY), endPoint: CGPoint(x: r.midX, y: r.maxY)))
                // 片段里的波形
                var inner = ctx
                inner.clip(to: shape)
                if let backingPath { inner.fill(backingPath, with: .color(Color.primary.opacity(dark ? 0.16 : 0.13))) }
                if let vocalPath {
                    inner.fill(vocalPath, with: .color(isSel ? (dark ? Color.white.opacity(0.85) : Color.vocalAccent) : Color.vocalAccent.opacity(0.8)))
                }
                // 上沿一道高光
                inner.fill(Path(CGRect(x: r.minX, y: r.minY, width: r.width, height: 1)), with: .color(Color.white.opacity(dark ? 0.12 : 0.5)))
                // 边框
                ctx.stroke(Path(roundedRect: r.insetBy(dx: isSel ? 0.75 : 0.5, dy: isSel ? 0.75 : 0.5), cornerRadius: 5),
                           with: .color(Color.vocalAccent.opacity(isSel ? 1 : (isHover ? 0.8 : 0.5))), lineWidth: isSel ? 1.5 : 1)

                // 编号 + 时长
                if r.width > 26 {
                    let badge = CGRect(x: r.minX + 4, y: r.minY + 3, width: i + 1 >= 10 ? 19 : 14, height: 13)
                    ctx.fill(Path(roundedRect: badge, cornerRadius: 6.5),
                             with: .color(isSel ? Color.vocalAccent : Color(nsColor: .windowBackgroundColor).opacity(0.85)))
                    ctx.draw(Text("\(i + 1)").font(.system(size: 9, weight: .bold).monospacedDigit())
                                .foregroundColor(isSel ? .white : Color.vocalAccent),
                             at: CGPoint(x: badge.midX, y: badge.midY), anchor: .center)
                    if r.width > 84 {
                        // 时长放在小胶囊里，压在波形上也看得清
                        let dText = ctx.resolve(Text(TimelineClipFormat.duration(c.duration))
                            .font(.system(size: 9, weight: .medium).monospacedDigit())
                            .foregroundColor(dark ? Color.white.opacity(0.85) : Color.black.opacity(0.62)))
                        let size = dText.measure(in: CGSize(width: 200, height: 20))
                        let pill = CGRect(x: r.maxX - 5 - size.width - 8, y: badge.minY, width: size.width + 8, height: badge.height)
                        ctx.fill(Path(roundedRect: pill, cornerRadius: 6.5),
                                 with: .color(Color(nsColor: .windowBackgroundColor).opacity(dark ? 0.72 : 0.8)))
                        ctx.draw(dText, at: CGPoint(x: pill.midX, y: pill.midY), anchor: .center)
                    }
                }

                // 两头的拖动把手（选中或悬停时）
                if (isSel || isHover) && r.width > 14 {
                    for hx in [r.minX + 3, r.maxX - 3] {
                        let grip = CGRect(x: hx - 2, y: r.midY - 8, width: 4, height: 16)
                        ctx.fill(Path(roundedRect: grip, cornerRadius: 2), with: .color(.white))
                        ctx.stroke(Path(roundedRect: grip, cornerRadius: 2), with: .color(Color.vocalAccent), lineWidth: 1)
                    }
                }
            }
        }
    }

    /// 斜线底纹（45°），调用方先 clip 好
    static func drawHatch(_ ctx: GraphicsContext, in r: CGRect, spacing: CGFloat, color: Color, lineWidth: CGFloat = 1) {
        guard r.width > 0, r.height > 0 else { return }
        var p = Path()
        var k = r.minX - r.height
        // 对齐到全局网格，相邻的空隙斜线不会错位
        k = (k / spacing).rounded(.down) * spacing
        while k < r.maxX {
            p.move(to: CGPoint(x: k, y: r.maxY))
            p.addLine(to: CGPoint(x: k + r.height, y: r.minY))
            k += spacing
        }
        ctx.stroke(p, with: .color(color), lineWidth: lineWidth)
    }
}

/// 剪辑轨上的播放头（单独的视图，只有它跟着 30 Hz 刷新）
struct ClipTrackPlayhead: View {
    let transport: TransportState
    let duration: Double

    var body: some View {
        GeometryReader { g in
            let x = CGFloat(min(max(transport.currentTime / duration, 0), 1)) * g.size.width
            Rectangle()
                .fill(Color.primary.opacity(0.85))
                .frame(width: 1.5, height: g.size.height)
                .offset(x: x - 0.75)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 时间线概览和音高编辑器上的“已删除”遮罩

/// 删掉的部分压暗 + 斜线（概览波形、音高编辑器共用）。startTime/visibleDuration = 这块画面对应的时间范围
struct DeletedRegionsMask: View, Equatable {
    let gaps: [TimelineClip]
    let startTime: Double
    let visibleDuration: Double
    var topInset: CGFloat = 0
    var label: String? = nil
    let dark: Bool

    var body: some View {
        Canvas { ctx, size in
            guard visibleDuration > 0, !gaps.isEmpty else { return }
            func x(_ t: Double) -> CGFloat { CGFloat((t - startTime) / visibleDuration) * size.width }
            for gap in gaps {
                let x0 = max(x(gap.start), -2), x1 = min(x(gap.end), size.width + 2)
                guard x1 > x0 else { continue }
                let r = CGRect(x: x0, y: topInset, width: x1 - x0, height: size.height - topInset)
                ctx.fill(Path(r), with: .color(dark ? Color.black.opacity(0.55) : Color(white: 0.55).opacity(0.30)))
                var hatch = ctx
                hatch.clip(to: Path(r))
                ClipTrackCanvas.drawHatch(hatch, in: r, spacing: 8, color: dark ? Color.white.opacity(0.07) : Color.black.opacity(0.07))
                // 两边的边界线
                for bx in [x(gap.start), x(gap.end)] where bx > 0.5 && bx < size.width - 0.5 {
                    ctx.fill(Path(CGRect(x: bx - 0.5, y: topInset, width: 1, height: size.height - topInset)),
                             with: .color(Color.secondary.opacity(0.5)))
                }
                if let label, r.width > 120 {
                    let text = Text(label).font(.system(size: 10.5, weight: .medium)).foregroundColor(.secondary)
                    let bg = CGRect(x: r.midX - 70, y: topInset + 8, width: 140, height: 20)
                    ctx.fill(Path(roundedRect: bg, cornerRadius: 10), with: .color(Color(nsColor: .windowBackgroundColor).opacity(0.85)))
                    ctx.draw(text, at: CGPoint(x: bg.midX, y: bg.midY), anchor: .center)
                }
            }
        }
        .allowsHitTesting(false)
    }
}
