import SwiftUI
import VocalPitch

// 【E 负责】音高编辑器主画布：背景行、网格、音块、音高曲线、音名。
// 只画可见范围；同类元素合并成一条 Path 一次性填充/描边，全曲缩放时也能保持 60 fps。

/// 编辑器配色（深色/浅色各一套）
struct PitchEditorPalette {
    let dark: Bool

    init(_ scheme: ColorScheme) { dark = scheme == .dark }

    var background: Color { dark ? Color(red: 0.102, green: 0.106, blue: 0.118) : Color(red: 0.972, green: 0.974, blue: 0.980) }
    var inKeyRow: Color { dark ? Color.white.opacity(0.032) : Color.white }
    var outKeyRow: Color { dark ? Color.black.opacity(0.20) : Color(red: 0.20, green: 0.22, blue: 0.28).opacity(0.042) }
    var tonicRow: Color { dark ? Color.vocalAccent.opacity(0.045) : Color.vocalAccent.opacity(0.05) }
    var rowLine: Color { dark ? Color.white.opacity(0.040) : Color.black.opacity(0.045) }
    var octaveLine: Color { dark ? Color.white.opacity(0.12) : Color.black.opacity(0.13) }
    var timeMinor: Color { dark ? Color.white.opacity(0.022) : Color.black.opacity(0.028) }
    var timeMajor: Color { dark ? Color.white.opacity(0.065) : Color.black.opacity(0.075) }

    // 音块
    var autoNote: Color { dark ? Color(red: 0.38, green: 0.63, blue: 1.0) : Color(red: 0.22, green: 0.50, blue: 0.95) }
    var manualNote: Color { dark ? Color(red: 0.74, green: 0.54, blue: 1.0) : Color(red: 0.55, green: 0.33, blue: 0.92) }
    var bypassNote: Color { dark ? Color(white: 0.55) : Color(white: 0.55) }
    var noteFillOpacity: Double { dark ? 0.34 : 0.24 }
    var selectedFillOpacity: Double { dark ? 0.60 : 0.46 }
    var selectedStroke: Color { dark ? Color.white : Color(red: 0.06, green: 0.16, blue: 0.42) }
    var noteLabel: Color { dark ? Color.white.opacity(0.92) : Color(red: 0.07, green: 0.13, blue: 0.30) }
    var noteLabelSelected: Color { dark ? Color.white : Color(red: 0.04, green: 0.09, blue: 0.24) }

    // 曲线
    var originalCurve: Color { dark ? Color.white.opacity(0.42) : Color.black.opacity(0.36) }
    var correctedCurve: Color { Color.pitchCorrected }

    // 钢琴键
    // 深色下白键压暗一些，不和旁边的深色画布形成刺眼的白条
    var whiteKey: Color { dark ? Color(white: 0.66) : Color(white: 1.0) }          // 白键靠弹奏端（右）
    var whiteKeyBack: Color { dark ? Color(white: 0.53) : Color(white: 0.90) }      // 白键靠后（左），略暗
    var blackKey: Color { dark ? Color(white: 0.06) : Color(white: 0.12) }          // 黑键后端
    var blackKeyFront: Color { dark ? Color(white: 0.20) : Color(white: 0.30) }     // 黑键前端
    var keyGap: Color { dark ? Color(white: 0.05) : Color(white: 0.70) }            // 白键之间的缝
    var keyMarkColumn: Color { dark ? Color(white: 0.13) : Color(white: 0.95) }   // 键右边调内音色条那一列的底色
    var keyLabel: Color { dark ? Color.black.opacity(0.78) : Color.black.opacity(0.55) }
    var keyboardEdge: Color { dark ? Color.black.opacity(0.6) : Color.black.opacity(0.18) }

    // 标尺
    var rulerBackground: Color { dark ? Color(red: 0.135, green: 0.14, blue: 0.155) : Color(red: 0.935, green: 0.937, blue: 0.945) }
    var rulerTick: Color { dark ? Color.white.opacity(0.32) : Color.black.opacity(0.32) }
    var rulerText: Color { dark ? Color.white.opacity(0.62) : Color.black.opacity(0.58) }

    // 播放/循环
    var playhead: Color { dark ? Color.white.opacity(0.92) : Color(red: 0.12, green: 0.13, blue: 0.16) }
    var loopFill: Color { Color.vocalAccent.opacity(dark ? 0.06 : 0.045) }
    var loopEdge: Color { Color.vocalAccent.opacity(0.55) }
    var hoverRow: Color { dark ? Color.white.opacity(0.045) : Color.vocalAccent.opacity(0.06) }
}

/// 一个可见音块的排版结果（画图和命中测试共用）
struct PitchEditorNoteItem {
    enum Kind { case auto, manual, bypass }
    var id: Int
    var rect: CGRect
    var ghostRect: CGRect?        // 修正前的位置（偏差大于 5 音分才有）
    var center: Double            // 显示位置（修正后中心）
    var detected: Double
    var target: Double
    var kind: Kind
    var selected: Bool
}

@MainActor
enum PitchEditorLayout {
    static let blockHeight: Double = 0.8

    /// 可见音块。preview：正在拖动的音 → 新目标（拖动中立即显示，不等状态刷新）
    static func items(state: AppState, geometry g: PitchEditorGeometry, preview: [Int: Double] = [:]) -> [PitchEditorNoteItem] {
        guard let analysis = state.analysis else { return [] }
        let track = analysis.track
        let hop = track.frameDuration
        let settings = state.pitchSettings
        let edits = state.noteEdits
        let selected = state.selectedNoteIDs
        let timing = state.timing
        let map = state.timingMap
        let t0 = g.startTime, t1 = g.endTime
        var out: [PitchEditorNoteItem] = []
        out.reserveCapacity(64)
        for note in analysis.notes {
            let s = map.target(Double(note.startFrame) * hop)
            let e = map.target(Double(note.endFrame) * hop)
            if e < t0 { continue }
            if s > t1 { break }
            let edit = edits[note.id]
            var kind: PitchEditorNoteItem.Kind = .auto
            let center: Double
            let target: Double
            if let p = preview[note.id] {
                var pe = edit ?? NoteEdit()
                pe.targetMidi = p
                pe.bypass = false
                center = PitchCorrector.correctedCenter(note, settings: settings, edit: pe)
                target = p
                kind = .manual
            } else {
                center = state.correctedCenter(of: note)
                target = state.targetMidi(of: note)
                if edit?.targetMidi != nil { kind = .manual }
            }
            if preview[note.id] == nil && (edit?.bypass == true || !settings.enabled) { kind = .bypass }
            if timing.enabled && timing.manual[note.id] != nil { kind = .manual }
            let rect = g.noteRect(start: s, end: e, center: center, heightSemitones: blockHeight)
            var ghost: CGRect? = nil
            if abs(center - note.detectedMidi) > 0.05 {
                ghost = g.noteRect(start: s, end: e, center: note.detectedMidi, heightSemitones: blockHeight)
            }
            out.append(PitchEditorNoteItem(id: note.id, rect: rect, ghostRect: ghost, center: center,
                                           detected: note.detectedMidi, target: target, kind: kind,
                                           selected: selected.contains(note.id)))
        }
        return out
    }

    nonisolated static func candidates(_ items: [PitchEditorNoteItem]) -> [(id: Int, rect: CGRect)] {
        items.map { ($0.id, $0.rect) }
    }

    /// 调内音判断：半音阶时按钢琴白键处理（黑键行更暗），看起来更像钢琴卷帘
    nonisolated static func isInKey(_ midi: Int, key: MusicalKey) -> Bool {
        let pc = ((midi % 12) + 12) % 12
        if key.scale == .chromatic { return ![1, 3, 6, 8, 10].contains(pc) }
        return key.contains(pitchClass: pc)
    }

    nonisolated static func isBlackKey(_ midi: Int) -> Bool { [1, 3, 6, 8, 10].contains(((midi % 12) + 12) % 12) }
}

/// 主画布（不含播放头、选框、悬停，那些在单独的覆盖层里，避免频繁重画这里）
struct PitchEditorContentLayer: View, Equatable {
    let state: AppState
    let size: CGSize
    let preview: [Int: Double]
    let dark: Bool

    nonisolated static func == (a: PitchEditorContentLayer, b: PitchEditorContentLayer) -> Bool {
        a.state === b.state && a.size == b.size && a.preview == b.preview && a.dark == b.dark
    }

    var body: some View {
        let g = PitchEditorGeometry(size: size, startTime: state.visibleStart, duration: state.visibleDuration,
                                    lowMidi: state.visibleLowMidi, highMidi: state.visibleHighMidi)
        let analysis = state.analysis
        let curve = state.correctedCurve
        let settings = state.pitchSettings
        let timing = state.timing
        let map = state.timingMap
        let items = PitchEditorLayout.items(state: state, geometry: g, preview: preview)
        let palette = PitchEditorPalette(dark ? .dark : .light)
        return Canvas(opaque: true, rendersAsynchronously: false) { ctx, _ in
            PitchEditorRenderer.drawBackground(ctx, g: g, key: settings.key, palette: palette)
            guard let analysis else { return }
            if timing.showGuide, let guide = timing.guide {
                let offset = 12 * log2(440 / settings.referenceA4)
                let lines = PitchEditorMath.curveSegments(count: guide.cents.count, hopSeconds: guide.step, geometry: g,
                                                           minFrames: 2) { i in
                    let c = guide.cents[i]
                    return (1...15000).contains(c) ? Double(c) / 100 + offset : .nan
                }
                let color = palette.dark ? Color.mint : Color(red: 0, green: 0.5, blue: 0.43)
                ctx.stroke(PitchEditorRenderer.polyline(lines), with: .color(color.opacity(0.75)),
                           style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [4, 3]))
            }
            PitchEditorRenderer.drawNotes(ctx, items: items, palette: palette)
            PitchEditorRenderer.drawCurves(ctx, g: g, track: analysis.track, corrected: curve,
                                           a4: settings.referenceA4, enabled: settings.enabled, palette: palette, map: map)
            PitchEditorRenderer.drawLabels(ctx, items: items, palette: palette)
            if timing.enabled {
                for item in items where item.selected && item.rect.width >= 16 {
                    let rect = item.rect
                    for x in [rect.minX + 2, rect.maxX - 4] {
                        let r = CGRect(x: x, y: rect.minY + 2, width: 2, height: max(3, rect.height - 4))
                        ctx.fill(Path(roundedRect: r, cornerRadius: 1), with: .color(palette.selectedStroke))
                    }
                }
            }
        }
    }
}

enum PitchEditorRenderer {
    /// 背景：调内/调外行、半音线、八度线、时间竖线
    static func drawBackground(_ ctx: GraphicsContext, g: PitchEditorGeometry, key: MusicalKey, palette: PitchEditorPalette) {
        let w = g.size.width
        ctx.fill(Path(CGRect(origin: .zero, size: g.size)), with: .color(palette.background))

        var inRows = Path(), outRows = Path(), tonicRows = Path()
        var rowLines = Path(), octaveLines = Path()
        let showRowLines = g.pixelsPerSemitone >= 5
        for m in g.visibleSemitoneRows {
            let top = g.y(midi: Double(m) + 0.5)
            let bottom = g.y(midi: Double(m) - 0.5)
            let r = CGRect(x: 0, y: top, width: w, height: bottom - top)
            if PitchEditorLayout.isInKey(m, key: key) {
                inRows.addRect(r)
                if key.scale != .chromatic && ((m % 12) + 12) % 12 == key.tonic { tonicRows.addRect(r) }
            } else {
                outRows.addRect(r)
            }
            // 行的下边界：B 和 C 之间是八度线
            if ((m % 12) + 12) % 12 == 0 {
                octaveLines.move(to: CGPoint(x: 0, y: bottom)); octaveLines.addLine(to: CGPoint(x: w, y: bottom))
            } else if showRowLines {
                rowLines.move(to: CGPoint(x: 0, y: bottom)); rowLines.addLine(to: CGPoint(x: w, y: bottom))
            }
        }
        ctx.fill(inRows, with: .color(palette.inKeyRow))
        ctx.fill(outRows, with: .color(palette.outKeyRow))
        ctx.fill(tonicRows, with: .color(palette.tonicRow))
        ctx.stroke(rowLines, with: .color(palette.rowLine), lineWidth: 1)

        // 时间竖线
        let ticks = PitchEditorMath.timeTicks(pixelsPerSecond: g.pixelsPerSecond)
        var minor = Path(), major = Path()
        let h = g.size.height
        if ticks.minor * g.pixelsPerSecond >= 8 {
            for t in PitchEditorMath.tickPositions(start: g.startTime, end: g.endTime, step: ticks.minor) {
                let ratio = t / ticks.major
                if abs(ratio - ratio.rounded()) < 1e-6 { continue }
                let x = (g.x(time: t)).rounded() + 0.5
                minor.move(to: CGPoint(x: x, y: 0)); minor.addLine(to: CGPoint(x: x, y: h))
            }
        }
        for t in PitchEditorMath.tickPositions(start: g.startTime, end: g.endTime, step: ticks.major) {
            let x = (g.x(time: t)).rounded() + 0.5
            major.move(to: CGPoint(x: x, y: 0)); major.addLine(to: CGPoint(x: x, y: h))
        }
        ctx.stroke(minor, with: .color(palette.timeMinor), lineWidth: 1)
        ctx.stroke(major, with: .color(palette.timeMajor), lineWidth: 1)
        ctx.stroke(octaveLines, with: .color(palette.octaveLine), lineWidth: 1)
    }

    static func color(_ kind: PitchEditorNoteItem.Kind, _ p: PitchEditorPalette) -> Color {
        switch kind {
        case .auto: return p.autoNote
        case .manual: return p.manualNote
        case .bypass: return p.bypassNote
        }
    }

    static func roundedPath(_ r: CGRect) -> Path {
        let radius = min(4, r.height / 2, r.width / 2)
        return Path(roundedRect: r, cornerRadius: radius, style: .continuous)
    }

    /// 音块：原位置虚线框 + 连线，然后是音块本体（按类型合并绘制）
    static func drawNotes(_ ctx: GraphicsContext, items: [PitchEditorNoteItem], palette: PitchEditorPalette) {
        guard !items.isEmpty else { return }
        var ghosts: [PitchEditorNoteItem.Kind: Path] = [:]
        var links: [PitchEditorNoteItem.Kind: Path] = [:]
        var dots: [PitchEditorNoteItem.Kind: Path] = [:]
        var fills: [PitchEditorNoteItem.Kind: Path] = [:]
        var selFills: [PitchEditorNoteItem.Kind: Path] = [:]
        var selStroke = Path()

        for it in items {
            if let gr = it.ghostRect, it.kind != .bypass {
                ghosts[it.kind, default: Path()].addPath(roundedPath(gr))
                let x = it.rect.minX + min(7, it.rect.width / 2)
                links[it.kind, default: Path()].move(to: CGPoint(x: x, y: gr.midY))
                links[it.kind, default: Path()].addLine(to: CGPoint(x: x, y: it.rect.midY))
                let d: CGFloat = 3
                dots[it.kind, default: Path()].addEllipse(in: CGRect(x: x - d / 2, y: gr.midY - d / 2, width: d, height: d))
            }
            let path = roundedPath(it.rect)
            if it.selected {
                selFills[it.kind, default: Path()].addPath(path)
                selStroke.addPath(roundedPath(it.rect.insetBy(dx: -0.5, dy: -0.5)))
            } else {
                fills[it.kind, default: Path()].addPath(path)
            }
        }
        for (k, p) in ghosts {
            ctx.stroke(p, with: .color(color(k, palette).opacity(0.42)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
        for (k, p) in links {
            ctx.stroke(p, with: .color(color(k, palette).opacity(0.65)), lineWidth: 1)
        }
        for (k, p) in dots {
            ctx.fill(p, with: .color(color(k, palette).opacity(0.8)))
        }
        for (k, p) in fills {
            let c = color(k, palette)
            ctx.fill(p, with: .color(c.opacity(k == .bypass ? palette.noteFillOpacity * 0.6 : palette.noteFillOpacity)))
            if k == .bypass {
                ctx.stroke(p, with: .color(c.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            } else {
                ctx.stroke(p, with: .color(c.opacity(0.95)), lineWidth: 1)
            }
        }
        for (k, p) in selFills {
            let c = color(k, palette)
            ctx.fill(p, with: .color(c.opacity(palette.selectedFillOpacity)))
            ctx.stroke(p, with: .color(c), lineWidth: 1)
        }
        if !selStroke.isEmpty {
            ctx.stroke(selStroke, with: .color(Color.vocalAccent.opacity(0.35)), lineWidth: 4)
            ctx.stroke(selStroke, with: .color(palette.selectedStroke), lineWidth: 1.5)
        }
    }

    /// 原始曲线（灰、细）和修音后曲线（强调色）
    static func drawCurves(_ ctx: GraphicsContext, g: PitchEditorGeometry, track: PitchTrack, corrected: [Float],
                           a4: Double, enabled: Bool, palette: PitchEditorPalette, map: TimingMap = TimingMap()) {
        let hop = track.frameDuration
        let freqs = track.frequencies
        let original = PitchEditorMath.curveSegments(count: freqs.count, hopSeconds: hop, geometry: g) { i in
            let f = freqs[i]
            return f > 0 ? 69 + 12 * log2(Double(f) / a4) : .nan
        }
        // 缩得很小时线也细一点，免得糊成一片
        let zoomedOut = g.pixelsPerSecond < 40
        ctx.stroke(polyline(original), with: .color(palette.originalCurve),
                   style: StrokeStyle(lineWidth: zoomedOut ? 0.8 : 1, lineCap: .round, lineJoin: .round))
        guard enabled || !map.isIdentity, !corrected.isEmpty else { return }
        let fixed = PitchEditorMath.curveSegments(count: corrected.count, hopSeconds: hop, geometry: g,
                                                  sourceTime: map.source, displayTime: map.target) { Double(corrected[$0]) }
        ctx.stroke(polyline(fixed), with: .color(palette.correctedCurve),
                   style: StrokeStyle(lineWidth: zoomedOut ? 1.1 : 1.6, lineCap: .round, lineJoin: .round))
    }

    static func polyline(_ segments: [[CGPoint]]) -> Path {
        var p = Path()
        for s in segments where s.count >= 2 {
            p.move(to: s[0])
            for q in s.dropFirst() { p.addLine(to: q) }
        }
        return p
    }

    /// 音块里的音名（宽高够时才画）
    static func drawLabels(_ ctx: GraphicsContext, items: [PitchEditorNoteItem], palette: PitchEditorPalette) {
        guard let first = items.first else { return }
        let h = first.rect.height
        guard h >= 9 else { return }
        let fontSize = min(11, max(8.5, h * 0.62))
        var cache: [String: GraphicsContext.ResolvedText] = [:]
        for it in items where it.rect.width >= fontSize * 3.4 {
            let name = PitchMath.noteName(PitchEditorMath.roundedMidi(it.center))
            let key = name + (it.selected ? "*" : "")
            let resolved: GraphicsContext.ResolvedText
            if let r = cache[key] {
                resolved = r
            } else {
                let r = ctx.resolve(Text(name)
                    .font(.system(size: fontSize, weight: it.selected ? .semibold : .medium, design: .rounded))
                    .foregroundColor(it.selected ? palette.noteLabelSelected : palette.noteLabel))
                cache[key] = r
                resolved = r
            }
            let x = it.rect.minX + (it.ghostRect != nil ? min(12, it.rect.width / 2) : 5)
            ctx.draw(resolved, at: CGPoint(x: x, y: it.rect.midY), anchor: .leading)
        }
    }
}
