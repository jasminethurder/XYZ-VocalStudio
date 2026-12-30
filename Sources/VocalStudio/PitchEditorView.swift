import SwiftUI
import AppKit
import VocalPitch

// 【E 负责】音高编辑器（钢琴卷帘）。
// 布局：左侧钢琴键条 + 顶部时间标尺 + 主画布（背景/音块/曲线）+ 覆盖层（播放头、循环区、选框、悬停行、浮动按钮）。
// 交互：单击选中（⇧ 加选、⌘ 切换），空白处拖框多选，上下拖动音块改目标音（吸附半音，⌥ 自由到音分），
// 双击恢复自动；滚轮/触控板平移，⌘+滚轮或捏合缩放时间，⌥+滚轮缩放音高；↑/↓ 升降半音（⌥ 为 10 音分）、
// Delete 恢复自动、⌘A 全选、Esc 取消选择、←/→ 选上一个/下一个音。

struct PitchEditorView: View {
    @Bindable var state: AppState
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focused: Bool

    @State private var drag = PitchEditorDragState()
    @State private var hoverMidi: Int?
    @State private var hoverOnNote = false
    @State private var hoverNoteID: Int?
    @State private var lastClick: (id: Int, time: Date)?

    static let keyboardWidth: CGFloat = 48
    static let rulerHeight: CGFloat = 22

    var body: some View {
        Group {
            if let analysis = state.analysis, analysis.track.frameCount > 0 {
                editor(analysis)
            } else {
                emptyState
            }
        }
    }

    // MARK: - 布局

    private var dark: Bool { scheme == .dark }

    private var totalDuration: Double {
        let trackDur = state.analysis.map { Double($0.track.frameCount) * $0.track.frameDuration } ?? 0
        return max(trackDur, state.transport.duration)
    }

    private func editor(_ analysis: VocalAnalysis) -> some View {
        let total = totalDuration
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                corner
                PitchEditorRuler(state: state, total: total, dark: dark)
            }
            .frame(height: Self.rulerHeight)
            HStack(spacing: 0) {
                PitchEditorKeyboard(lowMidi: state.visibleLowMidi, highMidi: state.visibleHighMidi,
                                    key: state.pitchSettings.key, hoverMidi: hoverMidi, dark: dark)
                    .equatable()
                    .frame(width: Self.keyboardWidth)
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let p): hoverMidi = midiRow(atY: p.y, height: canvasSize.height)
                        case .ended: hoverMidi = nil
                        }
                    }
                GeometryReader { geo in
                    canvasArea(size: geo.size, total: total)
                        .onAppear { canvasSize = geo.size }
                        .onChange(of: geo.size) { _, s in canvasSize = s }
                }
            }
        }
        .background(PitchEditorEventCatcher(
            onScroll: { handleScroll($0) },
            onMagnify: { m, p in handleMagnify(m, at: p) }))
        .focusable(interactions: .edit)
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(phases: [.down, .repeat]) { press in handleKey(press) }
        .onChange(of: PitchEditorAnalysisSignature(analysis: analysis), initial: true) { _, sig in
            autoFitIfNeeded(sig)
        }
        .onDisappear {
            NSCursor.arrow.set()
            if drag.mode != .none { finishDrag() }
        }
    }

    /// 主画布大小（滚轮/捏合事件换算坐标用）
    @State private var canvasSize = CGSize(width: 900, height: 500)

    private var corner: some View {
        let p = PitchEditorPalette(scheme)
        return ZStack {
            Rectangle().fill(p.rulerBackground)
            Button { fitPitch(); fitTime() } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 26, height: 20)
            }
            .buttonStyle(PitchEditorIconButtonStyle())
            .help("显示全曲（横向和纵向都适应）")
        }
        .overlay(alignment: .trailing) { Rectangle().fill(p.keyboardEdge).frame(width: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(p.keyboardEdge).frame(height: 1) }
        .frame(width: Self.keyboardWidth)
    }

    private func canvasArea(size: CGSize, total: Double) -> some View {
        ZStack(alignment: .topLeading) {
            PitchEditorContentLayer(state: state, size: size, preview: drag.preview, dark: dark)
                .equatable()
            PitchEditorHoverLayer(state: state, size: size, hoverMidi: hoverMidi, marquee: drag.marquee,
                                  badge: badge(size: size), dark: dark)
            PitchEditorTransportLayer(state: state, size: size, total: total, dark: dark)
            PitchEditorFloatingBar(state: state, total: total,
                                   zoom: { f in zoomTime(factor: f, anchorX: size.width / 2, width: size.width) },
                                   fitTime: fitTime, fitPitch: fitPitch)
                .padding(8)
                .frame(width: size.width, height: size.height, alignment: .bottomTrailing)
            statusBanner
                .padding(8)
                .frame(width: size.width, alignment: .top)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { v in dragChanged(v, size: size) }
            .onEnded { v in dragEnded(v, size: size) })
        .onContinuousHover { phase in
            switch phase {
            case .active(let p): hover(p, size: size)
            case .ended:
                hoverMidi = nil
                hoverNoteID = nil
                if hoverOnNote { hoverOnNote = false; NSCursor.arrow.set() }
            }
        }
    }

    /// 顶部状态提示：修音关闭、正在重算
    @ViewBuilder private var statusBanner: some View {
        HStack(spacing: 8) {
            if !state.pitchSettings.enabled {
                HStack(spacing: 6) {
                    Image(systemName: "pause.circle")
                    Text("音准修正已关闭")
                    Button("打开音准修正") { state.pitchSettings.enabled = true }
                        .buttonStyle(.link)
                }
                .font(.system(size: 11))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
                .shadow(color: .black.opacity(0.10), radius: 4, y: 1.5)
            }
            if state.isRenderingTune {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("正在更新修音…")
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
                .shadow(color: .black.opacity(0.10), radius: 4, y: 1.5)
            }
        }
        .allowsHitTesting(!state.pitchSettings.enabled)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.and.magnifyingglass")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(.tertiary)
            if state.busy != nil {
                Text("正在分析音高…").font(.system(size: 15, weight: .medium))
                Text("分析完成后，这里会显示每个音的音高。").font(.system(size: 12)).foregroundStyle(.secondary)
            } else {
                Text("还没有音高数据").font(.system(size: 15, weight: .medium))
                Text("导入一段人声录音后，这里会把每个音画成一个小方块，\n上下拖动改音高，左右拖动改节奏。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PitchEditorPalette(scheme).background)
    }

    // MARK: - 坐标

    private func geometry(_ size: CGSize) -> PitchEditorGeometry {
        PitchEditorGeometry(size: size, startTime: state.visibleStart, duration: state.visibleDuration,
                            lowMidi: state.visibleLowMidi, highMidi: state.visibleHighMidi)
    }

    private func midiRow(atY y: CGFloat, height: CGFloat) -> Int? {
        guard height > 0 else { return nil }
        let g = PitchEditorGeometry(size: CGSize(width: 1, height: height), startTime: 0, duration: 1,
                                    lowMidi: state.visibleLowMidi, highMidi: state.visibleHighMidi)
        let m = g.midi(y: y)
        return m.isFinite ? PitchEditorMath.roundedMidi(m) : nil
    }

    // MARK: - 悬停

    private func hover(_ p: CGPoint, size: CGSize) {
        let g = geometry(size)
        // 画布高度为 0 时每个半音 0 像素，换算出来是 ±∞/NaN，不能直接转整数
        let m = g.midi(y: p.y)
        let row: Int? = m.isFinite ? PitchEditorMath.roundedMidi(m) : nil
        if row != hoverMidi { hoverMidi = row }
        guard drag.mode == .none else { return }
        let items = PitchEditorLayout.items(state: state, geometry: g)
        let hit = PitchEditorMath.hitTest(p, candidates: PitchEditorLayout.candidates(items))
        if hit != hoverNoteID { hoverNoteID = hit }
        if let hit, let item = items.first(where: { $0.id == hit }) {
            hoverOnNote = true
            if !state.timing.enabled { NSCursor.resizeUpDown.set() }
            else if Self.timingHandle(at: p, in: item.rect) == .move { NSCursor.openHand.set() }
            else { NSCursor.resizeLeftRight.set() }
        } else if hoverOnNote {
            hoverOnNote = false
            NSCursor.arrow.set()
        }
    }

    /// 悬停/拖动时音块上方的小标签：原始音高 → 修正后（拖动时显示新目标）
    private func badge(size: CGSize) -> PitchEditorBadge? {
        guard let analysis = state.analysis else { return nil }
        let id: Int
        if drag.mode == .note && drag.moved { id = drag.anchorID }
        else if drag.mode == .none, let h = hoverNoteID { id = h }
        else { return nil }
        guard let note = analysis.notes.first(where: { $0.id == id }) else { return nil }
        let g = geometry(size)
        let time = state.noteTime(note)
        let center: Double
        if let t = drag.preview[id] {
            var e = state.noteEdit(for: id)
            e.targetMidi = t
            e.bypass = false
            center = PitchCorrector.correctedCenter(note, settings: state.pitchSettings, edit: e)
        } else {
            center = state.correctedCenter(of: note)
        }
        let rect = g.noteRect(start: time.start, end: time.end, center: center,
                              heightSemitones: PitchEditorLayout.blockHeight)
        if drag.horizontal, let initial = drag.times[id] {
            let delta = drag.handle == .end ? time.end - initial.end : time.start - initial.start
            return PitchEditorBadge(original: String(format: "%+.0f ms", delta * 1000),
                                    corrected: String(format: "长 %.0f ms", (time.end - time.start) * 1000), anchor: rect)
        }
        let bypass = drag.preview[id] == nil && (state.noteEdit(for: id).bypass || !state.pitchSettings.enabled)
        return PitchEditorBadge(original: PitchInspectorSelection.pitchText(note.detectedMidi),
                                corrected: bypass ? "不修" : PitchInspectorSelection.pitchText(center),
                                anchor: rect)
    }

    // MARK: - 鼠标拖动

    static func timingHandle(at point: CGPoint, in rect: CGRect) -> AppState.TimingHandle {
        guard rect.width >= 16 else { return .move }
        let edge = min(7, rect.width / 4)
        if point.x <= rect.minX + edge { return .start }
        if point.x >= rect.maxX - edge { return .end }
        return .move
    }

    private func dragChanged(_ v: DragGesture.Value, size: CGSize) {
        let g = geometry(size)
        // 上一次拖动没收到 onEnded（手势被系统取消）：先把它收尾，免得撤销分组一直开着、沿用旧的拖动状态
        if drag.mode != .none && v.startLocation != drag.origin { finishDrag() }
        if drag.mode == .none { beginDrag(at: v.startLocation, g: g) }
        switch drag.mode {
        case .note:
            let dy = v.location.y - v.startLocation.y
            let dx = v.translation.width
            if !drag.moved {
                guard max(abs(dx), abs(dy)) >= 3 else { return }
                drag.horizontal = state.timing.enabled && abs(dx) > abs(dy)
                guard drag.horizontal || abs(dy) >= 3 else { return }
                drag.moved = true
            }
            if drag.horizontal {
                state.adjustTiming(drag.times, by: Double(dx) / g.pixelsPerSecond, handle: drag.handle)
                return
            }
            guard g.pixelsPerSemitone > 0, dy.isFinite else { return }
            drag.moved = true
            let delta = -Double(dy) / g.pixelsPerSemitone
            let fine = PitchEditorModifiers.current().contains(.option)
            let targets = PitchEditorMath.groupDragTargets(anchorID: drag.anchorID, startTargets: drag.startTargets,
                                                           displayedCenters: drag.displayed, delta: delta, fine: fine)
            guard targets != drag.preview else { return }
            for (id, t) in targets where drag.preview[id] != t { applyTarget(id, t) }
            drag.preview = targets
        case .marquee:
            if !drag.moved && hypot(v.translation.width, v.translation.height) < 3 { return }
            drag.moved = true
            let r = PitchEditorMath.rect(from: v.startLocation, to: v.location)
            drag.marquee = r
            let items = PitchEditorLayout.items(state: state, geometry: g)
            let hit = PitchEditorMath.notesIntersecting(r, candidates: PitchEditorLayout.candidates(items))
            let newSel = drag.toggle ? drag.baseSelection.symmetricDifference(hit) : drag.baseSelection.union(hit)
            if newSel != state.selectedNoteIDs { state.selectedNoteIDs = newSel }
        case .none, .ignored:
            break
        }
    }

    private func beginDrag(at p: CGPoint, g: PitchEditorGeometry) {
        focused = true
        let mods = PitchEditorModifiers.current()
        let items = PitchEditorLayout.items(state: state, geometry: g)
        var d = PitchEditorDragState()
        d.origin = p
        if let id = PitchEditorMath.hitTest(p, candidates: PitchEditorLayout.candidates(items)) {
            var sel = state.selectedNoteIDs
            d.anchorID = id
            d.wasSelected = sel.contains(id)
            if mods.contains(.command) {
                if sel.contains(id) {
                    sel.remove(id)
                    state.selectedNoteIDs = sel
                    d.mode = .ignored
                    drag = d
                    return
                }
                sel.insert(id)
            } else if mods.contains(.shift) {
                sel.insert(id)
            } else if !sel.contains(id) {
                sel = [id]
            }
            if sel != state.selectedNoteIDs { state.selectedNoteIDs = sel }
            d.mode = .note
            if let item = items.first(where: { $0.id == id }) {
                d.handle = Self.timingHandle(at: p, in: item.rect)
            }
            d.times = state.selectedTimes()
            d.modifiers = mods.contains(.command) || mods.contains(.shift)
            // 一次拖动（可能改了很多音、很多次）= 一步撤销
            state.beginEditGesture()
            d.undoGroupOpen = true
            if let notes = state.analysis?.notes {
                for n in notes where sel.contains(n.id) {
                    d.startTargets[n.id] = state.targetMidi(of: n)
                    d.displayed[n.id] = state.correctedCenter(of: n)
                }
            }
        } else {
            d.mode = .marquee
            d.toggle = mods.contains(.command)
            if mods.contains(.shift) || mods.contains(.command) {
                d.baseSelection = state.selectedNoteIDs
            } else {
                d.baseSelection = []
                if !state.selectedNoteIDs.isEmpty { state.selectedNoteIDs = [] }
            }
        }
        drag = d
    }

    /// 结束撤销分组并清空拖动状态（正常松手、手势被取消、视图消失时都要走这里）
    private func finishDrag() {
        if drag.undoGroupOpen { state.endEditGesture() }
        drag = PitchEditorDragState()
    }

    private func dragEnded(_ v: DragGesture.Value, size: CGSize) {
        defer { finishDrag() }
        if drag.mode == .note && drag.moved { PitchInspectorFineBase.reset() }
        guard drag.mode == .note, !drag.moved else { return }
        let id = drag.anchorID
        // 单击已选中的音（没按修饰键）：只留下它
        if !drag.modifiers && drag.wasSelected && state.selectedNoteIDs.count > 1 {
            state.selectedNoteIDs = [id]
        }
        // 双击：恢复自动
        let now = Date()
        if let lc = lastClick, lc.id == id, now.timeIntervalSince(lc.time) <= NSEvent.doubleClickInterval {
            state.selectedNoteIDs = [id]
            state.resetSelectedNotes()
            lastClick = nil
        } else {
            lastClick = (id, now)
        }
    }

    /// 写入一个音的新目标（setNoteTarget 会顺便取消“不修”）
    private func applyTarget(_ id: Int, _ t: Double) {
        state.setNoteTarget(id, midi: t)
    }

    // MARK: - 键盘

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        let mods = press.modifiers
        switch press.key {
        case .upArrow, .downArrow:
            guard !state.selectedNoteIDs.isEmpty, !mods.contains(.command) else { return .ignored }
            let step = mods.contains(.option) ? 0.1 : 1.0
            state.nudgeSelectedNotes(semitones: press.key == .upArrow ? step : -step)
            PitchInspectorFineBase.reset()
            return .handled
        case .leftArrow, .rightArrow:
            guard !mods.contains(.command) else { return .ignored }
            if mods.contains(.option), !state.selectedNoteIDs.isEmpty, state.timing.enabled {
                state.adjustTiming(state.selectedTimes(), by: press.key == .rightArrow ? 0.01 : -0.01, handle: .move)
            } else { selectNeighbor(forward: press.key == .rightArrow, extend: mods.contains(.shift)) }
            return .handled
        case .delete, .deleteForward, KeyEquivalent("\u{7F}"), KeyEquivalent("\u{8}"):
            guard !state.selectedNoteIDs.isEmpty else { return .ignored }
            state.resetSelectedNotes()
            PitchInspectorFineBase.reset()
            return .handled
        case .escape:
            guard !state.selectedNoteIDs.isEmpty else { return .ignored }
            state.selectedNoteIDs = []
            return .handled
        default:
            if press.characters.lowercased() == "a" && mods.contains(.command) {
                state.selectAllNotes()
                return .handled
            }
            return .ignored
        }
    }

    /// ←/→：选上一个/下一个音，并在需要时滚动到可见
    private func selectNeighbor(forward: Bool, extend: Bool) {
        guard let notes = state.analysis?.notes, !notes.isEmpty else { return }
        let sel = state.selectedNoteIDs
        let idx: Int
        if sel.isEmpty {
            let mid = state.visibleStart + state.visibleDuration * 0.1
            idx = notes.firstIndex { state.noteTime($0).start >= mid } ?? 0
        } else {
            let positions = notes.indices.filter { sel.contains(notes[$0].id) }
            let base = forward ? (positions.max() ?? 0) : (positions.min() ?? 0)
            idx = min(max(base + (forward ? 1 : -1), 0), notes.count - 1)
        }
        let n = notes[idx]
        state.selectedNoteIDs = extend ? sel.union([n.id]) : [n.id]
        // 滚动到可见
        let time = state.noteTime(n)
        let s = time.start, e = time.end
        if s < state.visibleStart || e > state.visibleStart + state.visibleDuration {
            let r = PitchEditorMath.clampTimeRange(start: s - state.visibleDuration * 0.3, duration: state.visibleDuration, total: totalDuration)
            state.visibleStart = r.start
        }
        let c = state.correctedCenter(of: n)
        if c < state.visibleLowMidi + 1 || c > state.visibleHighMidi - 1 {
            let span = state.visibleHighMidi - state.visibleLowMidi
            let r = PitchEditorMath.clampPitchRange(low: c - span / 2, high: c + span / 2)
            state.visibleLowMidi = r.low; state.visibleHighMidi = r.high
        }
    }

    // MARK: - 滚动与缩放

    /// 事件坐标是相对整个编辑器（含键条和标尺）的，这里换成画布坐标
    private func handleScroll(_ s: PitchEditorScroll) {
        let size = canvasSize
        let p = CGPoint(x: s.location.x - Self.keyboardWidth, y: s.location.y - Self.rulerHeight)
        // 物理方向：dyUp > 0 表示滚轮向上推 / 双指向上（与“自然滚动”设置无关）
        let dyUp = s.inverted ? -s.dy : s.dy
        guard dyUp.isFinite, size.width > 0, size.height > 0 else { return }
        if s.command {
            let f = exp(Double(dyUp) * 0.012)
            zoomTime(factor: f, anchorX: min(max(p.x, 0), size.width), width: size.width)
            return
        }
        if s.option {
            let f = exp(Double(dyUp) * 0.012)
            let g = geometry(size)
            let anchor = g.midi(y: min(max(p.y, 0), size.height))
            let r = PitchEditorMath.zoomPitch(low: state.visibleLowMidi, high: state.visibleHighMidi, anchorMidi: anchor, factor: f)
            state.visibleLowMidi = r.low; state.visibleHighMidi = r.high
            return
        }
        let g = geometry(size)
        // 画布还没布局好（宽或高为 0）时，像素换算成秒/半音会除以 0，跳过这次滚动
        guard g.pixelsPerSecond > 0, g.pixelsPerSemitone > 0, s.dx.isFinite, s.dy.isFinite else { return }
        if abs(s.dx) > 0 {
            let r = PitchEditorMath.clampTimeRange(start: state.visibleStart - Double(s.dx) / g.pixelsPerSecond,
                                                   duration: state.visibleDuration, total: totalDuration)
            if r.start != state.visibleStart { state.visibleStart = r.start }
        }
        if abs(s.dy) > 0 {
            let dm = Double(s.dy) / g.pixelsPerSemitone
            let r = PitchEditorMath.clampPitchRange(low: state.visibleLowMidi + dm, high: state.visibleHighMidi + dm)
            if r.low != state.visibleLowMidi { state.visibleLowMidi = r.low; state.visibleHighMidi = r.high }
        }
    }

    private func handleMagnify(_ m: CGFloat, at loc: CGPoint) {
        let size = canvasSize
        guard m.isFinite, m > -1, size.width > 0 else { return }
        let x = min(max(loc.x - Self.keyboardWidth, 0), size.width)
        zoomTime(factor: 1 + Double(m), anchorX: x, width: size.width)
    }

    private func zoomTime(factor: Double, anchorX: CGFloat, width: CGFloat) {
        let g = PitchEditorGeometry(size: CGSize(width: max(1, width), height: 1), startTime: state.visibleStart,
                                    duration: state.visibleDuration, lowMidi: 0, highMidi: 1)
        let anchor = g.time(x: anchorX)
        let r = PitchEditorMath.zoomTime(start: state.visibleStart, duration: state.visibleDuration,
                                         anchor: anchor, factor: factor, total: totalDuration)
        state.visibleStart = r.start
        state.visibleDuration = r.duration
    }

    private func fitTime() {
        let total = totalDuration
        guard total > 0 else { return }
        let r = PitchEditorMath.clampTimeRange(start: 0, duration: total, total: total)
        state.visibleStart = r.start
        state.visibleDuration = r.duration
    }

    private func fitPitch() {
        guard let a = state.analysis else { return }
        let r = PitchEditorView.pitchFit(for: a, state: state)
        state.visibleLowMidi = r.low
        state.visibleHighMidi = r.high
    }

    /// 全曲音高范围：优先用音符（音符多时去掉最高最低各 1%，不让个别误判的音把范围撑得太大），
    /// 没有音符就用有声帧的 2%–98% 分位
    static func pitchFit(for a: VocalAnalysis, state: AppState) -> (low: Double, high: Double) {
        var lo = Double.infinity, hi = -Double.infinity
        if !a.notes.isEmpty {
            let lows = a.notes.map { min($0.detectedMidi, state.correctedCenter(of: $0)) }.sorted()
            let highs = a.notes.map { max($0.detectedMidi, state.correctedCenter(of: $0)) }.sorted()
            let trim = a.notes.count >= 40 ? Int(Double(a.notes.count) * 0.01) : 0
            lo = lows[trim]
            hi = highs[highs.count - 1 - trim]
        }
        if !lo.isFinite {
            let a4 = state.pitchSettings.referenceA4
            let ms = a.track.frequencies.filter { $0 > 0 }.map { PitchMath.hzToMidi(Double($0), a4: a4) }.sorted()
            if !ms.isEmpty {
                lo = ms[Int(Double(ms.count - 1) * 0.02)]
                hi = ms[Int(Double(ms.count - 1) * 0.98)]
            }
        }
        return PitchEditorMath.fitPitchRange(minMidi: lo, maxMidi: hi)
    }

    /// 打开工程/分析结果变化时自动把纵向范围设为全曲音高（同一份分析只做一次，切换视图回来不会重置用户的缩放）
    private func autoFitIfNeeded(_ sig: PitchEditorAnalysisSignature) {
        let key = ObjectIdentifier(state)
        guard PitchEditorFitMemory.last[key] != sig else { return }
        PitchEditorFitMemory.last[key] = sig
        fitPitch()
        let r = PitchEditorMath.clampTimeRange(start: state.visibleStart, duration: state.visibleDuration, total: totalDuration)
        if r.start != state.visibleStart { state.visibleStart = r.start }
        if r.duration != state.visibleDuration { state.visibleDuration = r.duration }
        state.selectedNoteIDs = state.selectedNoteIDs.filter { id in state.analysis?.notes.contains { $0.id == id } ?? false }
    }
}

// MARK: - 辅助类型

struct PitchEditorDragState {
    enum Mode { case none, note, marquee, ignored }
    var mode: Mode = .none
    var origin: CGPoint = .zero      // 这次拖动按下的位置（识别新的一次拖动）
    var undoGroupOpen = false        // 已调用 beginEditGesture，松手时要 endEditGesture
    var anchorID: Int = -1
    var moved = false
    var wasSelected = false
    var modifiers = false
    var toggle = false
    var horizontal = false
    var handle = AppState.TimingHandle.move
    var times: [Int: TimingEdit] = [:]
    var startTargets: [Int: Double] = [:]
    var displayed: [Int: Double] = [:]
    var preview: [Int: Double] = [:]
    var baseSelection: Set<Int> = []
    var marquee: CGRect?
}

struct PitchEditorAnalysisSignature: Equatable {
    var frames: Int
    var notes: Int
    var firstStart: Int
    var lastEnd: Int
    var sumMidi: Double

    init(analysis a: VocalAnalysis) {
        frames = a.track.frameCount
        notes = a.notes.count
        firstStart = a.notes.first?.startFrame ?? -1
        lastEnd = a.notes.last?.endFrame ?? -1
        sumMidi = a.notes.reduce(0) { $0 + $1.detectedMidi }
    }
}

/// 当前按住的修饰键。SwiftUI 的拖动手势不带修饰键信息，这里用事件监视器记下最近一次鼠标/修饰键事件上的
/// 修饰键（按下鼠标那一刻的状态最准确）；太久没有事件时退回到键盘实时状态。
@MainActor enum PitchEditorModifiers {
    private static var recorded: NSEvent.ModifierFlags = []
    private static var stamp: Date = .distantPast

    static func record(_ e: NSEvent) {
        recorded = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        stamp = Date()
    }

    static func current() -> NSEvent.ModifierFlags {
        if Date().timeIntervalSince(stamp) < 1 { return recorded }
        return NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
    }
}

@MainActor enum PitchEditorFitMemory {
    static var last: [ObjectIdentifier: PitchEditorAnalysisSignature] = [:]
}
