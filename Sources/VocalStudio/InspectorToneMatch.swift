import SwiftUI
import VocalCore

// “按录音匹配音色”小节（总负责人新增）：显示这条录音相对预设校准录音的音色差异，并可开关自动修正。

struct ToneMatchSection: View {
    @Bindable var state: AppState

    var body: some View {
        if let tm = state.toneMatch {
            SectionBox(title: "按录音匹配音色", systemImage: "wand.and.stars",
                       isOn: Binding(get: { tm.enabled }, set: { state.setToneMatchEnabled($0) }),
                       help: "预设是按之前那条录音调的。换了麦克风、房间或歌手，同样的 EQ 听起来会不一样。打开后会先测这条录音的音色，再自动修正 EQ，让效果接近预设本来的样子。") {
                ToneMatchCurve(values: tm.compensationDb)
                    .frame(height: 60)
                HintText(Self.summary(tm, eqIsFlat: ToneMatch.isFlat(state.mixSettings.vocal.eq)))
            }
        }
    }

    static func summary(_ tm: ToneMatchState, eqIsFlat: Bool = false) -> String {
        let tail = "（注意：切换开关会把均衡恢复成预设设置，可 ⌘Z 撤销）"
        if eqIsFlat {
            return "现在的均衡是平的（例如“原声自然”），保留录音本来的音色，不做修正。"
        }
        if ToneMatch.isNegligible(tm.compensationDb) {
            return "这条录音和预设的校准录音音色接近，几乎不用修正。" + tail
        }
        func avg(_ lo: Double, _ hi: Double) -> Double {
            let v = zip(ToneMatch.centers, tm.compensationDb).filter { $0.0 >= lo && $0.0 < hi }.map(\.1)
            return v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count)
        }
        let high = avg(4000, 12000), mid = avg(1000, 4000)
        var parts: [String] = []
        if abs(high) >= 0.75 { parts.append(high > 0 ? "这条录音高频偏暗，空气感多补了约 \(String(format: "%.1f", high)) dB" : "这条录音高频偏亮，空气感少加了约 \(String(format: "%.1f", -high)) dB") }
        if abs(mid) >= 0.75 { parts.append(mid > 0 ? "清晰度补了约 \(String(format: "%.1f", mid)) dB" : "中高频收了约 \(String(format: "%.1f", -mid)) dB") }
        let text = parts.isEmpty ? "已按这条录音做了小幅修正" : parts.joined(separator: "，")
        let state = tm.enabled ? "。" : "；现在没打开，用的是预设原本的均衡。"
        return text + state + tail
    }
}

/// 补偿曲线小图：横轴 80 Hz–16 kHz（对数），纵轴 ±6 dB。
/// 左边留一条窄边写 dB 刻度，下面留一条窄边写频率刻度，文字不会互相压住，也不会压在曲线上。
struct ToneMatchCurve: View {
    let values: [Double]

    struct Layout {
        var plot: CGRect
        /// (文字, 位置, 锚点)
        var labels: [(text: String, at: CGPoint, anchor: UnitPoint)]
    }

    static let labelFont: CGFloat = 8.5
    static let gutterLeft: CGFloat = 20
    static let gutterBottom: CGFloat = 12

    static func xPos(_ f: Double, in plot: CGRect) -> CGFloat {
        let lo = log(ToneMatch.centers.first!), hi = log(ToneMatch.centers.last!)
        return plot.minX + CGFloat((log(f) - lo) / (hi - lo)) * plot.width
    }

    static func layout(size: CGSize) -> Layout {
        let plot = CGRect(x: gutterLeft, y: 3, width: max(size.width - gutterLeft - 3, 1),
                          height: max(size.height - 3 - gutterBottom, 1))
        var labels: [(text: String, at: CGPoint, anchor: UnitPoint)] = [
            ("+6", CGPoint(x: gutterLeft - 4, y: plot.minY + 3), .topTrailing),
            ("0", CGPoint(x: gutterLeft - 4, y: plot.midY), .trailing),
            ("−6", CGPoint(x: gutterLeft - 4, y: plot.maxY - 3), .bottomTrailing),
        ]
        for (f, s) in [(100.0, "100"), (1000, "1k"), (10000, "10k")] {
            labels.append((s, CGPoint(x: xPos(f, in: plot), y: plot.maxY + 2), .top))
        }
        // 右下角的单位“Hz”：放得下（不碰到 10k）才画
        let hz = (text: "Hz", at: CGPoint(x: plot.maxX, y: plot.maxY + 2), anchor: UnitPoint.topTrailing)
        let hzFrame = estimatedFrame(hz.text, at: hz.at, anchor: hz.anchor)
        if !labels.contains(where: { estimatedFrame($0.text, at: $0.at, anchor: $0.anchor).insetBy(dx: -2, dy: 0).intersects(hzFrame) }) {
            labels.append(hz)
        }
        return Layout(plot: plot, labels: labels)
    }

    /// 估算一段刻度文字的外框（测试用来检查文字不重叠）
    static func estimatedFrame(_ text: String, at p: CGPoint, anchor: UnitPoint) -> CGRect {
        let w = CGFloat(text.count) * labelFont * 0.62, h = labelFont + 2
        return CGRect(x: p.x - anchor.x * w, y: p.y - anchor.y * h, width: w, height: h)
    }

    var body: some View {
        Canvas { ctx, size in
            let lay = Self.layout(size: size)
            let plot = lay.plot
            let mid = plot.midY
            ctx.fill(Path(roundedRect: plot, cornerRadius: 4), with: .color(Color.primary.opacity(0.035)))
            for f in [100.0, 1000, 10000] {
                let x = Self.xPos(f, in: plot)
                var p = Path(); p.move(to: CGPoint(x: x, y: plot.minY)); p.addLine(to: CGPoint(x: x, y: plot.maxY))
                ctx.stroke(p, with: .color(.primary.opacity(0.08)), lineWidth: 1)
            }
            var zero = Path()
            zero.move(to: CGPoint(x: plot.minX, y: mid)); zero.addLine(to: CGPoint(x: plot.maxX, y: mid))
            ctx.stroke(zero, with: .color(.primary.opacity(0.2)), lineWidth: 1)
            for l in lay.labels {
                ctx.draw(Text(l.text).font(.system(size: Self.labelFont).monospacedDigit()).foregroundStyle(.secondary),
                         at: l.at, anchor: l.anchor)
            }
            guard values.count == ToneMatch.centers.count else { return }
            var path = Path()
            var fill = Path()
            fill.move(to: CGPoint(x: Self.xPos(ToneMatch.centers[0], in: plot), y: mid))
            for (i, f) in ToneMatch.centers.enumerated() {
                let v = values[i].isFinite ? values[i] : 0
                let y = mid - CGFloat(max(-6, min(6, v)) / 6) * (plot.height / 2 - 2)
                let pt = CGPoint(x: Self.xPos(f, in: plot), y: y)
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                fill.addLine(to: pt)
            }
            fill.addLine(to: CGPoint(x: Self.xPos(ToneMatch.centers.last!, in: plot), y: mid))
            fill.closeSubpath()
            ctx.fill(fill, with: .color(Color.vocalAccent.opacity(0.18)))
            ctx.stroke(path, with: .color(Color.vocalAccent), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .accessibilityLabel("音色补偿曲线")
    }
}
