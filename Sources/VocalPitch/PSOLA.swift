import Foundation

// 【B2 负责】TD-PSOLA 变调重合成（单声道人声；天然保留共振峰）。
// 输入：原始样本、音高轨迹、每帧目标频率（Hz；0 或 = 原频率表示不变）。输出：与输入等长、时间对齐的样本。
// 要求：
// - 分析标记点：有声段按局部周期放在波形一致的位置（周期内峰值，带连续性约束）；
// - 合成标记点按目标周期排布，每个合成点取时间最近的分析点的 2 周期 Hann 窗颗粒叠加，并用窗和归一化（避免幅度起伏）；
// - 清音/无声段原样通过（比例 = 1 时必须近乎完美重建），有声/无声交界处平滑过渡；
// - 比例限制在 0.5...2；无爆音、无相位跳变。
//
// 实现说明：
// 1. 有声段：音高轨迹里连续的有声帧（≤ 4 帧、音高相近的短暂无声会被桥接）。整段比例都是 1 的有声段原样输出。
// 2. 分析标记：对有声段做 60 Hz 高通 + 约 4·f0 低通（零相位），取局部峰值作候选，
//    用动态规划选出一串“间距贴近局部周期、峰值尽量大”的点（正负两种极性各跑一次取好的），再抛物线插值到亚样本。
//    这样每个周期恰好一个点、位置在每周期最强的峰上，不会漂移、不会在两个峰之间来回跳。
// 3. 合成标记：在“合成相位”上排布——每个分析周期 j 贡献 r_j 个合成周期（r = 目标/原频率，夹在 0.5...2），
//    相位为整数处放一个合成点。比例 = 1 时合成点与分析点逐个重合，于是窗（相邻分析点之间互补的非对称 Hann 半窗）
//    叠加和恰好为 1，输出与原声逐样本一致。
// 4. 修正段结束后若后面还有一长段“不修”的有声音频，就把该修正段的合成周期总数凑成整数（比例整体乘一个
//    ≤ 0.6% 的系数，约 10 音分以内），让最后一个合成点正好落回分析点上，再在“不修”区里交叉淡化回原声——
//    两边此时完全相同，所以没有梳状滤波和相位跳变；做不到（修正段太短）就并入后面的修正段一起处理。
//    一直做到有声段结尾的修正段，也尽量（≤ 0.3%，约 5 音分）让最后一个合成点落在最后一个分析点上，段尾衔接更顺。
// 5. 每个合成点取时间上最近的分析点的颗粒（左右半窗长 = 到前/后分析点的距离），叠加后除以窗和（下限保护）。
// 6. 段首/段尾与原声交叉淡化：段首处 PSOLA 输出本来就等于原声；段尾（有声→无声）在最后一个分析点后半个周期内淡出。

public enum PSOLA {
    public static func shift(_ samples: [Float], sampleRate: Double, track: PitchTrack, targetHz: [Float]) -> [Float] {
        let n = samples.count
        // 帧间距（以本信号的样本计；轨迹采样率与信号不同时按比例换算）
        let trackRate = track.sampleRate > 0 ? track.sampleRate : sampleRate
        let hop = Double(track.hopSize) * sampleRate / trackRate
        let frames = min(track.frameCount, targetHz.count)
        guard n > 64, hop > 0, frames > 1, sampleRate > 1000 else { return samples }

        // 每帧原频率与 log2 比例
        var f0 = [Double](repeating: 0, count: frames)
        var lr = [Double](repeating: 0, count: frames)
        var anyModified = false
        for i in 0..<frames {
            let f = Double(track.frequencies[i])
            guard f.isFinite, f >= 30, f <= 3000 else { continue }
            f0[i] = f
            let t = Double(targetHz[i])
            if t.isFinite, t > 0 {
                let l = max(-1, min(1, log2(t / f)))
                if abs(l) > 1e-9 { lr[i] = l; anyModified = true }
            }
        }
        guard anyModified else { return samples }
        bridgeShortGaps(f0: &f0, lr: &lr, maxGap: 4)

        var out = samples
        samples.withUnsafeBufferPointer { xp in
            out.withUnsafeMutableBufferPointer { yp in
                var ctx = Context(x: xp, y: yp, fs: sampleRate, hop: hop, f0: f0, lr: lr)
                var i = 0
                while i < frames {
                    guard f0[i] > 0 else { i += 1; continue }
                    var j = i
                    var modified = false
                    while j < frames && f0[j] > 0 { if lr[j] != 0 { modified = true }; j += 1 }
                    if modified { ctx.processRun(frameStart: i, frameEnd: j) }
                    i = j
                }
            }
        }
        return out
    }

    /// ≤ maxGap 帧的无声空隙、两侧音高相差 < 4 个半音时桥接（音高按对数插值，比例线性插值）
    static func bridgeShortGaps(f0: inout [Double], lr: inout [Double], maxGap: Int) {
        let n = f0.count
        var i = 1
        while i < n {
            if f0[i] == 0 && f0[i - 1] > 0 {
                var j = i
                while j < n && f0[j] == 0 { j += 1 }
                if j < n && j - i <= maxGap {
                    let fa = f0[i - 1], fb = f0[j]
                    if abs(log2(fb / fa)) < 4.0 / 12 {
                        let la = lr[i - 1], lb = lr[j]
                        let span = Double(j - i + 1)
                        for k in i..<j {
                            let t = Double(k - i + 1) / span
                            f0[k] = fa * pow(fb / fa, t)
                            lr[k] = la + (lb - la) * t
                        }
                    }
                }
                i = j
            } else {
                i += 1
            }
        }
    }

    // MARK: - 每个有声段的处理

    struct Context {
        let x: UnsafeBufferPointer<Float>
        let y: UnsafeMutableBufferPointer<Float>
        let fs: Double
        let hop: Double
        let f0: [Double]
        let lr: [Double]
        var n: Int { x.count }
        var frames: Int { f0.count }

        // 动态规划参数
        static let ampWeight = 1.0
        static let periodWeight = 10.0
        static let minSpacing = 0.5
        static let maxSpacing = 2.0
        static let restartPenalty = 6.0
        /// 回到原声时允许的合成周期缩放（约 ±10 音分）
        static let maxPhaseScale = 0.006
        /// 有声段结尾对齐时允许的缩放（约 ±5 音分；只是锦上添花，所以更严）
        static let maxFreeEndScale = 0.003
        /// 窗和下限
        static let weightFloor = 0.08

        init(x: UnsafeBufferPointer<Float>, y: UnsafeMutableBufferPointer<Float>, fs: Double, hop: Double, f0: [Double], lr: [Double]) {
            self.x = x; self.y = y; self.fs = fs; self.hop = hop; self.f0 = f0; self.lr = lr
        }

        /// 样本位置处的原频率（帧间线性插值，限制在 [lo, hi) 帧内）
        func freq(at s: Double, lo: Int, hi: Int) -> Double {
            let u = s / hop
            if u <= Double(lo) { return f0[lo] }
            if u >= Double(hi - 1) { return f0[hi - 1] }
            let i = Int(u)
            let t = u - Double(i)
            return f0[i] + (f0[i + 1] - f0[i]) * t
        }

        func period(at s: Double, lo: Int, hi: Int) -> Double { fs / freq(at: s, lo: lo, hi: hi) }

        /// 样本位置处的 log2 比例（帧间线性插值）
        func logRatio(at s: Double) -> Double {
            let u = s / hop
            if u <= 0 { return lr[0] }
            if u >= Double(frames - 1) { return lr[frames - 1] }
            let i = Int(u)
            let t = u - Double(i)
            return lr[i] + (lr[i + 1] - lr[i]) * t
        }

        mutating func processRun(frameStart fa: Int, frameEnd fb: Int) {
            let s0 = max(0, Int((Double(fa) - 0.5) * hop))
            let s1 = min(n, Int((Double(fb - 1) + 0.5) * hop) + 1)
            guard s1 - s0 > 64 else { return }
            let marks = findMarks(s0: s0, s1: s1, fa: fa, fb: fb)
            let m = marks.count
            guard m >= 4 else { return }

            // 每个分析周期：是否被修改、平均比例
            var modified = [Bool](repeating: false, count: m - 1)
            var ratio = [Double](repeating: 1, count: m - 1)
            for j in 0..<(m - 1) {
                let ta = marks[j], tb = marks[j + 1]
                let ia = max(0, min(frames - 1, Int(floor(ta / hop))))
                let ib = max(0, min(frames - 1, Int(ceil(tb / hop))))
                var mod = false
                for f in ia...ib where lr[f] != 0 { mod = true; break }
                modified[j] = mod
                if mod {
                    let l = (logRatio(at: ta) + 4 * logRatio(at: 0.5 * (ta + tb)) + logRatio(at: tb)) / 6
                    ratio[j] = pow(2, max(-1, min(1, l)))
                }
            }

            // 把修改过的周期分成若干“修正段”，中间隔着足够长的不修区
            let medianPeriod = medianSpacing(marks)
            let minUnmodIntervals = max(6, Int(ceil(0.04 * fs / medianPeriod)))
            var subs: [(a: Int, b: Int)] = []   // 修改周期范围 [a, b)
            var j = 0
            while j < m - 1 {
                guard modified[j] else { j += 1; continue }
                let a = j
                var b = j + 1
                var k = b
                while k < m - 1 {
                    if modified[k] { b = k + 1; k += 1; continue }
                    var e = k
                    while e < m - 1 && !modified[e] { e += 1 }
                    if e < m - 1 && e - k < minUnmodIntervals { k = e; continue }   // 不修区太短：并入
                    break
                }
                subs.append((a, b))
                j = max(b, k)
            }

            var idx = 0
            while idx < subs.count {
                let js = max(0, subs[idx].a - 2)
                var jb = subs[idx].b
                var last = idx
                var plan: PhasePlan? = nil
                while true {
                    if jb + 3 > m - 1 { break }   // 后面没地方回到原声：自由结尾
                    if let p = phasePlan(modified: modified, ratio: ratio, from: js, to: jb) { plan = p; break }
                    if last + 1 < subs.count { last += 1; jb = subs[last].b; continue }
                    break
                }
                if let p = plan {
                    synthesize(marks: marks, modified: modified, ratio: ratio, js: js, jb: jb,
                               returnsToOriginal: true, alignIndex: jb, plan: p)
                } else {
                    // 自由结尾：尽量让最后一个合成点也落在最后一个分析点上，段尾与原声衔接更顺
                    let p = phasePlan(modified: modified, ratio: ratio, from: js, to: m - 1, maxScale: Context.maxFreeEndScale)
                    synthesize(marks: marks, modified: modified, ratio: ratio, js: js, jb: m - 1,
                               returnsToOriginal: false, alignIndex: p == nil ? nil : m - 1,
                               plan: p ?? PhasePlan(scale: 1, phase: 0))
                }
                idx = last + 1
            }
        }

        struct PhasePlan { var scale: Double; var phase: Double }

        /// 让 [from, to) 这些分析周期对应的合成周期数凑成整数：修改过的周期的比例统一乘 scale（|scale − 1| ≤ maxScale）
        func phasePlan(modified: [Bool], ratio: [Double], from js: Int, to jb: Int,
                       maxScale: Double = Context.maxPhaseScale) -> PhasePlan? {
            var cMod = 0.0, cUnmod = 0.0
            for q in js..<jb { if modified[q] { cMod += ratio[q] } else { cUnmod += 1 } }
            guard cMod > 0 else { return nil }
            let k = (cMod + cUnmod).rounded()
            let scale = (k - cUnmod) / cMod
            return abs(scale - 1) <= maxScale ? PhasePlan(scale: scale, phase: k) : nil
        }

        func medianSpacing(_ t: [Double]) -> Double {
            var d = [Double]()
            d.reserveCapacity(t.count)
            for i in 1..<t.count { d.append(t[i] - t[i - 1]) }
            d.sort()
            return d.isEmpty ? 200 : d[d.count / 2]
        }

        // MARK: 分析标记

        func findMarks(s0: Int, s1: Int, fa: Int, fb: Int) -> [Double] {
            // 段内频率统计
            var fs0 = [Double]()
            fs0.reserveCapacity(fb - fa)
            for i in fa..<fb { fs0.append(f0[i]) }
            fs0.sort()
            let fMed = fs0[fs0.count / 2]
            let fMin = fs0.first ?? fMed
            let pMax = fs / max(30, fMin)
            let pMed = fs / fMed

            let pad = Int(2 * pMax) + 256
            let lo = max(0, s0 - pad), hi = min(n, s1 + pad)
            let len = hi - lo
            guard len > 16 else { return [] }

            // 零相位带通：60 Hz 高通 + 约 4·f0 低通
            var z = [Float](repeating: 0, count: len)
            for i in 0..<len { z[i] = x[lo + i] }
            let lpHz = min(2500, max(900, 4 * fMed))
            Biquad2.highpass(60, fs: fs).filtfilt(&z)
            Biquad2.lowpass(lpHz, fs: fs).filtfilt(&z)

            // 局部包络（±pMed 内的最大绝对值），用于把峰值归一化
            let block = 32
            let nb = (len + block - 1) / block
            var bmax = [Float](repeating: 0, count: nb)
            for b in 0..<nb {
                var mx: Float = 0
                let e = min(len, (b + 1) * block)
                for i in (b * block)..<e { mx = max(mx, abs(z[i])) }
                bmax[b] = mx
            }
            let reach = Int(ceil(pMed / Double(block))) + 1
            var env = [Float](repeating: 0, count: nb)
            for b in 0..<nb {
                var mx: Float = 0
                for c in max(0, b - reach)...min(nb - 1, b + reach) { mx = max(mx, bmax[c]) }
                env[b] = mx
            }

            let cs = max(1, s0 - lo - Int(0.5 * period(at: Double(s0), lo: fa, hi: fb)))
            let ce = min(len - 1, s1 - lo + Int(0.5 * period(at: Double(s1), lo: fa, hi: fb)))
            guard ce - cs > 8 else { return [] }

            var best: (marks: [Double], cost: Double)? = nil
            for sign: Float in [1, -1] {
                if let r = dpMarks(z: z, env: env, block: block, cs: cs, ce: ce, lo: lo, sign: sign, fa: fa, fb: fb),
                   best == nil || r.cost < best!.cost {
                    best = r
                }
            }
            return best?.marks ?? []
        }

        /// 动态规划选峰：代价 = Σ 周期权重·ln²(间距/局部周期) − Σ 幅度（归一化峰值）
        func dpMarks(z: [Float], env: [Float], block: Int, cs: Int, ce: Int, lo: Int, sign: Float,
                     fa: Int, fb: Int) -> (marks: [Double], cost: Double)? {
            var pos = [Int]()
            var amp = [Double]()
            pos.reserveCapacity((ce - cs) / 8)
            amp.reserveCapacity((ce - cs) / 8)
            for i in cs..<ce {
                let v = sign * z[i]
                guard v > 0, v > sign * z[i - 1], v >= sign * z[i + 1] else { continue }
                let e = env[i / block]
                guard e > 0, v >= 0.15 * e else { continue }
                pos.append(i)
                amp.append(Double(v / e))
            }
            let c = pos.count
            guard c >= 3 else { return nil }

            var cost = [Double](repeating: .infinity, count: c)
            var prev = [Int](repeating: -1, count: c)
            var per = [Double](repeating: 0, count: c)
            for k in 0..<c { per[k] = period(at: Double(lo + pos[k]), lo: fa, hi: fb) }

            var poolPtr = 0
            var poolMin = Double.infinity
            var poolIdx = -1
            for jj in 0..<c {
                let tj = Double(pos[jj])
                let pj = per[jj]
                while poolPtr < jj && Double(pos[poolPtr]) < tj - Context.minSpacing * pj {
                    if cost[poolPtr] < poolMin { poolMin = cost[poolPtr]; poolIdx = poolPtr }
                    poolPtr += 1
                }
                var bestC = (tj - Double(cs) < 1.3 * pj) ? 0.0 : 2 * Context.restartPenalty
                var bp = -1
                var ii = jj - 1
                while ii >= 0 {
                    let d = tj - Double(pos[ii])
                    if d > Context.maxSpacing * pj { break }
                    if d >= Context.minSpacing * pj, cost[ii].isFinite {
                        let e = log(d / pj)
                        let cc = cost[ii] + Context.periodWeight * e * e
                        if cc < bestC { bestC = cc; bp = ii }
                    }
                    ii -= 1
                }
                if poolIdx >= 0, poolMin + Context.restartPenalty < bestC {
                    bestC = poolMin + Context.restartPenalty
                    bp = poolIdx
                }
                cost[jj] = bestC - Context.ampWeight * amp[jj]
                prev[jj] = bp
            }

            // 结尾：落在段尾一个周期多一点内的候选里代价最小的
            var endIdx = -1
            var endCost = Double.infinity
            for k in stride(from: c - 1, through: 0, by: -1) {
                if Double(ce - pos[k]) > 1.3 * per[k] { break }
                if cost[k] < endCost { endCost = cost[k]; endIdx = k }
            }
            if endIdx < 0 {
                for k in 0..<c where cost[k] < endCost { endCost = cost[k]; endIdx = k }
            }
            guard endIdx >= 0 else { return nil }

            var path = [Int]()
            var k = endIdx
            while k >= 0 { path.append(k); k = prev[k] }
            path.reverse()
            guard path.count >= 3 else { return nil }

            var marks = [Double]()
            marks.reserveCapacity(path.count)
            for k in path {
                let i = pos[k]
                // 抛物线插值到亚样本
                let ym = Double(sign * z[i - 1]), y0 = Double(sign * z[i]), yp = Double(sign * z[i + 1])
                let den = ym - 2 * y0 + yp
                var off = 0.0
                if den < 0 { off = max(-0.5, min(0.5, 0.5 * (ym - yp) / den)) }
                let t = Double(lo + i) + off
                if let lastT = marks.last, t <= lastT + 1 { continue }
                marks.append(t)
            }
            return (marks, endCost)
        }

        // MARK: 合成

        /// 合成从分析点 js 开始的修正段。returnsToOriginal：在 jb 之后交叉淡化回原声（jb 之后的周期都没修）；
        /// 否则一直做到有声段结尾。alignIndex：在这个分析点上合成相位必须是整数（合成点与分析点重合），
        /// 此前修改过的周期比例统一乘 plan.scale。
        func synthesize(marks t: [Double], modified: [Bool], ratio: [Double], js: Int, jb: Int,
                        returnsToOriginal aligned: Bool, alignIndex: Int?, plan: PhasePlan) {
            let m = t.count
            let jLast = aligned ? min(m - 1, jb + 3) : m - 1

            // 合成相位：Φ[j]（相对 js）
            var phi = [Double](repeating: 0, count: jLast - js + 1)
            for q in js..<jLast {
                let scaled = alignIndex.map { q < $0 } ?? false
                let inc = modified[q] ? (scaled ? plan.scale * ratio[q] : ratio[q]) : 1
                phi[q - js + 1] = phi[q - js] + inc
                if let ai = alignIndex, q + 1 == ai { phi[q - js + 1] = plan.phase }
            }

            // 每个分析点的半窗长
            func leftHalf(_ j: Int) -> Double { j > 0 ? t[j] - t[j - 1] : t[1] - t[0] }
            func rightHalf(_ j: Int) -> Double { j < m - 1 ? t[j + 1] - t[j] : t[m - 1] - t[m - 2] }

            let lastHalf = rightHalf(m - 1)
            let freeEndLimit = t[m - 1] + 0.75 * lastHalf
            let regionStart = max(0, Int(floor(t[js] - leftHalf(js))) - 1)
            let coverEnd = aligned ? t[jLast] + rightHalf(jLast) : freeEndLimit + 3 * lastHalf
            let regionEnd = min(n, Int(ceil(coverEnd)) + 2)
            guard regionEnd - regionStart > 4 else { return }
            let rl = regionEnd - regionStart

            var acc = [Double](repeating: 0, count: rl)
            var wsum = [Double](repeating: 0, count: rl)

            acc.withUnsafeMutableBufferPointer { ap in
                wsum.withUnsafeMutableBufferPointer { wp in
                    var seg = 0          // 当前所在的相位区间（相对 js）
                    var near = js        // 最近的分析点
                    var k = 0.0
                    let segCount = jLast - js
                    while true {
                        // 合成点时间
                        var ts: Double
                        while seg < segCount && phi[seg + 1] <= k { seg += 1 }
                        if seg < segCount {
                            let p0 = phi[seg], p1 = phi[seg + 1]
                            let ta = t[js + seg], tb = t[js + seg + 1]
                            ts = p1 > p0 ? ta + (k - p0) / (p1 - p0) * (tb - ta) : ta
                        } else {
                            // 已到最后一个分析点
                            if aligned {
                                if k > phi[segCount] + 1e-9 { break }
                                ts = t[jLast]
                            } else {
                                let rEnd = modified[m - 2] ? ratio[m - 2] : 1
                                ts = t[m - 1] + (k - phi[segCount]) * lastHalf / rEnd
                                if ts > freeEndLimit { break }
                            }
                        }
                        // 最近的分析点
                        while near + 1 < m && abs(t[near + 1] - ts) <= abs(t[near] - ts) { near += 1 }
                        addGrain(center: t[near], left: leftHalf(near), right: rightHalf(near),
                                 shift: Int((ts - t[near]).rounded()), base: regionStart, acc: ap, wsum: wp)
                        k += 1
                    }
                }
            }

            // 归一化并与原声交叉淡化
            let rampInStart = t[js] - 0.5 * leftHalf(js)
            let rampInEnd = t[js]
            let rampOutStart: Double, rampOutEnd: Double
            if aligned {
                rampOutStart = t[min(m - 1, jb + 1)]
                rampOutEnd = t[min(m - 1, jb + 2)]
            } else {
                rampOutStart = t[m - 1]
                rampOutEnd = t[m - 1] + 0.5 * lastHalf
            }
            var v = [Double](repeating: 0, count: rl)
            for o in 0..<rl { v[o] = acc[o] / max(wsum[o], Context.weightFloor) }
            // 变调都很小（< 0.25 个半音，自然修音的常见情况）时电平几乎不变，省掉这一步
            var maxSemis = 0.0
            let fLo = max(0, Int(Double(regionStart) / hop)), fHi = min(frames - 1, Int(Double(regionEnd) / hop) + 1)
            if fLo <= fHi { for f in fLo...fHi { maxSemis = max(maxSemis, abs(lr[f]) * 12) } }
            let gain = maxSemis >= 0.25 ? levelMatchGain(v, base: regionStart) : [Double](repeating: 1, count: rl)
            // 电平补偿的力度跟着变调量走：|变调| ≥ 2 个半音时完全补偿，越小越弱（小修正本来就几乎不改变电平）；
            // 不修的地方（比例 = 1）完全不补偿，保证那里仍与原声逐样本一致
            func gainMask(_ s: Double) -> Double {
                let semis = abs(logRatio(at: s)) * 12
                return semis <= 0 ? 0 : raisedCos(min(1, semis / 2))
            }
            for o in 0..<rl {
                let s = Double(regionStart + o)
                let wIn = s <= rampInStart ? 0 : (s >= rampInEnd ? 1 : raisedCos((s - rampInStart) / (rampInEnd - rampInStart)))
                let wOut = s <= rampOutStart ? 1 : (s >= rampOutEnd ? 0 : 1 - raisedCos((s - rampOutStart) / (rampOutEnd - rampOutStart)))
                let beta = min(wIn, wOut)
                guard beta > 0 else { continue }
                let idx = regionStart + o
                let orig = Double(y[idx])
                let gm = gainMask(s)
                let gv = gm > 0 ? (1 + gm * (gain[o] - 1)) * v[o] : v[o]
                y[idx] = Float(orig + beta * (gv - orig))
            }
        }

        /// 响度跟随：变调后的局部电平（约 30 ms 窗）对齐到原声同一位置的电平。
        /// 升调时颗粒重叠更多、彼此相位不一致，归一化后会变小声（升 7 个半音约 −4 dB），降调时略小声；
        /// 这里按原声的电平包络补回来（再平滑约 30 ms，增益限制在 ±6 dB），拖高/拖低的音听起来和原来一样响。
        /// 没修的地方 v 与原声逐样本相同，增益恰好为 1。
        func levelMatchGain(_ v: [Double], base: Int) -> [Double] {
            let rl = v.count
            var g = [Double](repeating: 1, count: rl)
            let half = max(16, Int(0.015 * fs))
            guard rl > 2 * half else { return g }
            var cx = [Double](repeating: 0, count: rl + 1), cv = [Double](repeating: 0, count: rl + 1)
            for o in 0..<rl {
                let xi = (base + o) < n ? Double(x[base + o]) : 0
                cx[o + 1] = cx[o] + xi * xi
                cv[o + 1] = cv[o] + v[o] * v[o]
            }
            let floorE = 1e-9 * Double(2 * half)     // 约 −90 dBFS：更小声的地方不调
            var raw = [Double](repeating: 1, count: rl)
            for o in 0..<rl {
                let a = max(0, o - half), b = min(rl, o + half + 1)
                let ex = cx[b] - cx[a], ev = cv[b] - cv[a]
                guard ex > floorE, ev > floorE else { continue }
                raw[o] = min(2, max(0.5, (ex / ev).squareRoot()))
            }
            var cg = [Double](repeating: 0, count: rl + 1)
            for o in 0..<rl { cg[o + 1] = cg[o] + raw[o] }
            for o in 0..<rl {
                let a = max(0, o - half), b = min(rl, o + half + 1)
                g[o] = (cg[b] - cg[a]) / Double(b - a)
            }
            return g
        }

        /// 把以 center 为中心的非对称 Hann 颗粒平移 shift 个样本后累加
        func addGrain(center c: Double, left l: Double, right r: Double, shift: Int, base: Int,
                      acc: UnsafeMutableBufferPointer<Double>, wsum: UnsafeMutableBufferPointer<Double>) {
            let rl = acc.count
            // 左半窗：m ∈ (c − l, c]
            var mStart = Int(floor(c - l)) + 1
            var mEnd = Int(floor(c))
            mStart = max(mStart, 0, -shift + base)
            mEnd = min(mEnd, n - 1, rl - 1 - shift + base)
            if mEnd >= mStart && l > 0 {
                let d = Double.pi / l
                var th = Double(mStart - 1) * d - c * d
                var cPrev = cos(th)
                th += d
                var cCur = cos(th)
                let k2 = 2 * cos(d)
                for mm in mStart...mEnd {
                    let w = 0.5 + 0.5 * cCur
                    let o = mm + shift - base
                    acc[o] += w * Double(x[mm])
                    wsum[o] += w
                    let cNext = k2 * cCur - cPrev
                    cPrev = cCur
                    cCur = cNext
                }
            }
            // 右半窗：m ∈ (c, c + r)
            var rStart = Int(floor(c)) + 1
            var rEnd = Int(ceil(c + r)) - 1
            rStart = max(rStart, 0, -shift + base)
            rEnd = min(rEnd, n - 1, rl - 1 - shift + base)
            if rEnd >= rStart && r > 0 {
                let d = Double.pi / r
                var th = Double(rStart - 1) * d - c * d
                var cPrev = cos(th)
                th += d
                var cCur = cos(th)
                let k2 = 2 * cos(d)
                for mm in rStart...rEnd {
                    let w = 0.5 + 0.5 * cCur
                    let o = mm + shift - base
                    acc[o] += w * Double(x[mm])
                    wsum[o] += w
                    let cNext = k2 * cCur - cPrev
                    cPrev = cCur
                    cCur = cNext
                }
            }
        }

        func raisedCos(_ u: Double) -> Double { 0.5 - 0.5 * cos(Double.pi * u) }
    }

    /// 简单的双二阶滤波器（Double 状态，零相位前后两遍）
    struct Biquad2 {
        var b0: Double, b1: Double, b2: Double, a1: Double, a2: Double

        static func lowpass(_ fc: Double, fs: Double, q: Double = 0.7071067811865476) -> Biquad2 {
            let w0 = 2 * Double.pi * min(fc, fs * 0.45) / fs
            let cw = cos(w0), alpha = sin(w0) / (2 * q)
            let a0 = 1 + alpha
            return Biquad2(b0: (1 - cw) / 2 / a0, b1: (1 - cw) / a0, b2: (1 - cw) / 2 / a0,
                           a1: -2 * cw / a0, a2: (1 - alpha) / a0)
        }

        static func highpass(_ fc: Double, fs: Double, q: Double = 0.7071067811865476) -> Biquad2 {
            let w0 = 2 * Double.pi * min(fc, fs * 0.45) / fs
            let cw = cos(w0), alpha = sin(w0) / (2 * q)
            let a0 = 1 + alpha
            return Biquad2(b0: (1 + cw) / 2 / a0, b1: -(1 + cw) / a0, b2: (1 + cw) / 2 / a0,
                           a1: -2 * cw / a0, a2: (1 - alpha) / a0)
        }

        func filtfilt(_ v: inout [Float]) {
            let m = v.count
            guard m > 0 else { return }
            v.withUnsafeMutableBufferPointer { p in
                var z1 = 0.0, z2 = 0.0
                for i in 0..<m {
                    let xi = Double(p[i])
                    let yv = b0 * xi + z1
                    z1 = b1 * xi - a1 * yv + z2
                    z2 = b2 * xi - a2 * yv
                    p[i] = Float(yv)
                }
                z1 = 0; z2 = 0
                for i in stride(from: m - 1, through: 0, by: -1) {
                    let xi = Double(p[i])
                    let yv = b0 * xi + z1
                    z1 = b1 * xi - a1 * yv + z2
                    z2 = b2 * xi - a2 * yv
                    p[i] = Float(yv)
                }
            }
        }
    }
}
