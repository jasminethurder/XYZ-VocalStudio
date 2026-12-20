import Foundation

// 【B1 负责】把音高曲线切成音符：无声间隙处断开；有声段内在“稳定音高跳变”处断开（颤音不能被切开）；
// 太短的碎片并入相邻音符。detectedMidi 取音符稳定部分（去掉首尾滑音）的中位数。
//
// 步骤：
// 1. 有声帧转 MIDI，5 帧中值滤波（只在有声帧之间取）。
// 2. 无声间隙 ≥ 约 25 ms 处断开成“有声段”；更短的间隙在段内线性插值。
// 3. 段内用约 150 ms 的滑动平均得到平滑曲线（4–7 Hz、±1 半音以内的颤音被压到 ±0.5 半音以内），
//    相对“当前音符最近约 250 ms 平滑曲线的中位数”（错开半个平滑窗）偏离 ≥ 0.65 半音且同向持续 ≥ 50 ms 时，
//    判为换音；切点取原始曲线上该方向台阶最陡的位置（即过渡段中间）。
//    短的、单向的滑音片段（起音上滑、尾音下滑、音间滑音）并入相邻音符，但不参与代表音高的计算。
// 4. 短于约 70 ms 的碎片并入音高最接近的相邻音符（段内相邻；孤立的短碎片可以跨过短间隙并入，太短的丢弃）。
// 5. detectedMidi = 去掉首尾（各约 15%，至少 30 ms，最多 150 ms）后的中位数；按时间顺序从 0 编号。

public enum NoteSegmenter {
    public static func segment(_ track: PitchTrack, referenceA4: Double = 440) -> [Note] {
        let n = track.frameCount
        guard n > 0, track.sampleRate > 0, track.hopSize > 0 else { return [] }
        let p = Params(frameDuration: track.frameDuration)

        // 1. MIDI 曲线 + 5 帧中值
        var raw = [Double](repeating: .nan, count: n)
        for i in 0..<n where track.frequencies[i] > 0 {
            raw[i] = PitchMath.hzToMidi(Double(track.frequencies[i]), a4: referenceA4)
        }
        let med = medianFilter5(raw)

        // 2. 有声段
        let segments = voicedSegments(med, maxGap: p.gapFrames)

        // 3. 段内切分
        var pieces: [Piece] = []
        for (si, seg) in segments.enumerated() {
            let r = interpolatedSegment(med, seg.start, seg.end)
            // 段两端用附近约 250 ms 的中位数补齐，平滑窗在边上也保持完整长度（否则段首的颤音压不下去）
            let edge = min(r.count, p.refWindow)
            let lp = median(r[0..<edge]), rp = median(r[(r.count - edge)..<r.count])
            let s = movingAverage(r, half: p.halfWindow, leftPad: lp, rightPad: rp)
            let m = runningMedian(r, half: p.medianHalf, leftPad: lp, rightPad: rp)
            var bounds = [0]
            bounds.append(contentsOf: findCuts(r: r, s: s, m: m, p: p))
            bounds.append(r.count)
            for k in 0..<(bounds.count - 1) where bounds[k + 1] > bounds[k] {
                let a = seg.start + bounds[k], b = seg.start + bounds[k + 1]
                pieces.append(Piece(start: a, end: b, segment: si, pitch: medianPitch(med, a, b)))
            }
        }

        // 4. 合并短碎片
        mergeShortPieces(&pieces, med: med, p: p)

        // 5. 代表音高、编号
        var notes: [Note] = []
        notes.reserveCapacity(pieces.count)
        for piece in pieces {
            let len = piece.coreEnd - piece.coreStart
            var trim = max(Int((Double(len) * 0.15).rounded()), min(p.trimMinFrames, len / 4))
            trim = min(trim, p.trimMaxFrames)
            var m = medianPitch(med, piece.coreStart + trim, piece.coreEnd - trim)
            if m.isNaN { m = medianPitch(med, piece.coreStart, piece.coreEnd) }
            if m.isNaN { m = medianPitch(med, piece.start, piece.end) }
            guard !m.isNaN else { continue }
            notes.append(Note(id: notes.count, startFrame: piece.start, endFrame: piece.end, detectedMidi: m))
        }
        return notes
    }

    // MARK: - 参数

    struct Params {
        let gapFrames: Int        // 无声间隙 ≥ 这么多帧就断开
        let halfWindow: Int       // 平滑窗半宽
        let medianHalf: Int       // 滑动中位数半宽（整窗约 250 ms，盖住 4 Hz 颤音的一整个周期）
        let bigStep: Double       // 超过这么多半音的偏离不可能是 ±1 半音以内的颤音
        let oscillationWindow: Int // 判断“来回摆动”时前后各看多少帧
        let stepThreshold: Double // 换音阈值（半音）
        let persistFrames: Int    // 偏离需持续的帧数
        let refWindow: Int        // 参考中位数的窗口
        let minRefFrames: Int     // 音符开头至少多少帧后才开始判断
        let minNoteFrames: Int    // 短于此的碎片要合并
        let minIsolatedFrames: Int // 孤立碎片短于此直接丢弃
        let bridgeFrames: Int     // 孤立碎片可以跨过的间隙
        let trimMinFrames: Int
        let trimMaxFrames: Int
        let edgeFrames: Int       // 找切点时左右比较的帧数
        let glideMaxFrames: Int   // 短于此且不稳定的碎片视为滑音

        init(frameDuration fd: Double) {
            func frames(_ sec: Double) -> Int { max(1, Int((sec / fd).rounded())) }
            gapFrames = frames(0.025)
            halfWindow = frames(0.075)
            medianHalf = frames(0.125)
            bigStep = 1.5
            oscillationWindow = frames(0.25)
            stepThreshold = 0.65
            persistFrames = frames(0.05)
            refWindow = frames(0.25)
            minRefFrames = frames(0.025)
            minNoteFrames = frames(0.07)
            minIsolatedFrames = frames(0.035)
            bridgeFrames = frames(0.06)
            trimMinFrames = frames(0.03)
            trimMaxFrames = frames(0.15)
            edgeFrames = frames(0.03)
            glideMaxFrames = frames(0.16)
        }
    }

    struct Piece {
        var start: Int
        var end: Int
        var segment: Int
        var pitch: Double
        /// 稳定部分（不含并进来的滑音碎片），用来算代表音高
        var coreStart: Int
        var coreEnd: Int

        init(start: Int, end: Int, segment: Int, pitch: Double) {
            self.start = start
            self.end = end
            self.segment = segment
            self.pitch = pitch
            coreStart = start
            coreEnd = end
        }
    }

    // MARK: - 曲线工具

    /// 5 帧中值滤波：只在有声帧之间取，无声帧保持 NaN
    static func medianFilter5(_ x: [Double]) -> [Double] {
        let n = x.count
        var out = x
        var buf = [Double]()
        buf.reserveCapacity(5)
        for i in 0..<n where !x[i].isNaN {
            buf.removeAll(keepingCapacity: true)
            for j in max(0, i - 2)...min(n - 1, i + 2) where !x[j].isNaN { buf.append(x[j]) }
            buf.sort()
            out[i] = buf.count % 2 == 1 ? buf[buf.count / 2] : 0.5 * (buf[buf.count / 2 - 1] + buf[buf.count / 2])
        }
        return out
    }

    /// 有声段：[start, end)，跨过短于 maxGap 帧的无声间隙
    static func voicedSegments(_ x: [Double], maxGap: Int) -> [(start: Int, end: Int)] {
        var segs: [(start: Int, end: Int)] = []
        var i = 0
        let n = x.count
        while i < n {
            if x[i].isNaN { i += 1; continue }
            var j = i
            while j < n && !x[j].isNaN { j += 1 }
            if let last = segs.last, i - last.end < maxGap {
                segs[segs.count - 1].end = j
            } else {
                segs.append((i, j))
            }
            i = j
        }
        return segs
    }

    /// 取出一段，并对段内的短无声帧做线性插值
    static func interpolatedSegment(_ x: [Double], _ a: Int, _ b: Int) -> [Double] {
        var r = Array(x[a..<b])
        var k = 0
        while k < r.count {
            if r[k].isNaN {
                var j = k
                while j < r.count && r[j].isNaN { j += 1 }
                let left = k > 0 ? r[k - 1] : (j < r.count ? r[j] : 0)
                let right = j < r.count ? r[j] : left
                for m in k..<j {
                    let f = Double(m - k + 1) / Double(j - k + 1)
                    r[m] = left + (right - left) * f
                }
                k = j
            } else {
                k += 1
            }
        }
        return r
    }

    /// 居中滑动平均；窗口超出两端的部分用 leftPad / rightPad 补齐
    static func movingAverage(_ x: [Double], half: Int, leftPad: Double, rightPad: Double) -> [Double] {
        let n = x.count
        guard n > 0 else { return [] }
        var prefix = [Double](repeating: 0, count: n + 1)
        for i in 0..<n { prefix[i + 1] = prefix[i] + x[i] }
        var out = [Double](repeating: 0, count: n)
        let width = Double(2 * half + 1)
        for i in 0..<n {
            let a = i - half, b = i + half + 1
            var sum = prefix[min(n, b)] - prefix[max(0, a)]
            if a < 0 { sum += Double(-a) * leftPad }
            if b > n { sum += Double(b - n) * rightPad }
            out[i] = sum / width
        }
        return out
    }

    /// 滑动中位数（保留台阶边沿、去掉周期 ≤ 窗长的颤音）；窗口超出两端的部分用补齐值
    static func runningMedian(_ x: [Double], half: Int, leftPad: Double, rightPad: Double) -> [Double] {
        let n = x.count
        var out = [Double](repeating: 0, count: n)
        var buf = [Double]()
        buf.reserveCapacity(2 * half + 1)
        for i in 0..<n {
            buf.removeAll(keepingCapacity: true)
            for j in (i - half)...(i + half) {
                buf.append(j < 0 ? leftPad : (j >= n ? rightPad : x[j]))
            }
            buf.sort()
            out[i] = buf[half]
        }
        return out
    }

    static func median(_ v: ArraySlice<Double>) -> Double {
        guard !v.isEmpty else { return .nan }
        let s = v.sorted()
        let c = s.count
        return c % 2 == 1 ? s[c / 2] : 0.5 * (s[c / 2 - 1] + s[c / 2])
    }

    /// [a, b) 内有声帧的中位数（无有声帧返回 NaN）
    static func medianPitch(_ x: [Double], _ a: Int, _ b: Int) -> Double {
        guard b > a else { return .nan }
        let v = x[max(0, a)..<min(x.count, b)].filter { !$0.isNaN }
        return median(v[...])
    }

    // MARK: - 换音检测

    /// 返回段内切点（相对段起点的帧下标，升序）
    static func findCuts(r: [Double], s: [Double], m: [Double], p: Params) -> [Int] {
        let len = r.count
        guard len > 2 * p.minRefFrames + p.persistFrames else { return [] }
        var cuts: [Int] = []
        var noteStart = 0
        var noteSkip = 0          // 音符开头不进参考的帧数（切点之后平滑曲线还在过渡，跳过半个平滑窗）
        var exceedStart = -1
        var exceedSign = 0.0
        var frozenRef = 0.0
        var frozenRefM = 0.0
        var refM = 0.0
        var t = p.minRefFrames
        while t < len {
            let ref: Double
            if exceedStart >= 0 {
                ref = frozenRef
            } else {
                // 参考音高：当前音符最近约 250 ms 平滑曲线的中位数，但往前错开半个平滑窗——
                // 居中滑动平均在真正换音前半个窗就开始变化，这一段不能进参考，否则参考会跟着跑、永远到不了阈值。
                // 用平滑曲线（而不是原始曲线）是为了不受颤音相位的影响。
                let b = t - p.halfWindow
                let a = max(noteStart + noteSkip, t - p.refWindow)
                if b - a >= p.minRefFrames {
                    ref = median(s[a..<b])
                    refM = median(m[a..<b])
                } else if noteSkip == 0 && t - noteStart >= 2 * p.minRefFrames {
                    // 段首：没有前一个音的过渡，直接用已经走过的平滑曲线
                    ref = median(s[noteStart..<t])
                    refM = median(m[noteStart..<t])
                } else {
                    t += 1
                    continue
                }
            }
            let dev = s[t] - ref
            if abs(dev) >= p.stepThreshold {
                let sign: Double = dev > 0 ? 1 : -1
                if exceedStart < 0 || sign != exceedSign {
                    exceedStart = t
                    exceedSign = sign
                    frozenRef = ref
                    frozenRefM = refM
                }
                // 颤音保护：滑动中位数也要同向偏离（台阶它保留、颤音它抹平），
                // 或偏离大到不可能是颤音，或附近根本没有来回摆动（单次的短暂上下，比如经过音）
                var allowed = false
                if t - exceedStart + 1 >= p.persistFrames {
                    allowed = (m[t] - frozenRefM) * sign >= 0.8 * p.stepThreshold || abs(dev) >= p.bigStep
                        || !isOscillating(r, m, max(0, exceedStart - p.oscillationWindow), min(len, t + p.oscillationWindow))
                }
                if allowed {
                    // 切点：在原始曲线上找该方向“台阶”最陡的位置（左右各 w 帧均值之差最大），即过渡段中间
                    let w = p.edgeFrames
                    let lo = max(noteStart + 1, exceedStart - p.halfWindow)
                    let hi = min(len - 1, t + p.halfWindow / 2)
                    var c = exceedStart
                    var bestEdge = -Double.infinity
                    if hi >= lo {
                        for k in lo...hi {
                            let a0 = max(noteStart, k - w), b1 = min(len, k + w)
                            guard k > a0, b1 > k else { continue }
                            var left = 0.0, right = 0.0
                            for j in a0..<k { left += r[j] }
                            for j in k..<b1 { right += r[j] }
                            let edge = sign * (right / Double(b1 - k) - left / Double(k - a0))
                            if edge > bestEdge { bestEdge = edge; c = k }
                        }
                    }
                    c = max(noteStart + 1, min(c, len - 1))
                    cuts.append(c)
                    noteStart = c
                    noteSkip = p.halfWindow
                    exceedStart = -1
                    t = max(t + 1, c + p.minRefFrames)
                    continue
                }
            } else {
                exceedStart = -1
            }
            t += 1
        }
        return cuts
    }

    /// [a, b) 内原始曲线围绕滑动中位数来回摆动（越过 ±0.35 半音、方向交替）至少 3 次：像颤音
    static func isOscillating(_ r: [Double], _ m: [Double], _ a: Int, _ b: Int) -> Bool {
        var state = 0
        var crossings = 0
        for k in a..<b {
            let d = r[k] - m[k]
            if d > 0.35 {
                if state < 0 { crossings += 1 }
                state = 1
            } else if d < -0.35 {
                if state > 0 { crossings += 1 }
                state = -1
            }
        }
        return crossings >= 3
    }

    // MARK: - 碎片合并

    /// 稳定度：在中位数 ±0.35 半音以内的有声帧比例
    static func stability(_ med: [Double], _ a: Int, _ b: Int, center: Double) -> Double {
        var inside = 0, total = 0
        for i in max(0, a)..<min(med.count, b) where !med[i].isNaN {
            total += 1
            if abs(med[i] - center) <= 0.35 { inside += 1 }
        }
        return total > 0 ? Double(inside) / Double(total) : 0
    }

    /// 滑音：不稳定（大部分帧不在中位数附近），且基本是单向变化（首尾差占整体起伏的 60% 以上）。
    /// 先升后降（或先降后升）的短片段是一个短音，不算滑音。
    /// 片段首尾各两帧有声帧的平均音高
    static func glideEnds(_ med: [Double], _ a: Int, _ b: Int) -> (head: Double, tail: Double) {
        let v = med[max(0, a)..<min(med.count, b)].filter { !$0.isNaN }
        guard let first = v.first, let last = v.last else { return (.nan, .nan) }
        let head = v.count >= 2 ? (v[0] + v[1]) / 2 : first
        let tail = v.count >= 2 ? (v[v.count - 1] + v[v.count - 2]) / 2 : last
        return (head, tail)
    }

    static func isGlide(_ med: [Double], _ a: Int, _ b: Int, center: Double) -> Bool {
        guard stability(med, a, b, center: center) < 0.5 else { return false }
        let v = med[max(0, a)..<min(med.count, b)].filter { !$0.isNaN }
        guard v.count >= 4, let lo = v.min(), let hi = v.max(), hi - lo > 1e-6 else { return false }
        let head = (v[0] + v[1]) / 2, tail = (v[v.count - 1] + v[v.count - 2]) / 2
        return abs(tail - head) >= 0.6 * (hi - lo)
    }

    static func mergeShortPieces(_ pieces: inout [Piece], med: [Double], p: Params) {
        // 先处理“滑音碎片”：较短、音高一路在变（不稳定）的片段并入相邻音符。
        // 段首的滑音（起音上滑）并入后一个音，段尾的（尾音下滑）并入前一个音，段中的并入音高更近的一侧。
        var k = 0
        while k < pieces.count {
            let pc = pieces[k]
            let len = pc.end - pc.start
            let hasLeft = k > 0 && pieces[k - 1].end == pc.start
            let hasRight = k + 1 < pieces.count && pieces[k + 1].start == pc.end
            if len < p.glideMaxFrames && (hasLeft || hasRight) && isGlide(med, pc.start, pc.end, center: pc.pitch) {
                // 并入滑音“衔接”得上的那一侧：滑音靠左端的音高接近左邻、或靠右端的音高接近右邻
                let ends = glideEnds(med, pc.start, pc.end)
                let dl = hasLeft ? abs(ends.head - pieces[k - 1].pitch) : Double.infinity
                let dr = hasRight ? abs(ends.tail - pieces[k + 1].pitch) : Double.infinity
                // 目标太短、或接不上（更像是奔向别处）时不并（交给后面的短碎片规则）。
                // 衔接更近的一侧只是个碎片（比如一段长滑音被切成了两截，前一截很短）时，改并到另一侧——
                // 否则这段起音滑音会和碎片拼成一个单独的“音”，在编辑器里多出一个只有滑音的小音块。
                func usable(_ idx: Int, _ d: Double) -> Bool {
                    d <= 2 && pieces[idx].end - pieces[idx].start >= p.minNoteFrames
                }
                let leftOK = hasLeft && usable(k - 1, dl), rightOK = hasRight && usable(k + 1, dr)
                var target = -1
                if dl <= dr {
                    target = leftOK ? k - 1 : (rightOK ? k + 1 : -1)
                } else {
                    target = rightOK ? k + 1 : (leftOK ? k - 1 : -1)
                }
                if target >= 0 {
                    // 只扩展音符范围，稳定部分不变
                    pieces[target].start = min(pieces[target].start, pc.start)
                    pieces[target].end = max(pieces[target].end, pc.end)
                    pieces.remove(at: k)
                    if target < k { k = target }
                    continue
                }
            }
            k += 1
        }
        for i in pieces.indices { pieces[i].pitch = medianPitch(med, pieces[i].coreStart, pieces[i].coreEnd) }

        var changed = true
        while changed {
            changed = false
            // 从最短的开始处理
            var order = Array(pieces.indices)
            order.sort { (pieces[$0].end - pieces[$0].start) < (pieces[$1].end - pieces[$1].start) }
            for idx in order {
                let pc = pieces[idx]
                let len = pc.end - pc.start
                if len >= p.minNoteFrames { break }
                // 段内相邻（首尾相接）
                var candidates: [Int] = []
                if idx > 0, pieces[idx - 1].end == pc.start { candidates.append(idx - 1) }
                if idx + 1 < pieces.count, pieces[idx + 1].start == pc.end { candidates.append(idx + 1) }
                if candidates.isEmpty {
                    // 孤立碎片：可以跨过短间隙并入音高接近的邻居
                    if idx > 0, pc.start - pieces[idx - 1].end <= p.bridgeFrames,
                       abs(pieces[idx - 1].pitch - pc.pitch) < 2 { candidates.append(idx - 1) }
                    if idx + 1 < pieces.count, pieces[idx + 1].start - pc.end <= p.bridgeFrames,
                       abs(pieces[idx + 1].pitch - pc.pitch) < 2 { candidates.append(idx + 1) }
                    if candidates.isEmpty {
                        if len < p.minIsolatedFrames {
                            pieces.remove(at: idx)
                            changed = true
                            break
                        }
                        continue
                    }
                }
                let target = candidates.min { abs(pieces[$0].pitch - pc.pitch) < abs(pieces[$1].pitch - pc.pitch) }!
                pieces[target].start = min(pieces[target].start, pc.start)
                pieces[target].end = max(pieces[target].end, pc.end)
                // 音高相近的碎片算进稳定部分
                if abs(pieces[target].pitch - pc.pitch) < 0.5 {
                    pieces[target].coreStart = min(pieces[target].coreStart, pc.coreStart)
                    pieces[target].coreEnd = max(pieces[target].coreEnd, pc.coreEnd)
                    pieces[target].pitch = medianPitch(med, pieces[target].coreStart, pieces[target].coreEnd)
                }
                pieces.remove(at: idx)
                changed = true
                break
            }
        }
    }
}
