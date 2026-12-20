import SwiftUI
import VocalDSP

// 【F 负责】底部播放条右侧的表头：输出峰值 L/R、瞬时/短期响度、压缩/齿音/限幅的增益衰减。

struct MetersView: View {
    let state: AppState
    @Environment(\.inspectorPreviewMeters) private var preview
    @State private var ballistics = MeterBallistics()

    var body: some View {
        Group {
            if let preview {
                MetersContent(display: ballistics.update(preview, at: Date()), raw: preview)
            } else {
                TimelineView(.periodic(from: .now, by: 1.0 / 30)) { tl in
                    let m = state.playback.meters()
                    MetersContent(display: ballistics.update(m, at: tl.date), raw: m)
                }
            }
        }
        .frame(height: 36)
    }
}

/// 表的显示弹道：上升立即、下降平滑（约 20 dB/s），峰值保持 1.5 秒后回落
fileprivate final class MeterBallistics {
    struct Display {
        var peakL: Double = -120, peakR: Double = -120
        var holdL: Double = -120, holdR: Double = -120
    }

    private var d = Display()
    private var holdTimeL: Date = .distantPast
    private var holdTimeR: Date = .distantPast
    private var last: Date?
    static let holdSeconds: Double = 1.5
    static let fallDbPerSecond: Double = 20
    static let holdFallDbPerSecond: Double = 30

    func update(_ m: MixMeters, at now: Date) -> Display {
        let dt = last.map { min(max(now.timeIntervalSince($0), 0), 0.5) } ?? 0
        last = now
        d.peakL = step(d.peakL, Double(m.outputPeakLDb), dt)
        d.peakR = step(d.peakR, Double(m.outputPeakRDb), dt)
        (d.holdL, holdTimeL) = hold(d.holdL, holdTimeL, d.peakL, now, dt)
        (d.holdR, holdTimeR) = hold(d.holdR, holdTimeR, d.peakR, now, dt)
        return d
    }

    private func step(_ current: Double, _ input: Double, _ dt: Double) -> Double {
        let x = input.isFinite ? max(input, -120) : -120
        if x >= current { return x }
        return max(x, current - Self.fallDbPerSecond * dt)
    }

    private func hold(_ h: Double, _ t: Date, _ peak: Double, _ now: Date, _ dt: Double) -> (Double, Date) {
        if peak >= h { return (peak, now) }
        if now.timeIntervalSince(t) < Self.holdSeconds { return (h, t) }
        return (max(peak, h - Self.holdFallDbPerSecond * dt), t)
    }
}

/// 表头上的数字（负号统一用“−”，和检查器、频响曲线一致）
enum MeterText {
    /// 刻度：“0”“−6”“−60”
    static func scale(_ db: Double) -> String {
        db == 0 ? "0" : ValueFormat.number(db, decimals: 0)
    }

    /// 峰值保持读数：“−3.2”；没有信号时“—”
    static func peak(_ db: Double) -> String {
        db > -119 && db.isFinite ? ValueFormat.number(db, decimals: 1) : "—"
    }

    /// 响度读数：“−11.6”；太小或还没测到时“—”
    static func lufs(_ v: Float) -> String {
        v > -70 && v.isFinite ? ValueFormat.number(Double(v), decimals: 1) : "—"
    }

    /// 增益衰减小表：“−3.2”；不到 0.05 dB 显示“0.0”
    static func reduction(_ v: Double) -> String {
        v.isFinite && v >= 0.05 ? "−" + String(format: "%.1f", v) : "0.0"
    }
}

private struct MetersContent: View {
    let display: MeterBallistics.Display
    let raw: MixMeters

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                PeakMeterBar(channel: "L", peakDb: display.peakL, holdDb: display.holdL)
                PeakMeterBar(channel: "R", peakDb: display.peakR, holdDb: display.holdR)
                PeakMeterScale()
            }
            .frame(minWidth: 150, idealWidth: 190, maxWidth: 240)
            .help("输出峰值（dBFS）。黄色 = 接近上限，红色 = 快要破音。细线是最近 1.5 秒的最高点。")

            Divider().frame(height: 26)

            VStack(alignment: .trailing, spacing: 2) {
                LoudnessReadout(title: "瞬时", value: raw.momentaryLUFS)
                LoudnessReadout(title: "短期", value: raw.shortTermLUFS)
            }
            .help("响度（LUFS）：瞬时 = 最近 0.4 秒，短期 = 最近 3 秒。流媒体常用 −14 左右。")

            Divider().frame(height: 26)

            HStack(spacing: 8) {
                GRMini(title: "压缩", db: raw.compressorGRDb, color: .orange)
                GRMini(title: "齿音", db: raw.deEsserGRDb, color: Color(red: 0.36, green: 0.62, blue: 0.98))
                GRMini(title: "刺耳", db: raw.harshnessGRDb, color: Color(red: 0.64, green: 0.46, blue: 0.96))
                GRMini(title: "限幅", db: raw.limiterGRDb, color: Color(red: 0.95, green: 0.35, blue: 0.35))
            }
            .help("增益衰减：各处理正在压低多少 dB。")
        }
        .padding(.horizontal, 4)
    }
}

private struct PeakMeterBar: View {
    let channel: String
    let peakDb: Double
    let holdDb: Double

    static let floorDb: Double = -60
    static func norm(_ db: Double) -> CGFloat {
        CGFloat(min(max((db - floorDb) / -floorDb, 0), 1))
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(channel)
                .font(.system(size: 8.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 7)
            Canvas { ctx, size in
                let r = CGRect(origin: .zero, size: size)
                ctx.fill(RoundedRectangle(cornerRadius: 1.5).path(in: r), with: .color(Color.primary.opacity(0.09)))
                let level = Self.norm(peakDb) * size.width
                let y6 = Self.norm(-6) * size.width
                let y1 = Self.norm(-1) * size.width
                let green = Color(red: 0.30, green: 0.78, blue: 0.45)
                let yellow = Color(red: 0.96, green: 0.80, blue: 0.20)
                let red = Color(red: 0.95, green: 0.30, blue: 0.28)
                if level > 0 {
                    ctx.fill(Path(CGRect(x: 0, y: 0, width: min(level, y6), height: size.height)), with: .color(green))
                    if level > y6 {
                        ctx.fill(Path(CGRect(x: y6, y: 0, width: min(level, y1) - y6, height: size.height)), with: .color(yellow))
                    }
                    if level > y1 {
                        ctx.fill(Path(CGRect(x: y1, y: 0, width: level - y1, height: size.height)), with: .color(red))
                    }
                }
                let hx = Self.norm(holdDb) * size.width
                if hx > 1 {
                    let c: Color = holdDb > -1 ? red : (holdDb > -6 ? yellow : green)
                    ctx.fill(Path(CGRect(x: min(hx, size.width) - 2, y: 0, width: 2, height: size.height)), with: .color(c))
                }
            }
            .frame(height: 6)
            Text(MeterText.peak(holdDb))
                .font(.system(size: 8.5).monospacedDigit())
                .foregroundStyle(holdDb > -1 ? Color.red : Color.secondary)
                .lineLimit(1)
                .frame(width: 28, alignment: .trailing)
        }
    }
}

struct PeakMeterScale: View {
    /// 刻度候选（从 0 往下，越靠前越重要）
    static let marks: [Double] = [0, -6, -12, -20, -40, -60]
    static let minSpacing: CGFloat = 16

    /// 按宽度挑出放得下的刻度：从 0 dB 开始，离上一个已画刻度太近的就跳过（-60 是左端点，总是保留）
    static func visibleMarks(width: CGFloat) -> [Double] {
        var out: [Double] = []
        var lastX: CGFloat = .greatestFiniteMagnitude
        for db in marks {
            let x = PeakMeterBar.norm(db) * width
            if db == -60 || lastX - x >= minSpacing {
                if db == -60, let prev = out.last, PeakMeterBar.norm(prev) * width - x < minSpacing { out.removeLast() }
                out.append(db)
                lastX = x
            }
        }
        return out
    }

    var body: some View {
        HStack(spacing: 4) {
            Color.clear.frame(width: 7, height: 1)
            Canvas { ctx, size in
                for db in Self.visibleMarks(width: size.width) {
                    let x = PeakMeterBar.norm(db) * size.width
                    let anchor: UnitPoint = db == -60 ? .topLeading : (db == 0 ? .topTrailing : .top)
                    ctx.draw(Text(MeterText.scale(db)).font(.system(size: 7.5).monospacedDigit()).foregroundColor(.secondary),
                             at: CGPoint(x: x, y: 0), anchor: anchor)
                }
            }
            .frame(height: 9)
            Color.clear.frame(width: 28, height: 1)
        }
    }
}

private struct LoudnessReadout: View {
    let title: String
    let value: Float

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
            Text(MeterText.lufs(value))
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .lineLimit(1)
                .frame(width: 36, alignment: .trailing)
            Text("LUFS")
                .font(.system(size: 8))
                .foregroundStyle(.tertiary)
        }
    }
}

private struct GRMini: View {
    let title: String
    let db: Float
    let color: Color

    var body: some View {
        let v = Double(max(0, db.isFinite ? db : 0))
        VStack(spacing: 2) {
            HStack(spacing: 2) {
                Text(title)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Text(MeterText.reduction(v))
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(v < 0.05 ? .secondary : .primary)
                .fixedSize()
            GeometryReader { g in
                ZStack(alignment: .trailing) {
                    Capsule().fill(Color.primary.opacity(0.09))
                    Capsule().fill(color)
                        .frame(width: g.size.width * CGFloat(min(v / 12, 1)))
                }
            }
            .frame(width: 30, height: 3)
        }
        .frame(width: 34)
    }
}
