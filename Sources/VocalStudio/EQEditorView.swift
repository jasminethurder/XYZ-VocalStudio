import SwiftUI
import AppKit
import Observation
import VocalDSP

// 【F 负责】频响曲线编辑器（大图）：对数频率轴，可拖动的频段节点，实时频谱背景。
// 交互：拖动节点改频率/增益（⇧ 只改增益）、滚轮/捏合改宽窄（Q）、双击节点开/关、双击空白处添加频段、右键菜单。

/// 编辑器的交互状态（悬停、拖动、滚轮监听）
@MainActor @Observable final class EQEditorModel {
    var hovered: EQNodeID?
    var dragging: EQNodeID?
    var shiftDragging = false

    @ObservationIgnored var dragStart: (id: EQNodeID?, point: CGPoint, frequency: Double, gain: Double)?
    @ObservationIgnored var magnifyStartQ: (id: UUID, q: Double)?
    @ObservationIgnored var lastClick: (time: TimeInterval, point: CGPoint)?
    @ObservationIgnored var scrollMonitor: Any?
    @ObservationIgnored var flagsMonitor: Any?
    /// 最近一个键盘/鼠标事件上 ⇧ 是否按着
    @ObservationIgnored var shiftKey = false
    @ObservationIgnored var nodes: [EQNode] = []
    /// 绘图区在窗口里的位置（左上原点），滚轮换算坐标用
    @ObservationIgnored var plotFrame: CGRect = .zero
    /// 正在进行的拖动/捏合手势数（已调用 beginEditGesture、还没 end 的），保证成对调用
    @ObservationIgnored var openEditGestures = 0
}

struct EQEditorView: View {
    @Bindable var state: AppState
    /// 只给调试截图用：一打开就当作鼠标悬停在第几个频段上（显示数值气泡）
    var previewHoverBandIndex: Int? = nil
    @AppStorage("eqEditor.showSpectrum") private var showSpectrum = true
    @State private var model = EQEditorModel()
    @State private var focus = EQFocus.shared
    @Environment(\.colorScheme) private var scheme
    @Environment(\.editGesture) private var editGesture

    private var vocal: VocalChainSettings { state.mixSettings.vocal }
    private var colors: EQEditorColors { EQEditorColors(scheme: scheme) }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
                .padding(.horizontal, 14)
                .padding(.top, 9)
                .padding(.bottom, 6)
            plot
                .padding(.horizontal, 8)
            legend
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .padding(.bottom, 9)
        }
        .onAppear {
            installScrollMonitor()
            if let i = previewHoverBandIndex, i < vocal.eq.bands.count {
                let id = vocal.eq.bands[i].id
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { model.hovered = .band(id) }
            }
        }
        .onDisappear {
            removeScrollMonitor()
            while model.openEditGestures > 0 { endEdit() }
        }
    }

    // MARK: - 一次拖动 = 一步撤销

    private func beginEdit() {
        model.openEditGestures += 1
        editGesture.begin()
    }

    private func endEdit() {
        guard model.openEditGestures > 0 else { return }
        model.openEditGestures -= 1
        editGesture.end()
    }

    // MARK: - 顶部一行

    private var toolbar: some View {
        HStack(spacing: 14) {
            Toggle(isOn: $state.mixSettings.vocal.eq.enabled) {
                Text("均衡").font(.system(size: 12, weight: .semibold))
            }
            .toggleStyle(.accentSwitch)
            .controlSize(.small)
            .help("均衡（EQ）总开关。关掉后曲线只显示低切，方便对比处理前后的差别。")

            Toggle(isOn: $showSpectrum) {
                Text("显示频谱").font(.system(size: 12))
            }
            .toggleStyle(.checkbox)
            .help("在背景里实时显示人声的频谱（播放时更新），看看哪段频率太突出。")

            HStack(spacing: 4) {
                Image(systemName: "questionmark.circle")
                Text("操作说明")
            }
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .fixedSize()
            .help("拖动圆点：左右改频率、上下改增益（按住 ⇧ 只改增益）\n滚轮或触控板捏合：改宽窄（Q）\n双击圆点：开/关这个频段\n双击空白处：在那里添加一个频段\n右键圆点：改类型、斜率、重置、删除\n灰色菱形是低切，可以左右拖")

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Image(systemName: "wand.and.stars").foregroundStyle(Color.vocalAccent)
                Text("预设：").foregroundStyle(.secondary)
                Text(state.inspectorPresetName).fontWeight(.medium).lineLimit(1)
            }
            .font(.system(size: 11.5))
            .fixedSize()

            Button {
                zeroAllGains()
            } label: {
                Label("全部归零", systemImage: "arrow.counterclockwise")
                    .font(.system(size: 11.5))
            }
            .controlSize(.small)
            .help("把所有频段的增益设回 0 dB")
        }
        .frame(height: 24)
    }

    // MARK: - 绘图区

    private var plot: some View {
        GeometryReader { geo in
            let geom = EQPlotGeometry(rect: EQEditorLayout.plotRect(in: geo.size))
            let nodes = EQNode.nodes(for: vocal, geom: geom)
            let selected = focus.selectedBandID.map { EQNodeID.band($0) }
            let highlight: UUID? = {
                if case .band(let id)? = model.dragging ?? model.hovered { return id }
                return focus.selectedBandID
            }()
            ZStack(alignment: .topLeading) {
                EQGridLayer(geom: geom, colors: colors).equatable()
                if showSpectrum {
                    EQSpectrumLayer(playback: state.playback, sampleRate: state.eqSampleRate,
                                    isPlaying: state.transport.isPlaying, geom: geom, colors: colors)
                }
                EQCurveLayer(vocal: vocal, sampleRate: state.eqSampleRate, geom: geom, colors: colors,
                             highlightedBand: highlight).equatable()
                if !vocal.eq.enabled {
                    Text("均衡已关闭（曲线只显示低切）")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule().fill(.regularMaterial))
                        .position(x: geom.rect.midX, y: geom.rect.minY + 18)
                        .allowsHitTesting(false)
                }
                EQNodeLayer(nodes: nodes, eqEnabled: vocal.eq.enabled, hovered: model.hovered, selected: selected,
                            dragging: model.dragging, colors: colors).equatable()
                bubble(nodes: nodes, geom: geom)
            }
            .contentShape(Rectangle())
            .gesture(dragGesture(geom: geom))
            .simultaneousGesture(magnifyGesture)
            .onContinuousHover(coordinateSpace: .local) { phase in
                // 保险：拖动被系统打断（没收到 onEnded）时，鼠标松开后的第一次悬停把拖动状态收尾，撤销分组也随之结束
                if model.dragStart != nil || model.dragging != nil, NSEvent.pressedMouseButtons & 1 == 0 {
                    model.dragStart = nil
                    if model.dragging != nil { endEdit() }
                    model.dragging = nil
                    model.shiftDragging = false
                }
                switch phase {
                case .active(let p):
                    let hit = hitTest(p, nodes: nodes)
                    if hit != model.hovered { model.hovered = hit; updateCursor() }
                case .ended:
                    if model.hovered != nil { model.hovered = nil }
                    if model.dragging == nil { NSCursor.arrow.set() }
                }
            }
            .contextMenu { contextMenuItems }
            .onChange(of: nodes) { _, n in model.nodes = n }
            .onChange(of: geo.frame(in: .global)) { _, f in model.plotFrame = f }
            .onAppear { model.nodes = nodes; model.plotFrame = geo.frame(in: .global) }
        }
        .frame(minHeight: 220)
    }

    // MARK: - 悬停/拖动的数值气泡

    @ViewBuilder private func bubble(nodes: [EQNode], geom: EQPlotGeometry) -> some View {
        if let id = model.dragging ?? model.hovered, let node = nodes.first(where: { $0.id == id }) {
            let dragging = model.dragging == id
            let text = dragging ? dragText(node) : node.tooltip
            let above = node.point.y > geom.rect.minY + 44
            let w = estimatedWidth(text)
            let x = min(max(node.point.x, geom.rect.minX + w / 2 + 4), geom.rect.maxX - w / 2 - 4)
            let y = above ? node.point.y - 26 : node.point.y + 26
            HStack(spacing: 5) {
                Circle().fill(node.color).frame(width: 7, height: 7)
                Text(text)
                    .font(.system(size: 11, weight: dragging ? .semibold : .regular).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(.regularMaterial)
                    .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
            )
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(node.color.opacity(0.5), lineWidth: 1))
            .position(x: x, y: y)
            .allowsHitTesting(false)
        }
    }

    private func dragText(_ node: EQNode) -> String {
        if node.kind == nil { return "低切 \(EQFormat.hz(node.frequency))" }
        if node.kind == .lowCut || node.kind == .highCut {
            return "\(node.label)  \(EQFormat.hz(node.frequency))"
        }
        let tail = model.shiftDragging ? "  ⇧ 只改增益" : ""
        return "\(node.label)  \(EQFormat.hz(node.frequency))  \(EQFormat.db(node.gainDb))\(tail)"
    }

    private func estimatedWidth(_ s: String) -> CGFloat {
        var w: CGFloat = 28
        for ch in s.unicodeScalars { w += ch.value > 0x2E80 ? 11.5 : 6.6 }
        return w
    }

    // MARK: - 底部图例（每个频段一个小标签，点选 / 双击开关）

    private var legend: some View {
        HStack(spacing: 8) {
            // 放得下就显示“编号 + 名字 + 数值”，放不下只显示“编号 + 数值”，再放不下就可以横向滚动
            ViewThatFits(in: .horizontal) {
                legendChips(compact: false)
                legendChips(compact: true)
                ScrollView(.horizontal, showsIndicators: false) { legendChips(compact: true) }
                    .scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if vocal.eq.bands.count < EQSettings.maxBands {
                Button { addBand(at: nil, gain: 0) } label: {
                    Label("添加频段", systemImage: "plus")
                        .font(.system(size: 11))
                }
                .controlSize(.small)
                .buttonStyle(.borderless)
                .fixedSize()
                .help("在空出来的频率上添加一个钟形频段（也可以双击曲线空白处）")
            }
        }
        .frame(height: 22)
    }

    private func legendChips(compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 6) {
            legendChip(id: .lowCut, index: -1, title: "低切", showTitle: !compact, value: EQFormat.hz(vocal.highPassHz),
                       enabled: vocal.highPassEnabled)
            ForEach(Array(vocal.eq.bands.enumerated()), id: \.element.id) { i, b in
                legendChip(id: .band(b.id), index: i, title: b.inspectorLabel, showTitle: !compact,
                           value: b.isCutType ? EQFormat.hz(b.frequency) : EQFormat.db(b.gainDb),
                           enabled: b.enabled && vocal.eq.enabled)
            }
        }
        .padding(1)
        .fixedSize()
    }

    private func legendChip(id: EQNodeID, index: Int, title: String, showTitle: Bool, value: String, enabled: Bool) -> some View {
        let isSelected: Bool = {
            if case .band(let u) = id { return focus.selectedBandID == u }
            return false
        }()
        let color = index >= 0 ? EQPalette.color(index) : EQPalette.lowCut
        return HStack(spacing: 4) {
            if index >= 0 {
                EQBandDot(index: index, enabled: enabled, size: 13)
            } else {
                Image(systemName: "diamond.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(enabled ? color : color.opacity(0.5))
                    .frame(width: 13, height: 13)
            }
            if showTitle {
                Text(title)
                    .font(.system(size: 11))
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .fixedSize()
        .opacity(enabled ? 1 : 0.5)
        .padding(.horizontal, 7)
        .frame(height: 22)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? color.opacity(0.16) : Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isSelected ? color.opacity(0.7) : Color.clear, lineWidth: 1)
        )
        .fixedSize()
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onTapGesture(count: 2) { toggle(id) }
        .onTapGesture { if case .band(let u) = id { focus.selectedBandID = u } }
        .help(title + "：" + (enabled ? "单击选中，双击关闭" : "已关闭，双击打开"))
    }

    // MARK: - 命中测试

    private func hitTest(_ p: CGPoint, nodes: [EQNode]) -> EQNodeID? {
        var best: (EQNodeID, CGFloat)?
        for n in nodes {
            let d = hypot(n.point.x - p.x, n.point.y - p.y)
            let radius: CGFloat = 13
            guard d <= radius else { continue }
            if best == nil || d < best!.1 - 0.5 || (abs(d - best!.1) <= 0.5 && isSelected(n.id)) {
                best = (n.id, d)
            }
        }
        return best?.0
    }

    private func isSelected(_ id: EQNodeID) -> Bool {
        if case .band(let u) = id { return focus.selectedBandID == u }
        return false
    }

    private func updateCursor() {
        if model.dragging != nil { NSCursor.closedHand.set() }
        else if model.hovered != nil { NSCursor.openHand.set() }
        else { NSCursor.arrow.set() }
    }

    // MARK: - 拖动（含单击选中、双击判断）

    private func dragGesture(geom: EQPlotGeometry) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { v in
                if model.dragStart == nil {
                    let hit = hitTest(v.startLocation, nodes: model.nodes)
                    if let hit, let node = model.nodes.first(where: { $0.id == hit }) {
                        model.dragStart = (hit, node.point, node.frequency, node.gainDb)
                        if case .band(let u) = hit { focus.selectedBandID = u }
                    } else {
                        model.dragStart = (nil, v.startLocation, 0, 0)
                    }
                }
                guard let start = model.dragStart, let id = start.id else { return }
                let moved = abs(v.translation.width) + abs(v.translation.height)
                guard moved >= 1 else { return }
                if model.dragging != id {
                    if model.dragging == nil { beginEdit() }
                    model.dragging = id
                    NSCursor.closedHand.set()
                }
                let shift = model.shiftKey || NSEvent.modifierFlags.contains(.shift)
                if shift != model.shiftDragging { model.shiftDragging = shift }
                let x = start.point.x + v.translation.width
                let y = start.point.y + v.translation.height
                // 某个方向没动就保留原值（避免只上下拖时频率被取整）
                let f = (shift || abs(v.translation.width) < 0.5) ? start.frequency : Self.roundFrequency(geom.frequency(atX: x))
                let g = abs(v.translation.height) < 0.5 ? start.gain : Self.roundGain(geom.gain(atY: y))
                apply(id: id, frequency: f, gain: g)
            }
            .onEnded { v in
                let start = model.dragStart
                model.dragStart = nil
                let wasDragging = model.dragging != nil
                if wasDragging { endEdit() }
                model.dragging = nil
                model.shiftDragging = false
                updateCursor()
                // 判断双击：两次点击都几乎没动、时间间隔在系统双击时间内、位置接近
                let moved = abs(v.translation.width) + abs(v.translation.height)
                guard !wasDragging, moved < 3 else { model.lastClick = nil; return }
                let now = ProcessInfo.processInfo.systemUptime
                if let last = model.lastClick, now - last.time <= NSEvent.doubleClickInterval,
                   hypot(last.point.x - v.location.x, last.point.y - v.location.y) < 6 {
                    model.lastClick = nil
                    if let id = start?.id {
                        toggle(id)
                    } else if vocal.eq.bands.count < EQSettings.maxBands, geom.rect.contains(v.location) {
                        addBand(at: geom.frequency(atX: v.location.x), gain: Self.roundGain(geom.gain(atY: v.location.y)))
                    }
                } else {
                    model.lastClick = (now, v.location)
                    if start?.id == nil, geom.rect.contains(v.location) { focus.selectedBandID = nil }
                }
            }
    }

    private static func roundFrequency(_ f: Double) -> Double {
        let c = min(max(f, EQRanges.frequency.lowerBound), EQRanges.frequency.upperBound)
        if c < 100 { return (c * 10).rounded() / 10 }
        if c < 1000 { return c.rounded() }
        return (c / 10).rounded() * 10
    }

    private static func roundGain(_ g: Double) -> Double {
        let c = min(max(g, EQRanges.gain.lowerBound), EQRanges.gain.upperBound)
        let r = (c * 10).rounded() / 10
        return abs(r) < 0.25 ? 0 : r      // 靠近 0 dB 时吸附
    }

    private func apply(id: EQNodeID, frequency: Double, gain: Double) {
        var s = state.mixSettings
        switch id {
        case .lowCut:
            s.vocal.highPassHz = min(max(frequency, EQRanges.lowCutHz.lowerBound), EQRanges.lowCutHz.upperBound)
        case .band(let u):
            guard let i = s.vocal.eq.bands.firstIndex(where: { $0.id == u }) else { return }
            s.vocal.eq.bands[i].frequency = frequency
            if !s.vocal.eq.bands[i].isCutType { s.vocal.eq.bands[i].gainDb = gain }
        }
        state.mixSettings = s
    }

    // MARK: - 宽窄（Q）：捏合 / 滚轮

    /// 捏合作用的频段：拖动中/悬停的优先，其次是选中的
    private func qTarget() -> UUID? {
        if case .band(let u)? = model.dragging ?? model.hovered { return u }
        return focus.selectedBandID
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { v in
                if model.magnifyStartQ == nil, let u = qTarget(),
                   let b = state.mixSettings.vocal.eq.bands.first(where: { $0.id == u }) {
                    model.magnifyStartQ = (u, b.q)
                    beginEdit()
                }
                guard let start = model.magnifyStartQ else { return }
                // 手指张开 = 范围变宽 = Q 变小
                setQ(start.id, start.q / max(Double(v.magnification), 0.05))
            }
            .onEnded { _ in
                if model.magnifyStartQ != nil { endEdit() }
                model.magnifyStartQ = nil
            }
    }

    private func setQ(_ id: UUID, _ q: Double) {
        var s = state.mixSettings
        guard let i = s.vocal.eq.bands.firstIndex(where: { $0.id == id }) else { return }
        let c = min(max(q, EQRanges.q.lowerBound), EQRanges.q.upperBound)
        s.vocal.eq.bands[i].q = (c * 100).rounded() / 100
        state.mixSettings = s
    }

    private func installScrollMonitor() {
        guard model.scrollMonitor == nil else { return }
        let model = self.model
        // 记录 ⇧ 状态（拖动时“只改增益”用）
        model.flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .leftMouseDown, .leftMouseDragged]) { event in
            let shift = event.modifierFlags.contains(.shift)
            MainActor.assumeIsolated { model.shiftKey = shift }
            return event
        }
        let state = self.state
        let focus = self.focus
        model.scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            let dy = Double(event.scrollingDeltaY)
            let precise = event.hasPreciseScrollingDeltas
            // 事件位置换算到窗口内容（左上原点），再换到绘图区本地坐标
            // （没有窗口的事件，locationInWindow 是屏幕坐标，找鼠标所在的窗口再换算）
            var windowPoint: CGPoint?
            let win = event.window ?? NSApp.windows.first { $0.isVisible && $0.frame.contains(event.locationInWindow) }
            if let win, let content = win.contentView {
                let inWindow = event.window != nil ? event.locationInWindow : win.convertPoint(fromScreen: event.locationInWindow)
                let pv = content.convert(inWindow, from: nil)
                windowPoint = CGPoint(x: pv.x, y: content.isFlipped ? pv.y : content.bounds.height - pv.y)
            }
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let wp = windowPoint, model.plotFrame.contains(wp) else { return false }
                let loc = CGPoint(x: wp.x - model.plotFrame.minX, y: wp.y - model.plotFrame.minY)
                // 作用对象：鼠标下的频段；否则是选中的频段（鼠标在它附近时）
                var target: UUID?
                let near = model.nodes
                    .map { ($0, hypot($0.point.x - loc.x, $0.point.y - loc.y)) }
                    .filter { $0.1 <= 16 }
                    .min { $0.1 < $1.1 }
                if case .band(let u)? = near?.0.id {
                    target = u
                } else if let sel = focus.selectedBandID,
                          let n = model.nodes.first(where: { $0.id == .band(sel) }),
                          hypot(n.point.x - loc.x, n.point.y - loc.y) < 60 {
                    target = sel
                }
                guard let id = target,
                      let i = state.mixSettings.vocal.eq.bands.firstIndex(where: { $0.id == id }) else { return false }
                guard dy != 0 else { return true }
                let k = precise ? 0.006 : 0.08
                var s = state.mixSettings
                let q = s.vocal.eq.bands[i].q * exp(dy * k)
                s.vocal.eq.bands[i].q = (min(max(q, EQRanges.q.lowerBound), EQRanges.q.upperBound) * 100).rounded() / 100
                state.mixSettings = s
                return true
            }
            return consumed ? nil : event
        }
    }

    private func removeScrollMonitor() {
        if let m = model.scrollMonitor { NSEvent.removeMonitor(m) }
        if let m = model.flagsMonitor { NSEvent.removeMonitor(m) }
        model.scrollMonitor = nil
        model.flagsMonitor = nil
    }

    // MARK: - 右键菜单

    @ViewBuilder private var contextMenuItems: some View {
        switch model.hovered {
        case .band(let u)?:
            if let i = vocal.eq.bands.firstIndex(where: { $0.id == u }) {
                bandMenu(vocal.eq.bands[i], index: i)
            }
        case .lowCut?:
            Button(vocal.highPassEnabled ? "关闭低切" : "打开低切") { toggle(.lowCut) }
            Button("低切恢复 \(Int(VocalChainSettings().highPassHz)) Hz") {
                state.mixSettings.vocal.highPassHz = VocalChainSettings().highPassHz
            }
        case nil:
            Button("添加钟形频段") { addBand(at: nil, gain: 0) }
                .disabled(vocal.eq.bands.count >= EQSettings.maxBands)
            Button("全部增益归零") { zeroAllGains() }
            Button("恢复默认的 6 个频段") { state.mixSettings.vocal.eq.bands = EQSettings.defaultBands }
            Divider()
            Toggle("显示频谱", isOn: $showSpectrum)
            Toggle("均衡开启", isOn: $state.mixSettings.vocal.eq.enabled)
        }
    }

    @ViewBuilder private func bandMenu(_ band: EQBand, index: Int) -> some View {
        Text("\(index + 1) \(band.inspectorLabel)")
        Menu("类型") {
            ForEach(EQBandKind.allCases, id: \.self) { k in
                Toggle(k.displayName, isOn: Binding(
                    get: { band.kind == k },
                    set: { on in if on { updateBand(band.id) { b in
                        let wasCut = b.isCutType
                        b.kind = k
                        if b.isCutType != wasCut || (k == .peak && wasCut) { b.q = k == .peak ? 1.0 : 0.707 }
                    } } }))
            }
        }
        if band.isCutType {
            Menu("斜率") {
                ForEach([12, 24], id: \.self) { sl in
                    Toggle("\(sl) dB/倍频程", isOn: Binding(
                        get: { band.slopeDbPerOct == sl },
                        set: { on in if on { updateBand(band.id) { $0.slopeDbPerOct = sl } } }))
                }
            }
        }
        Button(band.enabled ? "关闭这个频段" : "打开这个频段") { toggle(.band(band.id)) }
        if !band.isCutType {
            Button("增益归零") { updateBand(band.id) { $0.gainDb = 0 } }
        }
        Button("重置这个频段") {
            updateBand(band.id) { b in
                if let d = EQSettings.defaultBandForReset(at: index) {
                    b.kind = d.kind; b.frequency = d.frequency; b.gainDb = d.gainDb; b.q = d.q
                    b.slopeDbPerOct = d.slopeDbPerOct; b.enabled = true
                } else {
                    b.gainDb = 0; b.q = b.kind == .peak ? 1.0 : 0.707; b.enabled = true
                }
            }
        }
        Divider()
        Button("删除这个频段", role: .destructive) {
            var s = state.mixSettings
            s.vocal.eq.bands.removeAll { $0.id == band.id }
            state.mixSettings = s
            if focus.selectedBandID == band.id { focus.selectedBandID = nil }
        }
    }

    // MARK: - 修改

    private func updateBand(_ id: UUID, _ mutate: (inout EQBand) -> Void) {
        var s = state.mixSettings
        guard let i = s.vocal.eq.bands.firstIndex(where: { $0.id == id }) else { return }
        mutate(&s.vocal.eq.bands[i])
        state.mixSettings = s
    }

    private func toggle(_ id: EQNodeID) {
        switch id {
        case .lowCut:
            state.mixSettings.vocal.highPassEnabled.toggle()
        case .band(let u):
            updateBand(u) { $0.enabled.toggle() }
            focus.selectedBandID = u
        }
    }

    private func addBand(at frequency: Double?, gain: Double) {
        var s = state.mixSettings
        guard s.vocal.eq.bands.count < EQSettings.maxBands else { return }
        let f = Self.roundFrequency(frequency ?? s.vocal.eq.suggestedNewBandFrequency())
        let band = EQBand(kind: .peak, frequency: f, gainDb: gain, q: 1.0, label: EQSettings.suggestedLabel(for: f))
        s.vocal.eq.bands.append(band)
        state.mixSettings = s
        focus.selectedBandID = band.id
    }

    private func zeroAllGains() {
        var s = state.mixSettings
        for i in s.vocal.eq.bands.indices { s.vocal.eq.bands[i].gainDb = 0 }
        state.mixSettings = s
    }
}
