import SwiftUI
import VocalDSP

// 【F 负责】频响曲线编辑器的各绘图层：背景网格、实时频谱、各频段/总响应曲线、节点。

// MARK: - 配色（深色/浅色）

struct EQEditorColors {
    let scheme: ColorScheme
    var isDark: Bool { scheme == .dark }

    var plotBackground: Color { isDark ? Color(white: 0.085) : Color(white: 0.985) }
    var plotBorder: Color { isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.10) }
    var gridMinor: Color { isDark ? Color.white.opacity(0.045) : Color.black.opacity(0.05) }
    var gridMajor: Color { isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.10) }
    var zeroLine: Color { isDark ? Color.white.opacity(0.30) : Color.black.opacity(0.28) }
    var axisLabel: Color { isDark ? Color.white.opacity(0.50) : Color.black.opacity(0.50) }
    var regionLabel: Color { isDark ? Color.white.opacity(0.34) : Color.black.opacity(0.36) }
    var regionDivider: Color { isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.07) }
    var spectrumLine: Color { isDark ? Color(red: 0.62, green: 0.72, blue: 0.92) : Color(red: 0.30, green: 0.42, blue: 0.66) }
    var nodeRing: Color { isDark ? Color.black.opacity(0.55) : Color.white }
    var totalCurve: Color { Color.vocalAccent }
    var disabledCurve: Color { isDark ? Color(white: 0.62) : Color(white: 0.50) }
}

// MARK: - 布局

enum EQEditorLayout {
    static let leftAxis: CGFloat = 38
    static let rightPad: CGFloat = 14
    static let topRegion: CGFloat = 22
    static let bottomAxis: CGFloat = 22

    static func plotRect(in size: CGSize) -> CGRect {
        CGRect(x: leftAxis, y: topRegion,
               width: max(10, size.width - leftAxis - rightPad),
               height: max(10, size.height - topRegion - bottomAxis))
    }
}

// MARK: - 背景、网格、刻度

struct EQGridLayer: View, Equatable {
    let geom: EQPlotGeometry
    let colors: EQEditorColors

    static func == (a: EQGridLayer, b: EQGridLayer) -> Bool {
        a.geom == b.geom && a.colors.scheme == b.colors.scheme
    }

    var body: some View {
        Canvas { ctx, _ in
            let r = geom.rect
            let bg = RoundedRectangle(cornerRadius: 8, style: .continuous).path(in: r)
            ctx.fill(bg, with: .color(colors.plotBackground))

            var inner = ctx
            inner.clip(to: bg)

            // 频段区域分隔（很淡）
            for region in EQAxis.regions.dropFirst() {
                let x = geom.x(region.lo)
                var p = Path()
                p.move(to: CGPoint(x: x, y: r.minY - EQEditorLayout.topRegion + 4))
                p.addLine(to: CGPoint(x: x, y: r.minY))
                ctx.stroke(p, with: .color(colors.regionDivider), lineWidth: 1)
            }

            // 竖线
            for f in EQAxis.gridTicks where f > EQAxis.minHz && f < EQAxis.maxHz {
                let x = geom.x(f)
                var p = Path()
                p.move(to: CGPoint(x: x, y: r.minY))
                p.addLine(to: CGPoint(x: x, y: r.maxY))
                let major = EQAxis.majorTicks.contains(f) || EQAxis.labeledTicks.contains(f)
                inner.stroke(p, with: .color(major ? colors.gridMajor : colors.gridMinor), lineWidth: major ? 1 : 0.5)
            }
            // 横线（每 6 dB）
            for db in stride(from: -EQAxis.maxDb, through: EQAxis.maxDb, by: 6) {
                let y = geom.y(db)
                var p = Path()
                p.move(to: CGPoint(x: r.minX, y: y))
                p.addLine(to: CGPoint(x: r.maxX, y: y))
                if db == 0 {
                    inner.stroke(p, with: .color(colors.zeroLine), lineWidth: 1.2)
                } else {
                    inner.stroke(p, with: .color(abs(db) == EQAxis.maxDb ? colors.gridMinor : colors.gridMajor), lineWidth: 0.75)
                }
            }
            ctx.stroke(bg, with: .color(colors.plotBorder), lineWidth: 1)

            // 频率刻度文字
            for f in EQAxis.labeledTicks {
                let x = geom.x(f)
                let anchor: UnitPoint = f >= EQAxis.maxHz ? .topTrailing : .top
                ctx.draw(Text(EQAxis.tickLabel(f) + (f == 20000 ? " Hz" : ""))
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundColor(colors.axisLabel),
                         at: CGPoint(x: f >= EQAxis.maxHz ? x : x, y: r.maxY + 5), anchor: anchor)
            }
            ctx.draw(Text("20").font(.system(size: 10).monospacedDigit()).foregroundColor(colors.axisLabel.opacity(0.8)),
                     at: CGPoint(x: r.minX + 1, y: r.maxY + 5), anchor: .topLeading)

            // dB 刻度文字
            for db in stride(from: -EQAxis.maxDb, through: EQAxis.maxDb, by: 6) {
                let s = db == 0 ? "0" : String(format: "%@%.0f", db > 0 ? "+" : "−", abs(db))
                ctx.draw(Text(s).font(.system(size: 10, weight: db == 0 ? .semibold : .regular).monospacedDigit())
                            .foregroundColor(colors.axisLabel),
                         at: CGPoint(x: r.minX - 7, y: geom.y(db)), anchor: .trailing)
            }
            ctx.draw(Text("dB").font(.system(size: 9)).foregroundColor(colors.axisLabel.opacity(0.8)),
                     at: CGPoint(x: r.minX - 7, y: r.minY - 6), anchor: .bottomTrailing)

            // 频段区域名称（画在图的上方）
            for region in EQAxis.regions {
                let x0 = geom.x(region.lo), x1 = geom.x(region.hi)
                guard x1 - x0 > 30 else { continue }
                ctx.draw(Text(region.name).font(.system(size: 10.5)).foregroundColor(colors.regionLabel),
                         at: CGPoint(x: (x0 + x1) / 2, y: r.minY - 5), anchor: .bottom)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 实时频谱背景

struct EQSpectrumLayer: View {
    let playback: PlaybackEngine
    let sampleRate: Double
    let isPlaying: Bool
    let geom: EQPlotGeometry
    let colors: EQEditorColors
    @State private var smoother = EQSpectrumSmoother()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !isPlaying)) { tl in
            Canvas { ctx, _ in
                let n = max(64, min(480, Int(geom.rect.width / 2.5)))
                let values: [Float]
                if isPlaying || !smoother.hasData || smoother.values.count != n {
                    let raw = playback.vocalSpectrum.spectrum(sampleRate: sampleRate, pointCount: n,
                                                              minHz: EQAxis.minHz, maxHz: EQAxis.maxHz)
                    values = smoother.push(raw, at: tl.date)
                } else {
                    values = smoother.values
                }
                draw(EQSpectrumSmoother.smoothAcrossFrequency(values), in: &ctx, dim: !isPlaying)
            }
        }
        .allowsHitTesting(false)
    }

    private func draw(_ values: [Float], in ctx: inout GraphicsContext, dim: Bool) {
        guard values.count > 1, values.contains(where: { Double($0) > EQAxis.spectrumFloorDb + 1 }) else { return }
        let r = geom.rect
        let freqs = EQResponse.logFrequencies(count: values.count)
        var line = Path()
        for i in 0..<values.count {
            let p = CGPoint(x: geom.x(freqs[i]), y: geom.spectrumY(Double(values[i])))
            if i == 0 { line.move(to: p) } else { line.addLine(to: p) }
        }
        var fill = line
        fill.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        fill.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        fill.closeSubpath()

        var c = ctx
        c.clip(to: RoundedRectangle(cornerRadius: 8, style: .continuous).path(in: r))
        let k: Double = dim ? 0.55 : 1
        c.fill(fill, with: .linearGradient(
            Gradient(colors: [colors.spectrumLine.opacity(0.30 * k), colors.spectrumLine.opacity(0.06 * k)]),
            startPoint: CGPoint(x: 0, y: r.minY + r.height * 0.25), endPoint: CGPoint(x: 0, y: r.maxY)))
        c.stroke(line, with: .color(colors.spectrumLine.opacity(0.55 * k)), lineWidth: 1)
    }
}

// MARK: - 曲线（各频段淡色 + 总响应强调色）

struct EQCurveLayer: View, Equatable {
    let vocal: VocalChainSettings
    let sampleRate: Double
    let geom: EQPlotGeometry
    let colors: EQEditorColors
    let highlightedBand: UUID?

    static func == (a: EQCurveLayer, b: EQCurveLayer) -> Bool {
        a.vocal.eq == b.vocal.eq && a.vocal.highPassEnabled == b.vocal.highPassEnabled
            && a.vocal.highPassHz == b.vocal.highPassHz && a.sampleRate == b.sampleRate
            && a.geom == b.geom && a.colors.scheme == b.colors.scheme && a.highlightedBand == b.highlightedBand
    }

    var body: some View {
        Canvas { ctx, _ in
            let r = geom.rect
            var c = ctx
            c.clip(to: RoundedRectangle(cornerRadius: 8, style: .continuous).path(in: r.insetBy(dx: 0.5, dy: 0.5)))
            let n = max(120, min(900, Int(r.width / 2)))
            let freqs = EQResponse.logFrequencies(count: n)
            let xs = freqs.map { geom.x($0) }
            let zeroY = geom.y(0)
            let eqOn = vocal.eq.enabled

            // 低切单独一条淡线（EQ 关掉或没有生效的频段时它就是总曲线，不重复画）
            let anyBandActive = eqOn && vocal.eq.bands.contains { $0.enabled && ($0.isCutType || abs($0.gainDb) > 0.05) }
            if vocal.highPassEnabled && anyBandActive {
                let hp = EQResponse.lowCutDb(frequency: vocal.highPassHz, at: freqs, sampleRate: sampleRate)
                let path = curvePath(xs: xs, dbs: hp)
                var area = path
                area.addLine(to: CGPoint(x: xs.last ?? r.maxX, y: zeroY))
                area.addLine(to: CGPoint(x: xs.first ?? r.minX, y: zeroY))
                area.closeSubpath()
                c.fill(area, with: .color(EQPalette.lowCut.opacity(0.08)))
                c.stroke(path, with: .color(EQPalette.lowCut.opacity(0.55)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }

            // 各频段
            if eqOn {
                for (i, band) in vocal.eq.bands.enumerated() where band.enabled {
                    let dbs = band.responseDb(at: freqs, sampleRate: sampleRate)
                    guard dbs.contains(where: { abs($0) > 0.05 }) else { continue }
                    let color = EQPalette.color(i)
                    let hl = band.id == highlightedBand
                    let path = curvePath(xs: xs, dbs: dbs)
                    var area = path
                    area.addLine(to: CGPoint(x: xs.last ?? r.maxX, y: zeroY))
                    area.addLine(to: CGPoint(x: xs.first ?? r.minX, y: zeroY))
                    area.closeSubpath()
                    let fillOpacity = band.isCutType ? 0.07 : 0.13
                    c.fill(area, with: .color(color.opacity(hl ? fillOpacity * 1.9 : fillOpacity)))
                    c.stroke(path, with: .color(color.opacity(hl ? 0.95 : 0.6)), lineWidth: hl ? 1.6 : 1.1)
                }
            }

            // 总响应
            let total = EQResponse.totalDb(vocal: vocal, at: freqs, sampleRate: sampleRate)
            let totalPath = curvePath(xs: xs, dbs: total)
            let tc = eqOn ? colors.totalCurve : colors.disabledCurve
            c.stroke(totalPath, with: .color(tc.opacity(colors.isDark ? 0.22 : 0.16)),
                     style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
            c.stroke(totalPath, with: .color(tc), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
        }
        .allowsHitTesting(false)
    }

    private func curvePath(xs: [CGFloat], dbs: [Double]) -> Path {
        var p = Path()
        let bottom = geom.rect.maxY + 40
        for i in 0..<min(xs.count, dbs.count) {
            let db = dbs[i].isFinite ? dbs[i] : -200
            let y = min(geom.y(db), bottom)
            let pt = CGPoint(x: xs[i], y: y)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        return p
    }
}

// MARK: - 节点

enum EQNodeID: Hashable {
    case band(UUID)
    case lowCut
}

struct EQNode: Identifiable, Equatable {
    var id: EQNodeID
    var index: Int            // 频段序号（低切为 -1）
    var point: CGPoint
    var enabled: Bool
    var label: String
    var frequency: Double
    var gainDb: Double
    var q: Double
    var kind: EQBandKind?     // 低切节点为 nil
    var slope: Int

    var color: Color { index >= 0 ? EQPalette.color(index) : EQPalette.lowCut }

    /// 悬停提示的文字：频段名 频率 增益 Q
    var tooltip: String {
        guard let kind else { return "低切 · \(EQFormat.hz(frequency)) · 24 dB/倍频程" + (enabled ? "" : " · 已关闭") }
        var parts = ["\(index + 1) \(label)", EQFormat.hz(frequency)]
        if kind == .lowCut || kind == .highCut {
            parts.append("\(kind.displayName) \(slope) dB/倍频程")
        } else {
            parts.append(EQFormat.db(gainDb))
        }
        parts.append(EQFormat.q(q))
        if !enabled { parts.append("已关闭") }
        return parts.joined(separator: " · ")
    }

    static func nodes(for vocal: VocalChainSettings, geom: EQPlotGeometry) -> [EQNode] {
        var out: [EQNode] = []
        out.append(EQNode(id: .lowCut, index: -1,
                          point: CGPoint(x: geom.x(vocal.highPassHz), y: geom.y(0)),
                          enabled: vocal.highPassEnabled, label: "低切", frequency: vocal.highPassHz,
                          gainDb: 0, q: 0.707, kind: nil, slope: 24))
        for (i, b) in vocal.eq.bands.enumerated() {
            out.append(EQNode(id: .band(b.id), index: i,
                              point: CGPoint(x: geom.x(b.frequency), y: geom.y(min(max(b.nodeGainDb, -EQAxis.maxDb), EQAxis.maxDb))),
                              enabled: b.enabled, label: b.inspectorLabel, frequency: b.frequency,
                              gainDb: b.gainDb, q: b.q, kind: b.kind, slope: b.slopeDbPerOct))
        }
        return out
    }
}

struct EQNodeLayer: View, Equatable {
    let nodes: [EQNode]
    let eqEnabled: Bool
    let hovered: EQNodeID?
    let selected: EQNodeID?
    let dragging: EQNodeID?
    let colors: EQEditorColors

    static func == (a: EQNodeLayer, b: EQNodeLayer) -> Bool {
        a.nodes == b.nodes && a.eqEnabled == b.eqEnabled && a.hovered == b.hovered && a.selected == b.selected
            && a.dragging == b.dragging && a.colors.scheme == b.colors.scheme
    }

    var body: some View {
        Canvas { ctx, _ in
            // 先画未选中的，再画选中/悬停的（在最上层）
            let ordered = nodes.sorted { rank($0) < rank($1) }
            for node in ordered { draw(node, in: &ctx) }
        }
        .allowsHitTesting(false)
    }

    private func rank(_ n: EQNode) -> Int {
        if n.id == dragging { return 4 }
        if n.id == selected { return 3 }
        if n.id == hovered { return 2 }
        return n.enabled ? 1 : 0
    }

    private func draw(_ node: EQNode, in ctx: inout GraphicsContext) {
        let active = node.id == hovered || node.id == dragging
        let isSelected = node.id == selected
        let dimmed = !eqEnabled && node.kind != nil
        let base = node.color
        let color = dimmed ? colors.disabledCurve : base
        let r: CGFloat = (node.kind == nil ? 6 : 8) + (active ? 1.5 : 0)
        let p = node.point

        if isSelected || active {
            let halo = Path(ellipseIn: CGRect(x: p.x - r - 5, y: p.y - r - 5, width: (r + 5) * 2, height: (r + 5) * 2))
            ctx.fill(halo, with: .color(color.opacity(isSelected ? 0.22 : 0.14)))
            if isSelected {
                ctx.stroke(halo, with: .color(color.opacity(0.65)), lineWidth: 1)
            }
        }

        let shape: Path
        if node.kind == nil {
            // 低切：菱形
            var d = Path()
            d.move(to: CGPoint(x: p.x, y: p.y - r - 1))
            d.addLine(to: CGPoint(x: p.x + r + 1, y: p.y))
            d.addLine(to: CGPoint(x: p.x, y: p.y + r + 1))
            d.addLine(to: CGPoint(x: p.x - r - 1, y: p.y))
            d.closeSubpath()
            shape = d
        } else {
            shape = Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
        }

        if node.enabled && !dimmed {
            ctx.stroke(shape, with: .color(colors.nodeRing), lineWidth: 3)
            ctx.fill(shape, with: .color(color))
        } else {
            ctx.fill(shape, with: .color(colors.plotBackground.opacity(0.9)))
            ctx.stroke(shape, with: .color(color.opacity(0.85)), style: StrokeStyle(lineWidth: 1.5, dash: node.enabled ? [] : [2.5, 2]))
        }

        if node.kind != nil {
            let txtColor: Color = (node.enabled && !dimmed) ? .white : color
            ctx.draw(Text("\(node.index + 1)").font(.system(size: 10, weight: .bold, design: .rounded)).foregroundColor(txtColor),
                     at: CGPoint(x: p.x, y: p.y + 0.5), anchor: .center)
        }
    }
}
