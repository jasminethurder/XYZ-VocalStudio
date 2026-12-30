import Foundation
import CoreGraphics

// 【E 负责】音高编辑器的纯计算部分：坐标换算、缩放、吸附、命中测试、刻度、曲线降采样。
// 这里只依赖 Foundation / CoreGraphics（不依赖 SwiftUI 和其他模块），
// 方便单独用 swiftc 编译做自检（应用 target 不能被测试 target 依赖）。

/// 编辑器画布的坐标系：横轴时间（秒），纵轴 MIDI（上高下低）
struct PitchEditorGeometry: Equatable {
    var size: CGSize
    var startTime: Double
    var duration: Double
    var lowMidi: Double
    var highMidi: Double

    /// 输入不可信（可能来自 0 尺寸的视图、NaN 的可视范围）：这里统一夹成有限值，
    /// 否则后面的 Int(floor(...)) 遇到 NaN/∞ 会让程序崩溃，循环范围过大会卡死。
    init(size: CGSize, startTime: Double, duration: Double, lowMidi: Double, highMidi: Double) {
        func finite(_ v: CGFloat) -> CGFloat { v.isFinite ? min(max(v, 0), 1e6) : 0 }
        self.size = CGSize(width: finite(size.width), height: finite(size.height))
        self.startTime = startTime.isFinite ? min(max(startTime, -1e7), 1e7) : 0
        self.duration = duration.isFinite ? min(max(duration, 1e-6), 1e7) : 10
        let lo = lowMidi.isFinite ? min(max(lowMidi, -1000), 1000) : 48
        let hi = highMidi.isFinite ? min(max(highMidi, -1000), 1000) : lo + 32
        self.lowMidi = lo
        // 最多 400 个半音（远超 88 键），防止行数过多卡住绘制
        self.highMidi = min(max(hi, lo + 1e-6), lo + 400)
    }

    var endTime: Double { startTime + duration }
    var pixelsPerSecond: Double { Double(size.width) / duration }
    var pixelsPerSemitone: Double { Double(size.height) / (highMidi - lowMidi) }

    func x(time t: Double) -> CGFloat { CGFloat((t - startTime) * pixelsPerSecond) }
    func time(x: CGFloat) -> Double { startTime + Double(x) / pixelsPerSecond }
    func y(midi m: Double) -> CGFloat { CGFloat((highMidi - m) * pixelsPerSemitone) }
    func midi(y: CGFloat) -> Double { highMidi - Double(y) / pixelsPerSemitone }

    /// 音块矩形：横向 = 起止时间，纵向以 center 为中心、高 heightSemitones 个半音
    func noteRect(start: Double, end: Double, center: Double, heightSemitones: Double = 0.8) -> CGRect {
        let x0 = x(time: start), x1 = x(time: end)
        let h = CGFloat(heightSemitones * pixelsPerSemitone)
        return CGRect(x: x0, y: y(midi: center) - h / 2, width: max(1, x1 - x0), height: h)
    }

    /// 可见的整数半音行（含部分可见的行）
    var visibleSemitoneRows: ClosedRange<Int> {
        let lo = Int(floor(lowMidi - 0.5))
        let hi = Int(ceil(highMidi + 0.5))
        return lo...max(lo, hi)
    }
}

enum PitchEditorMath {
    // MARK: 范围限制

    static let minDuration: Double = 0.4
    static let minPitchSpan: Double = 6
    static let maxPitchSpan: Double = 72
    static let lowestMidi: Double = 21     // A0
    static let highestMidi: Double = 108   // C8

    /// 时间范围限制在 [0, total] 内（总长很短时允许看到一点空白）。
    /// 输入里的 NaN/∞（比如 0 宽的视图换算出来的）也收拾成有限值：+∞ 起点 = 末尾，NaN/−∞ = 开头，时长 NaN = 全曲。
    static func clampTimeRange(start: Double, duration: Double, total: Double) -> (start: Double, duration: Double) {
        let total = total.isFinite ? max(total, 0) : 0
        let maxDur = max(total, 2)
        let d = duration.isFinite ? min(max(duration, minDuration), maxDur) : (duration == .infinity ? maxDur : min(10, maxDur))
        let maxStart = max(0, total - d)
        let st = start.isFinite ? start : (start == .infinity ? maxStart : 0)
        let s = min(max(st, 0), maxStart)
        return (s, d)
    }

    /// 音高范围限制（NaN/∞ 同样收拾成有限值：跨度 NaN 用 32 个半音，低端 +∞ 贴到最高、NaN 用 48）
    static func clampPitchRange(low: Double, high: Double) -> (low: Double, high: Double) {
        let raw = high - low
        var span = raw.isFinite ? min(max(raw, minPitchSpan), maxPitchSpan) : 32
        span = min(span, highestMidi - lowestMidi)
        var lo: Double
        if low.isFinite { lo = low } else if low == .infinity { lo = highestMidi - span } else if low == -.infinity { lo = lowestMidi } else { lo = 48 }
        if lo < lowestMidi { lo = lowestMidi }
        if lo + span > highestMidi { lo = highestMidi - span }
        return (lo, lo + span)
    }

    /// 以 anchor 为不动点缩放时间轴。factor > 1 表示放大（看得更细，时长变短）
    static func zoomTime(start: Double, duration: Double, anchor: Double, factor: Double, total: Double) -> (start: Double, duration: Double) {
        guard factor > 0, factor.isFinite, duration > 0, duration.isFinite, anchor.isFinite else {
            return clampTimeRange(start: start, duration: duration, total: total)
        }
        let target = duration / factor
        let clamped = min(max(target, minDuration), max(total, 2))
        let realFactor = duration / clamped
        let newStart = anchor - (anchor - start) / realFactor
        return clampTimeRange(start: newStart, duration: clamped, total: total)
    }

    /// 以 anchorMidi 为不动点缩放音高轴。factor > 1 表示放大（每个半音更高）
    static func zoomPitch(low: Double, high: Double, anchorMidi: Double, factor: Double) -> (low: Double, high: Double) {
        let span = high - low
        guard factor > 0, factor.isFinite, span > 0, span.isFinite, anchorMidi.isFinite else {
            return clampPitchRange(low: low, high: high)
        }
        let target = min(max(span / factor, minPitchSpan), maxPitchSpan)
        let ratio = target / span
        let newLow = anchorMidi - (anchorMidi - low) * ratio
        return clampPitchRange(low: newLow, high: newLow + target)
    }

    /// 全曲音高范围（上下各留 padding 个半音，至少 minSpan 个半音）
    static func fitPitchRange(minMidi: Double, maxMidi: Double, padding: Double = 3, minSpan: Double = 14) -> (low: Double, high: Double) {
        guard minMidi.isFinite, maxMidi.isFinite, maxMidi >= minMidi else { return (48, 80) }
        var lo = minMidi - padding
        var hi = maxMidi + padding
        if hi - lo < minSpan {
            let c = (lo + hi) / 2
            lo = c - minSpan / 2
            hi = c + minSpan / 2
        }
        return clampPitchRange(low: lo.rounded(.down), high: hi.rounded(.up))
    }

    /// 播放跟随：播放头超出可视范围右侧 90%（或落在左边外）时翻页，返回新的起点；不需要翻页返回 nil
    static func followPage(playhead t: Double, start: Double, duration: Double, total: Double) -> Double? {
        if t > start + duration * 0.9 || t < start {
            let s = clampTimeRange(start: t - duration * 0.05, duration: duration, total: total).start
            return abs(s - start) > 1e-9 ? s : nil
        }
        return nil
    }

    // MARK: 钢琴键

    /// 白键 m 在纵轴上占的范围（MIDI 坐标，top > bottom）：自己的一行，再加上相邻黑键行的一半
    /// （B|C、E|F 之间没有黑键，直接以行边界相邻）。所有白键首尾相接、不重叠，铺满整个纵轴。
    static func whiteKeyExtent(_ m: Int) -> (top: Double, bottom: Double) {
        func black(_ k: Int) -> Bool { [1, 3, 6, 8, 10].contains(((k % 12) + 12) % 12) }
        let top = black(m + 1) ? Double(m + 1) : Double(m) + 0.5
        let bottom = black(m - 1) ? Double(m - 1) : Double(m) - 0.5
        return (top, bottom)
    }

    /// 浮点 MIDI → 整数音高（界面显示音名用）。NaN 按 60（C4），超出 −1000...1000 的夹住——
    /// 直接 Int(x.rounded()) 遇到 NaN/∞ 会让程序崩溃。
    static func roundedMidi(_ m: Double) -> Int {
        guard !m.isNaN else { return 60 }
        return Int(min(max(m, -1000), 1000).rounded())
    }

    // MARK: 拖动吸附

    /// 拖动音块后锚点音的新目标。
    /// displayedCenter：拖动开始时音块显示的位置；delta：鼠标移动换算成的半音数（向上为正）；
    /// fine = true（按住 ⌥）时自由到 1 音分，否则吸附到最近的半音。
    static func dragTarget(displayedCenter: Double, delta: Double, fine: Bool) -> Double {
        let raw = displayedCenter + delta
        return fine ? (raw * 100).rounded() / 100 : raw.rounded()
    }

    /// 多选整体拖动：锚点音按 dragTarget 吸附，其余音移动同样的量。
    /// - snapped 模式：其余音 = 各自拖动前的目标 + (锚点新目标 − 锚点拖动前目标)
    /// - fine 模式：其余音 = 各自拖动前显示位置 + delta（到 1 音分）
    static func groupDragTargets(anchorID: Int,
                                 startTargets: [Int: Double],
                                 displayedCenters: [Int: Double],
                                 delta: Double, fine: Bool) -> [Int: Double] {
        guard let anchorShown = displayedCenters[anchorID], let anchorTarget = startTargets[anchorID] else { return [:] }
        let anchorNew = dragTarget(displayedCenter: anchorShown, delta: delta, fine: fine)
        var out: [Int: Double] = [:]
        for (id, t) in startTargets {
            if id == anchorID { out[id] = anchorNew; continue }
            if fine {
                let shown = displayedCenters[id] ?? t
                out[id] = ((shown + delta) * 100).rounded() / 100
            } else {
                out[id] = t + (anchorNew - anchorTarget)
            }
        }
        return out
    }

    // MARK: 命中测试

    /// 点中的音。先找真正点在音块里面的（后画的在上面，所以倒序找）；
    /// 都没点中时，再把太扁的音块纵向放宽到 minHeight、太窄的横向放宽到 minWidth，取离点最近的那个——
    /// 这样小音块好点中，但点在大音块里面时不会被旁边放宽了的小音块“抢走”。
    static func hitTest(_ p: CGPoint, candidates: [(id: Int, rect: CGRect)], minHeight: CGFloat = 10, minWidth: CGFloat = 6) -> Int? {
        for c in candidates.reversed() where c.rect.contains(p) { return c.id }
        var best: Int? = nil
        var bestD = CGFloat.infinity
        for c in candidates where expanded(c.rect, minWidth: minWidth, minHeight: minHeight).contains(p) {
            let dx = max(c.rect.minX - p.x, 0, p.x - c.rect.maxX)
            let dy = max(c.rect.minY - p.y, 0, p.y - c.rect.maxY)
            let d = dx * dx + dy * dy
            if d < bestD { bestD = d; best = c.id }
        }
        return best
    }

    /// 与选框相交的音
    static func notesIntersecting(_ rect: CGRect, candidates: [(id: Int, rect: CGRect)]) -> Set<Int> {
        var s = Set<Int>()
        for c in candidates where c.rect.intersects(rect) { s.insert(c.id) }
        return s
    }

    static func expanded(_ r: CGRect, minWidth: CGFloat, minHeight: CGFloat) -> CGRect {
        let dx = max(0, (minWidth - r.width) / 2)
        let dy = max(0, (minHeight - r.height) / 2)
        return r.insetBy(dx: -dx, dy: -dy)
    }

    /// 两点围成的矩形（选框）
    static func rect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    // MARK: 刻度

    /// 时间刻度：主刻度（带文字）间距至少 minLabelSpacing 像素；副刻度把主刻度再细分
    static func timeTicks(pixelsPerSecond: Double, minLabelSpacing: Double = 64) -> (major: Double, minor: Double) {
        let steps: [(Double, Double)] = [
            (0.05, 0.01), (0.1, 0.02), (0.2, 0.05), (0.5, 0.1), (1, 0.2), (2, 0.5),
            (5, 1), (10, 2), (15, 5), (30, 5), (60, 10), (120, 30), (300, 60),
        ]
        for (major, minor) in steps where major * pixelsPerSecond >= minLabelSpacing {
            return (major, minor)
        }
        return (600, 120)
    }

    /// 时间文字：“1:05”，主刻度小于 1 秒时带小数 “1:05.5”
    static func formatTime(_ t: Double, step: Double) -> String {
        guard t.isFinite, abs(t) < 1e9 else { return "--:--" }   // Int(NaN/∞) 会崩溃
        let neg = t < -1e-9
        let a = abs(t)
        let decimals = step >= 1 ? 0 : (step >= 0.1 ? 1 : 2)
        let scale = pow(10, Double(decimals))
        let rounded = (a * scale).rounded() / scale
        let m = Int(rounded / 60)
        let s = rounded - Double(m) * 60
        let secStr: String
        if decimals == 0 {
            secStr = String(format: "%02d", Int(s.rounded()))
        } else {
            secStr = String(format: "%0\(3 + decimals).\(decimals)f", s)
        }
        return (neg ? "−" : "") + "\(m):" + secStr
    }

    /// 在 [start, end] 内、按 step 对齐的所有刻度位置
    static func tickPositions(start: Double, end: Double, step: Double) -> [Double] {
        guard step > 0, end > start else { return [] }
        let first = (start / step).rounded(.up)
        let last = (end / step).rounded(.down)
        guard last >= first, last - first < 5000 else { return [] }
        return stride(from: first, through: last, by: 1).map { $0 * step }
    }

    // MARK: 曲线降采样

    /// 把每帧 MIDI 曲线（.nan / ≤0 视为无声）转成要画的折线段：
    /// 只处理可见帧；每像素超过 1 帧时，按像素分桶，每桶保留最小/最大两个点（保持颤音的形状）。
    /// 无声处断开；相邻两帧跳变超过 maxJump 个半音（多半是八度误判或清辅音）也断开；
    /// 少于 minFrames 帧的碎段不画。返回的点已经是画布坐标。
    static func curveSegments(values: [Float], hopSeconds: Double, geometry g: PitchEditorGeometry,
                              maxJump: Double = 2, minFrames: Int = 3) -> [[CGPoint]] {
        curveSegments(count: values.count, hopSeconds: hopSeconds, geometry: g, maxJump: maxJump, minFrames: minFrames) { Double(values[$0]) }
    }

    /// 同上，按帧取值（返回 .nan 或 ≤0 表示无声）
    static func curveSegments(count n: Int, hopSeconds: Double, geometry g: PitchEditorGeometry,
                              maxJump: Double = 2, minFrames: Int = 3,
                              sourceTime: (Double) -> Double = { $0 }, displayTime: (Double) -> Double = { $0 },
                              value: (Int) -> Double) -> [[CGPoint]] {
        guard n > 0, hopSeconds.isFinite, hopSeconds > 1e-7, g.size.width > 0 else { return [] }
        // 先在浮点里夹到 [-1, n]，再转整数（时间很大/帧很短时直接 Int(...) 会溢出崩溃）
        let fFirst = min(max(floor(sourceTime(g.startTime) / hopSeconds) - 1, -1), Double(n))
        let fLast = min(max(ceil(sourceTime(g.endTime) / hopSeconds) + 1, -1), Double(n))
        let first = max(0, Int(fFirst))
        let last = min(n - 1, Int(fLast))
        guard last >= first else { return [] }
        let framesPerPixel = hopSeconds > 0 ? 1.0 / (hopSeconds * g.pixelsPerSecond) : 1
        var segments: [[CGPoint]] = []
        var current: [CGPoint] = []
        current.reserveCapacity(256)
        var segFrames = 0
        var prev = 0.0

        func flush() {
            if segFrames >= minFrames && current.count >= 1 { segments.append(current) }
            current = []
            segFrames = 0
        }

        if framesPerPixel <= 1.5 {
            var prevVoiced = false
            for i in first...last {
                let v = value(i)
                let voiced = v.isFinite && v > 0
                if voiced {
                    if !prevVoiced || abs(v - prev) > maxJump { flush() }
                    current.append(CGPoint(x: g.x(time: displayTime(Double(i) * hopSeconds)), y: g.y(midi: v)))
                    segFrames += 1
                    prev = v
                }
                prevVoiced = voiced
            }
            flush()
            return segments
        }

        // 分桶：每个整数像素列一个桶，桶内保留最小、最大两个点（按出现先后）
        var bucket = Int.min
        var bMin = 0.0, bMax = 0.0
        var iMin = 0, iMax = 0
        var has = false

        func emit() {
            guard has else { return }
            let x = CGFloat(bucket) + 0.5
            let yMin = g.y(midi: bMin), yMax = g.y(midi: bMax)
            if abs(yMin - yMax) < 0.5 {
                current.append(CGPoint(x: x, y: (yMin + yMax) / 2))
            } else if iMin <= iMax {
                current.append(CGPoint(x: x, y: yMin)); current.append(CGPoint(x: x, y: yMax))
            } else {
                current.append(CGPoint(x: x, y: yMax)); current.append(CGPoint(x: x, y: yMin))
            }
            has = false
        }

        var prevVoiced = false
        for i in first...last {
            let col = Int(min(max(floor(Double(g.x(time: displayTime(Double(i) * hopSeconds)))), -1e9), 1e9))
            if col != bucket { emit(); bucket = col }
            let v = value(i)
            let voiced = v.isFinite && v > 0
            if voiced {
                if !prevVoiced || abs(v - prev) > maxJump { emit(); flush() }   // 新的一段开始：先结束上一段
                segFrames += 1
                prev = v
                let m = v
                if !has {
                    bMin = m; bMax = m; iMin = i; iMax = i; has = true
                } else {
                    if m < bMin { bMin = m; iMin = i }
                    if m > bMax { bMax = m; iMax = i }
                }
            }
            prevVoiced = voiced
        }
        emit()
        flush()
        return segments
    }
}
