import Foundation

// 【B2 负责】由分析结果 + 设置 + 每个音的手动修改，算出每一帧的目标音高（浮点 MIDI；无声帧为 .nan）。
//
// 自然模式（每个音符内）：p(t) 原音高，c = 音符中心（detectedMidi），T = 目标（edit.targetMidi ?? key.nearestScaleMidi(c)）
//   慢变化 d(t) = lowpass(p)(约 2.5 Hz) − c；快变化（颤音）v(t) = p − lowpass(p)
//   p'(t) = c + center·(T − c) + (1 − drift·ramp(t))·d(t) + vibrato·v(t)
//   ramp(t)：音符开头 preserveAttackMs、结尾约 40 ms 内从 0 渐到 1（保留起音/尾音的滑音）
//   修正量 Δ(t) = p'(t) − p(t)；音符之外的有声帧（滑音、过渡）对 Δ 做线性插值；
//   再用 transitionMs 长度的平滑只在音符边界附近抹平 Δ 的跳变。
// 电音模式：p'(t) = T（目标音，hardRetuneMs 平滑），颤音去掉。
// bypass 的音符 Δ = 0。enabled=false 时 Δ 全为 0。
//
// 实现说明：
// - Δ 拆成两部分：Δc（每个音一个常数 center·(T − c)）+ Δr（音内的漂移/颤音修正）。
// - 每个音的“有声核心”= 音符范围内第一个到最后一个有声帧。相邻两个音之间（核心之间的空隙 ≤ 300 ms）
//   用升余弦从前一个音的 Δc 过渡到后一个音的 Δc：过渡中心在两个核心的正中间，宽度 = max(空隙, transitionMs)，
//   但每侧最多占该音核心长度的 1/4，保证短音的中段也能完全修到位。更长的空隙：两侧各保持 150 ms 再 100 ms 余弦淡出到 0。
// - Δr = ramp·(−drift·d + (vibrato − 1)·v)。离 c 超过 1.25 个半音的帧（大滑音、甩音、八度错误）当作“非稳定帧”：
//   不参与低通、ramp = 0（原样保留，只随整体中心平移）；ramp 在起音 preserveAttackMs、结尾 40 ms、非稳定帧附近 3 帧内渐变，
//   所以 Δr 处处连续。颤音缩放也乘 ramp，起音的滑音不会被“颤音减弱”削掉。
// - lowpass 用 2 阶 Butterworth 前后各一遍（零相位），两端镜像延拓（不外推趋势，短音的“拱形”不会被拉偏）。|d| 限制在 1 个半音内。
// - bypass 的音：把它“扩宽半个过渡宽度”后平滑得到遮罩 M，Δ ×= (1 − M)，保证音内 Δ 严格为 0，过渡发生在音外。
// - A4 基准：曲线按 referenceA4 换算 MIDI，目标落在该基准的半音格上。若音符是按 440 切的（detectedMidi 与曲线差一个
//   12·log2(440/A4) 的整体平移，自动判断），内部先把音符中心和手动目标平移到曲线的基准上再算。
// - 电音模式：音符内 = T；两个要修的音之间 ≤ 200 ms 的空隙前半 = 前一个 T、后半 = 后一个 T；
//   其他有声帧沿用插值的修正量；整条曲线再做零相位一阶平滑（10%→90% 约 hardRetuneMs）。

public enum PitchCorrector {
    /// 每帧目标 MIDI（.nan = 无声）
    public static func correctedMidiCurve(analysis: VocalAnalysis, settings: PitchCorrectionSettings, edits: [Int: NoteEdit]) -> [Float] {
        let track = analysis.track
        let n = track.frameCount
        guard n > 0 else { return [] }
        let a4 = sanitizedA4(settings.referenceA4)
        var p = [Double](repeating: .nan, count: n)
        for i in 0..<n {
            let f = Double(track.frequencies[i])
            if f > 0, f.isFinite { p[i] = PitchMath.hzToMidi(f, a4: a4) }
        }
        let basis = noteBasisOffset(p: p, notes: analysis.notes, a4: a4)
        let infos = prepareNotes(analysis.notes, frameCount: n, settings: settings, edits: edits, basisOffset: basis)
        guard settings.enabled, !infos.isEmpty, track.hopSize > 0, track.sampleRate > 0 else {
            return p.map { Float($0) }
        }
        let frameRate = track.sampleRate / Double(track.hopSize)

        var delta: [Double]
        switch settings.style {
        case .natural:
            delta = naturalDelta(p: p, notes: infos, settings: settings, frameRate: frameRate)
        case .hard:
            delta = hardDelta(p: p, notes: infos, settings: settings, frameRate: frameRate)
        }
        applyBypassMask(&delta, notes: infos, settings: settings, frameRate: frameRate)

        var out = [Float](repeating: .nan, count: n)
        for i in 0..<n where !p[i].isNaN {
            let d = delta[i].isFinite ? delta[i] : 0
            out[i] = Float(p[i] + d)
        }
        return out
    }

    /// 一个音符的目标音（界面画目标线用）
    public static func noteTarget(_ note: Note, settings: PitchCorrectionSettings, edit: NoteEdit?) -> Double {
        if let t = edit?.targetMidi, t.isFinite { return t }
        return settings.key.nearestScaleMidi(note.detectedMidi)
    }

    /// 修正后的音符中心（= c + center·(T − c)），界面画修正后音块用
    public static func correctedCenter(_ note: Note, settings: PitchCorrectionSettings, edit: NoteEdit?) -> Double {
        if edit?.bypass == true || !settings.enabled { return note.detectedMidi }
        let target = noteTarget(note, settings: settings, edit: edit)
        let a = effectiveCenterAmount(settings: settings, edit: edit)
        return note.detectedMidi + a * (target - note.detectedMidi)
    }

    /// 实际使用的“音准居中”量：电音模式 = 1；手动指定目标音而没单独设居中量时 = 1（完全对准）
    public static func effectiveCenterAmount(settings: PitchCorrectionSettings, edit: NoteEdit?) -> Double {
        if settings.style == .hard { return 1 }
        if edit?.targetMidi != nil && edit?.centerAmount == nil { return 1 }
        return clamp(edit?.centerAmount ?? settings.centerAmount, 0, 1)
    }

    // MARK: - 内部

    struct NoteInfo {
        var start: Int          // 含
        var end: Int            // 不含
        var center: Double      // c
        var target: Double      // T
        var deltaC: Double      // center·(T − c)，bypass 为 0
        var drift: Double
        var bypass: Bool
    }

    static func sanitizedA4(_ a4: Double) -> Double { (a4.isFinite && a4 > 100 && a4 < 1000) ? a4 : 440 }

    static func clamp(_ x: Double, _ lo: Double, _ hi: Double) -> Double { x.isFinite ? min(hi, max(lo, x)) : lo }

    /// 音符的 detectedMidi 与曲线（按 referenceA4 换算的 MIDI）是否同一基准。
    /// 分析通常按 A4 = 440 切音符；用户把 A4 基准改成别的值后，音符中心要平移 12·log2(440/A4) 才能和曲线对上。
    /// 用所有音符“曲线中位数 − detectedMidi”的中位数判断属于哪种情况（0 或该平移量）。
    static func noteBasisOffset(p: [Double], notes: [Note], a4: Double) -> Double {
        let off = 12 * log2(440 / a4)
        guard abs(off) > 1e-6 else { return 0 }
        var diffs: [Double] = []
        var vals: [Double] = []
        for note in notes {
            vals.removeAll(keepingCapacity: true)
            // 音符范围可能超出曲线（损坏/过期的分析缓存）或首尾颠倒：先夹住，不能构造 a..<b（a > b 会崩溃）
            let lo = max(0, note.startFrame), hi = min(p.count, note.endFrame)
            guard lo < hi else { continue }
            for i in lo..<hi where !p[i].isNaN { vals.append(p[i]) }
            guard vals.count >= 3, note.detectedMidi.isFinite else { continue }
            vals.sort()
            diffs.append(vals[vals.count / 2] - note.detectedMidi)
        }
        guard !diffs.isEmpty else { return 0 }
        diffs.sort()
        let med = diffs[diffs.count / 2]
        return abs(med - off) < abs(med) ? off : 0
    }

    /// 按时间排序、裁到有效帧范围、去掉重叠；basisOffset 把音符中心/手动目标换到曲线的基准上
    static func prepareNotes(_ notes: [Note], frameCount n: Int, settings: PitchCorrectionSettings, edits: [Int: NoteEdit],
                             basisOffset: Double = 0) -> [NoteInfo] {
        let sorted = notes.sorted { $0.startFrame < $1.startFrame }
        var infos: [NoteInfo] = []
        infos.reserveCapacity(sorted.count)
        var lastEnd = 0
        for note in sorted {
            var s = max(0, note.startFrame)
            let e = min(n, note.endFrame)
            if s < lastEnd { s = lastEnd }
            guard e > s, note.detectedMidi.isFinite else { continue }
            let edit = edits[note.id]
            let bypass = edit?.bypass == true
            let c = note.detectedMidi + basisOffset
            let t: Double
            if let m = edit?.targetMidi, m.isFinite { t = m + basisOffset } else { t = settings.key.nearestScaleMidi(c) }
            let a = effectiveCenterAmount(settings: settings, edit: edit)
            let dc = bypass ? 0 : a * (t - c)
            let drift = clamp(edit?.driftAmount ?? settings.driftAmount, 0, 1)
            infos.append(NoteInfo(start: s, end: e, center: c, target: t, deltaC: dc.isFinite ? dc : 0,
                                  drift: drift, bypass: bypass))
            lastEnd = e
        }
        return infos
    }

    // MARK: 自然模式

    /// 偏离音符中心超过这个值（半音）的帧不算“稳定帧”
    static let outlierSemitones = 1.25

    static func naturalDelta(p: [Double], notes: [NoteInfo], settings: PitchCorrectionSettings, frameRate: Double) -> [Double] {
        // 1) Δc：每个音的常数修正 + 音符之间的升余弦过渡
        let halfTransition = clamp(settings.transitionMs, 0, 1000) / 1000 * frameRate / 2
        var delta = transitionDelta(p: p, notes: notes, halfWidth: halfTransition, frameRate: frameRate)

        // 2) 音内的漂移/颤音修正
        let vib = clamp(settings.vibratoAmount, 0, 2)
        let attackFrames = max(clamp(settings.preserveAttackMs, 0, 1000), 15) / 1000 * frameRate
        let tailFrames = 40.0 / 1000 * frameRate
        let guardFrames = 3.0
        var q: [Double] = []
        var dist: [Double] = []
        for note in notes where !note.bypass {
            if note.drift == 0 && vib == 1 { continue }
            let c = note.center
            // 稳定帧：有声且离中心不远
            var first = -1, last = -1
            for i in note.start..<note.end where !p[i].isNaN && abs(p[i] - c) <= outlierSemitones {
                if first < 0 { first = i }
                last = i
            }
            guard first >= 0, last - first >= 2 else { continue }
            let len = last - first + 1
            q.removeAll(keepingCapacity: true)
            for i in first...last { q.append((!p[i].isNaN && abs(p[i] - c) <= outlierSemitones) ? p[i] : .nan) }
            interpolateNaNs(&q)
            let lp = zeroPhaseLowpass(q, cutoffHz: 2.5, sampleRate: frameRate)
            // 到最近的非稳定帧的距离（帧）
            dist.removeAll(keepingCapacity: true)
            dist.append(contentsOf: repeatElement(Double.infinity, count: len))
            var lastBad = -Double.infinity
            for k in 0..<len {
                let i = first + k
                if p[i].isNaN || abs(p[i] - c) > outlierSemitones { lastBad = Double(k) }
                dist[k] = Double(k) - lastBad
            }
            var nextBad = Double.infinity
            for k in stride(from: len - 1, through: 0, by: -1) {
                let i = first + k
                if p[i].isNaN || abs(p[i] - c) > outlierSemitones { nextBad = Double(k) }
                dist[k] = min(dist[k], nextBad - Double(k))
            }
            for k in 0..<len {
                let i = first + k
                guard !p[i].isNaN, abs(p[i] - c) <= outlierSemitones else { continue }
                let rA = smoothStep(Double(k) / attackFrames)
                let rT = smoothStep(Double(len - 1 - k) / tailFrames)
                let rO = dist[k].isFinite ? smoothStep(dist[k] / guardFrames) : 1
                let ramp = min(rA, rT, rO)
                guard ramp > 0 else { continue }
                let d = max(-1, min(1, lp[k] - c))
                let v = q[k] - lp[k]
                delta[i] += ramp * (-note.drift * d + (vib - 1) * v)
            }
        }
        return delta
    }

    /// 有声核心：音符范围内第一个到最后一个有声帧（含/不含）；没有有声帧时用整个音符范围
    static func voicedCore(_ p: [Double], _ note: NoteInfo) -> (start: Int, end: Int) {
        var s = -1, e = -1
        for i in note.start..<note.end where !p[i].isNaN {
            if s < 0 { s = i }
            e = i + 1
        }
        return s < 0 ? (note.start, note.end) : (s, e)
    }

    /// Δc 时间线：音符内 = 常数；相邻音之间升余弦过渡；长空隙保持后淡出到 0
    static func transitionDelta(p: [Double], notes: [NoteInfo], halfWidth h: Double, frameRate: Double) -> [Double] {
        let n = p.count
        var out = [Double](repeating: 0, count: n)
        guard !notes.isEmpty else { return out }
        let cores = notes.map { voicedCore(p, $0) }
        let interpMax = 0.3 * frameRate
        let hold = 0.15 * frameRate
        let fade = 0.1 * frameRate
        func fadeWeight(_ dist: Double) -> Double {   // dist：离核心边缘的帧数（0 = 紧挨着）
            if dist < hold { return 1 }
            let x = (dist - hold) / fade
            return x >= 1 ? 0 : 0.5 + 0.5 * cos(Double.pi * x)
        }
        for note in notes { for i in note.start..<note.end { out[i] = note.deltaC } }
        // 第一个音之前 / 最后一个音之后
        let c0 = cores[0], cl = cores[cores.count - 1]
        for i in 0..<c0.start { out[i] = notes[0].deltaC * fadeWeight(Double(c0.start - 1 - i)) }
        for i in cl.end..<n { out[i] = notes[notes.count - 1].deltaC * fadeWeight(Double(i - cl.end)) }
        // 相邻音之间
        for k in 0..<(notes.count - 1) {
            let a = notes[k], b = notes[k + 1]
            let ca = cores[k], cb = cores[k + 1]
            let da = a.deltaC, db = b.deltaC
            let gap = Double(cb.start - ca.end)
            if gap <= interpMax {
                // 两个核心之间：过渡中心 m，半宽 W
                let m = 0.5 * (Double(ca.end - 1) + Double(cb.start))
                let lenA = Double(ca.end - ca.start), lenB = Double(cb.end - cb.start)
                let w = max(0.5, min(h, lenA / 4, lenB / 4))
                let wHalf = max(0.5 * (gap + 1), w)
                let lo = max(ca.start, Int(floor(m - wHalf)))
                let hi = min(cb.end - 1, Int(ceil(m + wHalf)))
                if lo <= hi {
                    for i in lo...hi {
                        let u = (Double(i) - (m - wHalf)) / (2 * wHalf)
                        out[i] = da + (db - da) * smoothStep(u)
                    }
                }
                // 两个音符之间不属于任何音、又不在过渡区里的帧（都是无声帧）：按就近一侧
                if a.end < b.start {
                    for i in a.end..<b.start where i < lo || i > hi { out[i] = Double(i) < m ? da : db }
                }
            } else {
                for i in ca.end..<cb.start {
                    let wa = fadeWeight(Double(i - ca.end))
                    let wb = fadeWeight(Double(cb.start - 1 - i))
                    let s = wa + wb
                    out[i] = s > 1 ? (wa * da + wb * db) / s : wa * da + wb * db
                }
            }
        }
        return out
    }

    // MARK: 电音模式

    static func hardDelta(p: [Double], notes: [NoteInfo], settings: PitchCorrectionSettings, frameRate: Double) -> [Double] {
        let n = p.count
        // 不受控帧（bypass 的音、长空隙里的有声帧）沿用“像自然模式那样插值”的修正量，锚点 = T − c
        let du = stepwiseDelta(notes: notes.map { ($0.start, $0.end, $0.bypass ? 0 : $0.target - $0.center) },
                               frameCount: n, frameRate: frameRate)
        var h = [Double](repeating: .nan, count: n)
        for i in 0..<n where !p[i].isNaN { h[i] = p[i] + du[i] }
        // 受控帧：音符内 = T；相邻两个都要修的音之间 ≤ 200 ms 的空隙：前半 = 前一个音的 T，后半 = 后一个音的 T
        let maxSnapGap = Int(0.2 * frameRate)
        for (idx, note) in notes.enumerated() where !note.bypass {
            for i in note.start..<note.end where !p[i].isNaN { h[i] = note.target }
            if idx + 1 < notes.count {
                let next = notes[idx + 1]
                let gap = next.start - note.end
                if !next.bypass, gap > 0, gap <= maxSnapGap {
                    let mid = note.end + gap / 2
                    for i in note.end..<next.start where !p[i].isNaN { h[i] = i < mid ? note.target : next.target }
                }
            }
        }
        // 贴合速度：零相位一阶平滑（前后各一遍），10%→90% 过渡时间约等于 hardRetuneMs
        let retune = clamp(settings.hardRetuneMs, 0, 1000) / 1000
        var hs = h
        if retune * frameRate >= 0.3 {
            var filled = h
            interpolateNaNs(&filled)
            let tau = retune / 3
            let a = exp(-1 / (tau * frameRate))
            var y = filled[0]
            for i in 0..<n { y = a * y + (1 - a) * filled[i]; filled[i] = y }
            y = filled[n - 1]
            for i in stride(from: n - 1, through: 0, by: -1) { y = a * y + (1 - a) * filled[i]; filled[i] = y }
            hs = filled
        }
        var delta = [Double](repeating: 0, count: n)
        for i in 0..<n where !p[i].isNaN { delta[i] = hs[i] - p[i] }
        return delta
    }

    // MARK: bypass 遮罩

    static func applyBypassMask(_ delta: inout [Double], notes: [NoteInfo], settings: PitchCorrectionSettings, frameRate: Double) {
        guard notes.contains(where: { $0.bypass }) else { return }
        let n = delta.count
        let half = max(1, Int((clamp(settings.transitionMs, 0, 1000) / 1000 * frameRate / 2).rounded()))
        var ind = [Double](repeating: 0, count: n)
        for note in notes where note.bypass {
            let s = max(0, note.start - half), e = min(n, note.end + half)
            for i in s..<e { ind[i] = 1 }
        }
        let mask = hannSmooth(ind, halfWidth: half)
        for i in 0..<n { delta[i] *= (1 - min(1, max(0, mask[i]))) }
        for note in notes where note.bypass {
            for i in note.start..<note.end { delta[i] = 0 }
        }
    }

    // MARK: 工具

    /// 分段常数的修正量时间线：音符内 = 值；空隙 ≤ 300 ms 线性插值；更长的空隙两侧各保持 150 ms 再 100 ms 余弦淡出到 0
    static func stepwiseDelta(notes: [(start: Int, end: Int, value: Double)], frameCount n: Int, frameRate: Double) -> [Double] {
        var out = [Double](repeating: 0, count: n)
        guard !notes.isEmpty else { return out }
        let interpMax = Int(0.3 * frameRate)
        let hold = 0.15 * frameRate
        let fade = 0.1 * frameRate
        func fadeWeight(_ dist: Double) -> Double {   // dist：离音符边缘的帧数（0 = 紧挨着）
            if dist < hold { return 1 }
            let x = (dist - hold) / fade
            return x >= 1 ? 0 : 0.5 + 0.5 * cos(Double.pi * x)
        }
        for note in notes { for i in note.start..<note.end { out[i] = note.value } }
        // 第一个音之前
        if let first = notes.first {
            for i in 0..<first.start { out[i] = first.value * fadeWeight(Double(first.start - 1 - i)) }
        }
        // 最后一个音之后
        if let last = notes.last {
            for i in last.end..<n { out[i] = last.value * fadeWeight(Double(i - last.end)) }
        }
        // 中间的空隙
        for k in 0..<(notes.count - 1) {
            let a = notes[k], b = notes[k + 1]
            let g = b.start - a.end
            guard g > 0 else { continue }
            if g <= interpMax {
                for j in 0..<g {
                    let t = Double(j + 1) / Double(g + 1)
                    out[a.end + j] = a.value + (b.value - a.value) * t
                }
            } else {
                for j in 0..<g {
                    let wa = fadeWeight(Double(j))
                    let wb = fadeWeight(Double(g - 1 - j))
                    let s = wa + wb
                    out[a.end + j] = s > 1 ? (wa * a.value + wb * b.value) / s : wa * a.value + wb * b.value
                }
            }
        }
        return out
    }

    /// NaN 用两侧有效值线性插值，两端用最近的有效值
    static func interpolateNaNs(_ x: inout [Double]) {
        let n = x.count
        guard let firstValid = x.firstIndex(where: { !$0.isNaN }) else {
            for i in 0..<n { x[i] = 0 }
            return
        }
        for i in 0..<firstValid { x[i] = x[firstValid] }
        var last = firstValid
        var i = firstValid + 1
        while i < n {
            if x[i].isNaN {
                var j = i
                while j < n && x[j].isNaN { j += 1 }
                if j == n {
                    for k in i..<n { x[k] = x[last] }
                } else {
                    let a = x[last], b = x[j]
                    let span = Double(j - last)
                    for k in i..<j { x[k] = a + (b - a) * Double(k - last) / span }
                }
                i = j
            } else {
                last = i
                i += 1
            }
        }
    }

    /// 0→1 的余弦渐变
    static func smoothStep(_ x: Double) -> Double {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        return 0.5 - 0.5 * cos(Double.pi * x)
    }

    /// 归一化 Hann 核平滑（两端按实际覆盖的核权重重新归一化）
    static func hannSmooth(_ x: [Double], halfWidth h: Int) -> [Double] {
        let n = x.count
        guard h >= 1, n > 1 else { return x }
        var w = [Double](repeating: 0, count: 2 * h + 1)
        for k in -h...h { w[k + h] = 0.5 + 0.5 * cos(Double.pi * Double(k) / Double(h + 1)) }
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let lo = max(0, i - h), hi = min(n - 1, i + h)
            var s = 0.0, ws = 0.0
            for j in lo...hi {
                let wk = w[j - i + h]
                s += wk * x[j]
                ws += wk
            }
            out[i] = s / ws
        }
        return out
    }

    /// 2 阶 Butterworth 低通，前后各一遍（零相位）；两端镜像延拓（音太短时，镜像之外保持镜像末端的值）并按稳态初始化
    static func zeroPhaseLowpass(_ x: [Double], cutoffHz: Double, sampleRate: Double) -> [Double] {
        let n = x.count
        guard n > 1 else { return x }
        let fc = min(cutoffHz, sampleRate * 0.45)
        let w0 = 2 * Double.pi * fc / sampleRate
        let cw = cos(w0), alpha = sin(w0) / (2 * 0.7071067811865476)
        let a0 = 1 + alpha
        let b0 = (1 - cw) / 2 / a0, b1 = (1 - cw) / a0, b2 = b0
        let a1 = -2 * cw / a0, a2 = (1 - alpha) / a0

        let pad = min(3 * Int(sampleRate / fc), 4 * n + 8)
        var ext = [Double](repeating: 0, count: n + 2 * pad)
        for k in 0..<pad {
            let idxL = min(pad - k, n - 1)
            ext[k] = x[idxL]
            let idxR = max(0, n - 2 - k)
            ext[pad + n + k] = x[idxR]
        }
        for i in 0..<n { ext[pad + i] = x[i] }

        func run(_ v: inout [Double], forward: Bool) {
            let m = v.count
            let u = forward ? v[0] : v[m - 1]
            var z2 = (b2 - a2) * u
            var z1 = (b1 - a1) * u + z2
            if forward {
                for i in 0..<m {
                    let xi = v[i]
                    let y = b0 * xi + z1
                    z1 = b1 * xi - a1 * y + z2
                    z2 = b2 * xi - a2 * y
                    v[i] = y
                }
            } else {
                for i in stride(from: m - 1, through: 0, by: -1) {
                    let xi = v[i]
                    let y = b0 * xi + z1
                    z1 = b1 * xi - a1 * y + z2
                    z2 = b2 * xi - a2 * y
                    v[i] = y
                }
            }
        }
        run(&ext, forward: true)
        run(&ext, forward: false)
        return Array(ext[pad..<(pad + n)])
    }
}
