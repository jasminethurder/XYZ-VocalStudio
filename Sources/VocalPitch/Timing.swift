import Foundation

/// 一段参考人声只需分析一次。工程内保存音符边界和 20 ms 一点的轮廓，不依赖原音频的位置。
public struct TimingGuide: Codable, Equatable, Sendable {
    public struct Event: Codable, Equatable, Sendable {
        public let start: Double
        public let end: Double
        public let midi: Double
    }
    public var name: String
    public var events: [Event]
    public var cents: [Int]
    public var step: Double

    public init(name: String, analysis: VocalAnalysis) {
        self.name = name
        let track = analysis.track
        let hop = track.frameDuration
        let stride = hop.isFinite && hop > 0.0001 ? max(1, Int((0.020 / hop).rounded())) : 1
        step = hop * Double(stride)
        events = analysis.notes.compactMap { note in
            let start = track.time(ofFrame: note.startFrame), end = track.time(ofFrame: note.endFrame)
            guard start.isFinite, end.isFinite, start >= 0, end > start, note.detectedMidi.isFinite else { return nil }
            return Event(start: start, end: end, midi: note.detectedMidi)
        }
        cents = Swift.stride(from: 0, to: track.frameCount, by: stride).map { i in
            guard let pitch = track.midi(atFrame: i), (1...126).contains(pitch) else { return 0 }
            return Int((pitch * 100).rounded())
        }
    }

    public func transposed(by semitones: Int) -> TimingGuide {
        guard semitones != 0 else { return self }
        var result = self
        let shift = min(24, max(-24, semitones))
        result.events = events.map { Event(start: $0.start, end: $0.end, midi: $0.midi + Double(shift)) }
        result.cents = cents.map { $0 > 0 && $0 < 15000 ? $0 + shift * 100 : 0 }
        return result
    }

    public var valid: Bool {
        guard !events.isEmpty, (0.001...0.2).contains(step), events.count < 100_000, cents.count < 2_000_000 else { return false }
        var previous = -1.0
        for e in events {
            guard e.start >= previous, e.start >= 0, e.end > e.start, e.end <= 86400, (0...150).contains(e.midi) else { return false }
            previous = e.start
        }
        return true
    }
}

public struct TimingEdit: Codable, Equatable, Sendable {
    /// 绝对目标（秒）。改变自动强度不会移动手动设定的目标。
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }
}

public struct TimingSettings: Codable, Equatable, Sendable {
    public var enabled = true
    public var strength = 0.6
    public var guide: TimingGuide?
    public var matches: [Int: Int] = [:]
    public var manual: [Int: TimingEdit] = [:]
    public var showGuide = true

    public init() {}

    public func sanitized() -> Self {
        var result = self
        result.strength = strength.isFinite ? max(0, min(1, strength)) : 0.6
        if guide?.valid != true { result.guide = nil; result.matches = [:] }
        result.manual = manual.filter { _, e in e.start >= 0 && e.end > e.start && e.end <= 86400 }
        return result
    }

    public mutating func align(_ analysis: VocalAnalysis, to guide: TimingGuide) {
        self.guide = guide
        matches = TimingMatcher.match(analysis, guide)
        enabled = true
        showGuide = true
    }
}

/// 在共同伴奏的时间轴上找有序的一对一匹配。允许缺唱、额外的装饰音和高低八度差异。
/// 只生成附近的候选对，按参考下标的前缀最大值回溯最优路径，避免长曲的二维矩阵。
enum TimingMatcher {
    private struct Pair {
        var note: Int
        var reference: Int
        var score: Double
        var previous: Int
    }

    static func match(_ analysis: VocalAnalysis, _ guide: TimingGuide) -> [Int: Int] {
        let refs = guide.events
        let hop = analysis.track.frameDuration
        guard guide.valid, hop.isFinite, hop > 0 else { return [:] }
        func distance(_ a: Double, _ b: Double) -> Double {
            abs((a - b).remainder(dividingBy: 12))
        }
        // 先由整条旋律投票估计耳机、录音起点等产生的整体偏移。短句证据不足时保持零偏移。
        var histogram = [Double](repeating: 0, count: 121)
        var left = 0
        for n in analysis.notes where n.detectedMidi.isFinite {
            let start = Double(n.startFrame) * hop
            guard start.isFinite else { continue }
            while left < refs.count && refs[left].start < start - 1.2 { left += 1 }
            for j in left..<min(left + 64, refs.count) {
                let delta = refs[j].start - start
                if delta > 1.2 { break }
                let d = distance(n.detectedMidi, refs[j].midi)
                guard d < 1.1, abs(delta) <= 1.2 else { continue }
                let bin = 60 + Int((delta / 0.020).rounded())
                for k in max(0, bin - 3)...min(120, bin + 3) {
                    histogram[k] += (1 - d * 0.6) * (1 - Double(abs(k - bin)) * 0.22)
                }
            }
        }
        var bias = 0.0
        if let peak = histogram.indices.max(by: { histogram[$0] < histogram[$1] }),
           histogram[peak] >= 3.2, histogram[peak] > histogram[60] * 1.2 {
            bias = Double(peak - 60) * 0.020
        }

        var path = [Pair(note: -1, reference: -1, score: 0, previous: 0)]
        var tree = [Int](repeating: 0, count: refs.count + 1)
        func best(before index: Int) -> Int {
            var i = index, winner = 0
            while i > 0 {
                if path[tree[i]].score > path[winner].score { winner = tree[i] }
                i -= i & -i
            }
            return winner
        }
        left = 0
        for n in analysis.notes {
            let start = Double(n.startFrame) * hop
            let duration = Double(n.endFrame) * hop - start
            guard duration >= 0.045, duration.isFinite, n.detectedMidi.isFinite else { continue }
            while left < refs.count && refs[left].start < start + bias - 0.55 { left += 1 }
            let first = path.count
            for j in left..<min(left + 48, refs.count) {
                let r = refs[j]
                let delta = r.start - start - bias
                if delta > 0.55 { break }
                let pitch = distance(r.midi, n.detectedMidi)
                let ratio = abs(log2((r.end - r.start) / duration))
                guard pitch < 2.2, ratio < 2.0, abs(delta) < 0.55 else { continue }
                let score = 2.4 - abs(delta) * 3.2 - pitch * 0.78 - ratio * 0.48
                guard score > 0.55 else { continue }
                let p = best(before: j)
                path.append(Pair(note: n.id, reference: j, score: path[p].score + score, previous: p))
            }
            // 同一音符的候选全部生成后才更新，禁止同一音符被使用两次。
            for k in first..<path.count {
                var i = path[k].reference + 1
                while i < tree.count {
                    if path[k].score > path[tree[i]].score { tree[i] = k }
                    i += i & -i
                }
            }
        }
        var i = best(before: refs.count)
        var matches = [Int: Int]()
        while i != 0 {
            matches[path[i].note] = path[i].reference
            i = path[i].previous
        }
        return matches
    }
}

/// 同一条单调时间映射用于音块位置、曲线和实际音频。首尾锁定，任何移动都不会改变伴奏长度。
public struct TimingMap: Sendable {
    public struct Point: Sendable {
        public let source: Double
        public let target: Double
    }
    public private(set) var points: [Point] = []
    public var isIdentity: Bool { points.isEmpty }
    public init() {}

    public init(analysis: VocalAnalysis, settings: TimingSettings?, duration: Double) {
        guard let settings, settings.enabled, duration.isFinite, duration > 0,
              !settings.manual.isEmpty || (settings.strength > 0 && !settings.matches.isEmpty) else { return }
        let hop = analysis.track.frameDuration
        guard hop.isFinite, hop > 0 else { return }
        let strength = settings.strength.isFinite ? min(1, max(0, settings.strength)) : 0
        var anchors: [Int: (value: Double, priority: Int)] = [:]
        func put(_ index: Int, _ value: Double, _ priority: Int) {
            let time = Double(index) * hop
            guard time > 0, time < duration, value.isFinite else { return }
            if let previous = anchors[index], previous.priority > priority { return }
            anchors[index] = (min(duration, max(0, value)), priority)
        }
        var changed = false
        for note in analysis.notes {
            let a = Double(note.startFrame) * hop, b = Double(note.endFrame) * hop
            guard a >= 0, b > a, b <= duration + hop else { continue }
            var s = a, e = b, priority = 0
            if let edit = settings.manual[note.id], edit.start.isFinite, edit.end.isFinite, edit.end > edit.start {
                s = edit.start
                e = edit.end
                priority = 2
            } else if strength > 0, let i = settings.matches[note.id], let ref = settings.guide?.events, ref.indices.contains(i) {
                let r = ref[i]
                // 过长的尾音或拆成多段的滑音，优先对准字头，限制音内伸缩。
                let shift = r.start - a
                guard abs(shift) < 1.8 else { continue }
                let span = b - a
                let stretch = max(-0.5 * span, min(0.8 * span, r.end - r.start - span))
                s += strength * shift
                e += strength * (shift + stretch)
                priority = 1
            }
            put(note.startFrame, s, priority)
            put(note.endFrame, e, priority)
            changed = changed || abs(s - a) > 0.00001 || abs(e - b) > 0.00001
        }
        guard changed else { return }
        // 硬边界优先于手调，手调优先于自动。相邻边界保持正间距，避免越过前后字。
        let indices = anchors.keys.sorted()
        let x = [0.0] + indices.map { Double($0) * hop } + [duration]
        var y = [0.0] + indices.map { anchors[$0]!.value } + [duration]
        let rank = [3] + indices.map { anchors[$0]!.priority } + [3]
        for priority in [2, 1, 0] {
            var left = 0
            for right in 1..<x.count where rank[right] > priority {
                var prev = left
                for i in (left+1)..<right where rank[i] == priority {
                    let l = x[i] - x[prev], r = x[right] - x[i]
                    let lo = max(y[prev] + 0.32*l, y[right] - 3.2*r)
                    let hi = min(y[prev] + 3.2*l, y[right] - 0.32*r)
                    y[i] = max(lo, min(hi, y[i]))
                    prev = i
                }
                left = right
            }
        }
        guard zip(x, y).contains(where: { abs($0 - $1) > 0.00001 }) else { return }
        let starts = Set(analysis.notes.map { $0.startFrame })
        for i in x.indices {
            if i > 0 {
                let prev = i - 1
                let before = x[prev] + abs(y[prev] - x[prev]) * 2 + 0.12
                let after = x[i] - abs(y[i] - x[i]) * 2 - 0.12
                // 在长停顿内回到原时间，避免一次编辑拉伸整段间奏。
                if before < after && (x[prev] != y[prev] || x[i] != y[i]) && !analysis.notes.isEmpty {
                    let onNote = indices.indices.contains(prev - 1) && indices.indices.contains(i - 1) &&
                        starts.contains(indices[prev - 1])
                    if !onNote {
                        points.append(Point(source: before, target: before))
                        points.append(Point(source: after, target: after))
                    }
                }
            }
            points.append(Point(source: x[i], target: y[i]))
        }
    }

    public func target(_ time: Double) -> Double { interpolate(time, inverse: false) }
    public func source(_ time: Double) -> Double { interpolate(time, inverse: true) }

    private func interpolate(_ t: Double, inverse: Bool) -> Double {
        guard points.count >= 2, t > 0, t < points.last!.source else { return t }
        var low = 0, high = points.count - 1
        while low + 1 < high {
            let m = (low + high) / 2
            if (inverse ? points[m].target : points[m].source) <= t { low = m } else { high = m }
        }
        let a = points[low], b = points[high]
        if a.source == a.target && b.source == b.target { return t }
        if inverse { return a.source + (t - a.target) * (b.source - a.source) / (b.target - a.target) }
        return a.target + (t - a.source) * (b.target - a.target) / (b.source - a.source)
    }
}
