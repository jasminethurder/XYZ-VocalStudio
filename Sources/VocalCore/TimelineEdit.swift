import Foundation

// 时间轴剪辑（像剪视频一样拆分、删除片段）。非破坏：工程里只存“保留哪些片段”（Project.clips，原始录音里的时间），
// 原始人声/伴奏、音符分析、修音曲线、逐音修改都还是按原始录音的时间存，不用跟着改，所以永远对齐；
// 删掉的片段随时可以恢复。没有 clips（旧工程）= 整段。
//
// 成品 = 各段按时间顺序接起来：
// - 相邻（中间没删东西）的片段合成一个连续段，接缝处原样衔接，听不出拆分过。
// - 中间删掉了东西的接缝：做 20 ms 的等功率交叉淡化，以接缝为中心，前一段多读接缝后面 10 ms、后一段多读接缝前面 10 ms
//   （原始录音里本来就有这些样本），所以成品长度正好 = 各片段长度之和，不会咔哒。
// - 成品开头、结尾的淡入淡出和以前一样由 MixRenderer（edgeFadeFrames）负责。
// 试听（PlaybackEngine）和导出用同一套段落数据和同一个交叉淡化函数，结果一致。

/// 剪辑里保留的一个片段：原始录音里的一段时间（秒，start < end）
public struct TimelineClip: Codable, Equatable, Hashable, Sendable {
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    public var duration: Double { max(0, end - start) }
    public func contains(_ t: Double) -> Bool { t >= start && t < end }
}

/// 一个连续段（相邻片段合并后），以样本为单位。joinIn / joinOut：与上一段 / 下一段接缝的交叉淡化半长（样本，没有接缝为 0）。
public struct TimelineSegment: Equatable, Sendable {
    public var start: Int
    public var end: Int
    public var joinIn: Int
    public var joinOut: Int
    /// 这一段在成品里的起点（样本）
    public var outputStart: Int

    public init(start: Int, end: Int, joinIn: Int = 0, joinOut: Int = 0, outputStart: Int = 0) {
        self.start = start
        self.end = end
        self.joinIn = joinIn
        self.joinOut = joinOut
        self.outputStart = outputStart
    }

    public var length: Int { end - start }
}

public enum TimelineEdit {
    /// 片段最短 0.1 秒（拆分、拖边时保证）
    public static let minClipSeconds = 0.1
    /// 删掉中间一段后，接缝处的交叉淡化长度（秒）
    public static let joinCrossfadeSeconds = 0.02
    /// 判断“同一个时间点”的容差（秒）
    static let epsilon = 1e-6

    // MARK: 片段整理

    /// 整理片段：去掉 NaN/∞、夹到 [0, duration]、按开始时间排序、重叠的部分截掉、去掉几乎为 0 长的。
    /// 结果为空，或者正好是一个覆盖整段的片段时返回 nil（= 没有剪辑，旧工程也是 nil）。
    public static func normalized(_ clips: [TimelineClip]?, duration: Double) -> [TimelineClip]? {
        guard let clips, duration.isFinite, duration > 0 else { return nil }
        var list: [TimelineClip] = []
        for c in clips where c.start.isFinite && c.end.isFinite {
            let s = min(max(c.start, 0), duration)
            let e = min(max(c.end, 0), duration)
            if e - s > 0.001 { list.append(TimelineClip(start: s, end: e)) }
        }
        list.sort { $0.start < $1.start }
        var out: [TimelineClip] = []
        for c in list {
            var c = c
            if let last = out.last, c.start < last.end {
                c.start = last.end
                if c.end - c.start <= 0.001 { continue }
            }
            out.append(c)
        }
        if out.isEmpty { return nil }
        if out.count == 1, out[0].start <= epsilon, out[0].end >= duration - epsilon { return nil }
        return out
    }

    /// 当前片段列表（没有剪辑时 = 一个整段）
    public static func clips(_ clips: [TimelineClip]?, duration: Double) -> [TimelineClip] {
        normalized(clips, duration: duration) ?? (duration > 0 ? [TimelineClip(start: 0, end: duration)] : [])
    }

    /// 保留下来的总时长（秒）
    public static func keptDuration(_ clips: [TimelineClip]?, duration: Double) -> Double {
        self.clips(clips, duration: duration).reduce(0) { $0 + $1.duration }
    }

    /// 是否删掉了东西（片段之间有空隙或首尾被裁掉）。只拆分、没删任何东西时为 false
    public static func removesAudio(_ clips: [TimelineClip]?, duration: Double) -> Bool {
        let gaps = self.gaps(clips, duration: duration)
        return !gaps.isEmpty
    }

    /// 删掉的部分（片段之间的空隙、开头和结尾裁掉的部分），按时间排序
    public static func gaps(_ clips: [TimelineClip]?, duration: Double) -> [TimelineClip] {
        guard let list = normalized(clips, duration: duration) else { return [] }
        var out: [TimelineClip] = []
        var t = 0.0
        for c in list {
            if c.start - t > epsilon { out.append(TimelineClip(start: t, end: c.start)) }
            t = max(t, c.end)
        }
        if duration - t > epsilon { out.append(TimelineClip(start: t, end: duration)) }
        return out
    }

    /// 原始时间 t 在成品里的时间（t 在删掉的部分里时，取它后面第一个保留片段的开头）
    public static func outputTime(_ t: Double, clips: [TimelineClip]?, duration: Double) -> Double {
        var acc = 0.0
        for c in self.clips(clips, duration: duration) {
            if t < c.start { return acc }
            if t < c.end { return acc + (t - c.start) }
            acc += c.duration
        }
        return acc
    }

    /// 片段编号（t 落在哪个片段里，nil = 删掉的部分）
    public static func clipIndex(at t: Double, clips: [TimelineClip]?, duration: Double) -> Int? {
        self.clips(clips, duration: duration).firstIndex { $0.contains(t) }
    }

    // MARK: 编辑操作（纯函数：返回新的片段列表；做不了时返回 nil）

    /// 在 t 处把所在片段一分为二（两边都至少 minClipSeconds）
    public static func splitting(_ clips: [TimelineClip]?, at t: Double, duration: Double) -> [TimelineClip]? {
        guard t.isFinite else { return nil }
        var list = self.clips(clips, duration: duration)
        guard let i = list.firstIndex(where: { $0.contains(t) }) else { return nil }
        let c = list[i]
        guard t - c.start >= minClipSeconds - epsilon, c.end - t >= minClipSeconds - epsilon else { return nil }
        list[i] = TimelineClip(start: c.start, end: t)
        list.insert(TimelineClip(start: t, end: c.end), at: i + 1)
        return list
    }

    /// 能不能在 t 处拆分
    public static func canSplit(_ clips: [TimelineClip]?, at t: Double, duration: Double) -> Bool {
        splitting(clips, at: t, duration: duration) != nil
    }

    /// 删掉这些片段（至少要留一个）
    public static func deleting(_ clips: [TimelineClip]?, indices: Set<Int>, duration: Double) -> [TimelineClip]? {
        let list = self.clips(clips, duration: duration)
        let remaining = list.enumerated().filter { !indices.contains($0.offset) }.map(\.element)
        guard !remaining.isEmpty, remaining.count < list.count else { return nil }
        return remaining
    }

    /// 只保留这些片段
    public static func keepingOnly(_ clips: [TimelineClip]?, indices: Set<Int>, duration: Double) -> [TimelineClip]? {
        let list = self.clips(clips, duration: duration)
        let kept = list.enumerated().filter { indices.contains($0.offset) }.map(\.element)
        guard !kept.isEmpty, kept.count < list.count else { return nil }
        return kept
    }

    /// 恢复 t 所在的那段删掉的部分（变回一个保留片段，与两边无缝衔接）
    public static func restoringGap(_ clips: [TimelineClip]?, at t: Double, duration: Double) -> [TimelineClip]? {
        guard let gap = gaps(clips, duration: duration).first(where: { t >= $0.start && t <= $0.end }) else { return nil }
        var list = self.clips(clips, duration: duration)
        list.append(gap)
        list.sort { $0.start < $1.start }
        return list
    }

    /// 改一个片段的开头/结尾（拖动片段边缘）。夹在相邻片段之间、不超出录音，片段至少 minClipSeconds
    public static func settingBounds(_ clips: [TimelineClip]?, index: Int, start: Double? = nil, end: Double? = nil,
                                     duration: Double) -> [TimelineClip]? {
        var list = self.clips(clips, duration: duration)
        guard list.indices.contains(index) else { return nil }
        let lo = index > 0 ? list[index - 1].end : 0
        let hi = index + 1 < list.count ? list[index + 1].start : duration
        var c = list[index]
        let minLen = min(minClipSeconds, c.duration)
        if let s = start, s.isFinite { c.start = min(max(s, lo), c.end - minLen) }
        if let e = end, e.isFinite { c.end = max(min(e, hi), c.start + minLen) }
        list[index] = c
        return list
    }

    // MARK: 样本层面（试听和导出共用）

    /// 把片段换成连续段（样本）：相邻的合并，算出接缝交叉淡化的半长和每段在成品里的起点。没有剪辑 = [0, frameCount)
    public static func segments(_ clips: [TimelineClip]?, sampleRate: Double, frameCount: Int) -> [TimelineSegment] {
        guard frameCount > 0 else { return [] }
        let duration = sampleRate > 0 ? Double(frameCount) / sampleRate : 0
        guard sampleRate > 0, let list = normalized(clips, duration: duration) else {
            return [TimelineSegment(start: 0, end: frameCount)]
        }
        var segs: [TimelineSegment] = []
        for c in list {
            let s = min(max(Int((c.start * sampleRate).rounded()), 0), frameCount)
            let e = min(max(Int((c.end * sampleRate).rounded()), 0), frameCount)
            guard e > s else { continue }
            if let last = segs.last, s <= last.end {
                segs[segs.count - 1].end = max(last.end, e)
            } else {
                segs.append(TimelineSegment(start: s, end: e))
            }
        }
        if segs.isEmpty { return [TimelineSegment(start: 0, end: frameCount)] }
        let half = max(1, Int((joinCrossfadeSeconds * sampleRate / 2).rounded()))
        var out = 0
        for i in segs.indices {
            segs[i].outputStart = out
            out += segs[i].length
            if i + 1 < segs.count {
                // 两段都要够长：一段两头都有接缝时，两边的半长加起来不超过这段的长度
                let h = min(half, segs[i].length / 2, segs[i + 1].length / 2)
                segs[i].joinOut = h
                segs[i + 1].joinIn = h
            }
        }
        return segs
    }

    /// 成品长度（样本）
    public static func outputLength(_ segments: [TimelineSegment]) -> Int {
        segments.reduce(0) { $0 + $1.length }
    }

    /// 是否就是整段原样（不用拼接）
    public static func isIdentity(_ segments: [TimelineSegment], frameCount: Int) -> Bool {
        segments.count == 1 && segments[0].start == 0 && segments[0].end == frameCount
    }

    /// 接缝交叉淡化第 k 个样本（0..<length）的增益：前一段淡出、后一段淡入（等功率）
    @inline(__always) public static func crossfadeGains(_ k: Int, length: Int) -> (out: Float, in: Float) {
        let u = (Double(k) + 0.5) / Double(max(length, 1))
        let a = u * Double.pi / 2
        return (Float(cos(a)), Float(sin(a)))
    }

    /// 按段落把一条声道接成成品（长度 = outputLength）。整段原样时直接返回原数组
    public static func flatten(_ x: [Float], segments: [TimelineSegment]) -> [Float] {
        guard !segments.isEmpty else { return [] }
        if isIdentity(segments, frameCount: x.count) { return x }
        let total = outputLength(segments)
        var out = [Float](repeating: 0, count: total)
        let n = x.count
        x.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                @inline(__always) func at(_ i: Int) -> Float { i >= 0 && i < n ? src[i] : 0 }
                for (i, seg) in segments.enumerated() {
                    // 中间部分原样拷贝
                    let a = seg.start + seg.joinIn, b = seg.end - seg.joinOut
                    var o = seg.outputStart + seg.joinIn
                    if b > a {
                        for p in a..<b { dst[o] = at(p); o += 1 }
                    }
                    // 与下一段的接缝：以接缝为中心交叉淡化
                    if seg.joinOut > 0, i + 1 < segments.count {
                        let next = segments[i + 1]
                        let h = seg.joinOut, len = 2 * h
                        let base = seg.outputStart + seg.length - h
                        for k in 0..<len {
                            let g = crossfadeGains(k, length: len)
                            dst[base + k] = g.out * at(seg.end - h + k) + g.in * at(next.start - h + k)
                        }
                    }
                }
            }
        }
        return out
    }

    /// 多声道
    public static func flatten(_ audio: AudioData, segments: [TimelineSegment]) -> AudioData {
        AudioData(channels: audio.channels.map { flatten($0, segments: segments) }, sampleRate: audio.sampleRate)
    }

    /// 导出、测响度用：人声（单声道）和伴奏按剪辑接成成品的输入
    public static func apply(vocal: [Float], backing: AudioData?, clips: [TimelineClip]?, sampleRate: Double)
        -> (vocal: [Float], backing: AudioData?) {
        let segs = segments(clips, sampleRate: sampleRate, frameCount: vocal.count)
        if isIdentity(segs, frameCount: vocal.count) { return (vocal, backing) }
        return (flatten(vocal, segments: segs), backing.map { flatten($0, segments: segs) })
    }

    /// 首尾各 edgeFadeFrames 淡入淡出（导出修音干声时，剪过的开头/结尾可能正好在唱的中间，避免“咔”一声）
    public static func fadeEdges(_ x: inout [Float]) {
        MixRenderer.applyEdgeFades(&x, total: x.count)
    }

    // MARK: 时间文字（命令行参数）

    /// 解析“10-60,1:20-2:30.5”这样的保留范围（秒或 分:秒）。格式不对返回 nil
    public static func parseRanges(_ text: String) -> [TimelineClip]? {
        var out: [TimelineClip] = []
        for part in text.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == " " }) {
            let p = part.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard p.count == 2, let a = parseTime(String(p[0])), let b = parseTime(String(p[1])), b > a else { return nil }
            out.append(TimelineClip(start: a, end: b))
        }
        return out.isEmpty ? nil : out
    }

    /// “75”“75.5”“1:15”“1:15.5” → 秒
    public static func parseTime(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        let parts = t.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 3 else { return nil }
        var total = 0.0
        for (i, p) in parts.enumerated() {
            guard let v = Double(p), v.isFinite, v >= 0 else { return nil }
            if i < parts.count - 1, v != v.rounded() { return nil }
            total = total * 60 + v
        }
        return total
    }
}
