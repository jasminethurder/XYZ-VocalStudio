import Foundation
import Accelerate

// 【B1 负责】换气声检测：乐句之间的无声（非有声）段里，有一定能量、类噪声（谱平坦度高）、时长约 0.1–0.8 s、
// 紧挨着下一句开头的区间。不能把句中的清辅音（s/sh/x 等，短且高频集中、紧贴有声帧）当成换气。
//
// 做法：
// 1. 找乐句间隙：连续无声 ≥ 120 ms（开头第一句之前的空白也算；最后一句之后不算，后面没有句子）。
// 2. 间隙内逐帧（hop 与音高轨一致，1024 点 Hann 窗 FFT）算：电平、谱平坦度（500 Hz–8 kHz）、
//    2 kHz 以上能量占比、谱重心。
// 3. “核心”换气帧：电平比整首有声电平低 10–45 dB、明显高于间隙底噪、类噪声（平坦度或高频占比够高），
//    谱重心 1–4.8 kHz（清辅音 s/sh/x 能量集中在 4–9 kHz，重心更高）。
//    间隙里和唱歌差不多响的帧（没检出音高的唱句、响的辅音）视为“句子事件”，不算换气。
// 4. 核心帧连成区间（合并 ≤ 60 ms 的间隔，但中间电平深掉的不合并），再向两边“滞回”扩展：吸气尾巴常带元音色彩、
//    高频变少，但电平还在——只要电平不比区间低 12 dB 以上、不太响、重心不太高就并进来（每边最多 100 ms）。
// 5. 区间检查：时长 0.12–0.8 s；整体重心、高频占比像换气；结束点离下一句（或下一个响的事件）≤ 200 ms；
//    紧贴有声帧且很短（< 60 ms）的排除。每个间隙最多取一个（得分最高的）。
// 6. 两端各外扩约 15 ms，但不进入有声帧。

public enum BreathDetector {
    public static func detect(samples: [Float], sampleRate: Double, track: PitchTrack) -> [BreathRegion] {
        let n = track.frameCount
        guard n > 2, sampleRate > 0, !samples.isEmpty, track.hopSize > 0 else { return [] }
        let p = Params(track: track)

        // 整首有声电平（能量平均）
        guard let activeDb = activeLevel(track) else { return [] }

        // 乐句间隙
        let gaps = phraseGaps(track, minFrames: p.minGapFrames)
        guard !gaps.isEmpty else { return [] }

        let analyzer = SpectralFeatures(sampleRate: sampleRate, windowSize: p.fftSize)
        var regions: [BreathRegion] = []

        for gap in gaps {
            if let r = detectInGap(gap, samples: samples, track: track, analyzer: analyzer, activeDb: activeDb, p: p) {
                regions.append(r)
            }
        }
        return regions
    }

    static func detectInGap(_ gap: (start: Int, end: Int), samples: [Float], track: PitchTrack,
                            analyzer: SpectralFeatures, activeDb: Float, p: Params) -> BreathRegion? {
        let hop = track.hopSize
        let fd = track.frameDuration
        let len = gap.end - gap.start
        var feats: [Frame] = []
        feats.reserveCapacity(len)
        for i in gap.start..<gap.end {
            var f = analyzer.analyze(samples, center: i * hop)
            f.rmsDb = track.rmsDb[i]
            feats.append(f)
        }
        // 间隙底噪：低分位电平
        let sortedLv = feats.map(\.rmsDb).sorted()
        let floorDb = sortedLv[min(sortedLv.count - 1, sortedLv.count / 10)]
        let minLevel = max(activeDb - p.maxBelowActive, floorDb + p.aboveFloor)
        let maxLevel = activeDb - p.minBelowActive
        let loudLevel = activeDb - p.loudBelowActive

        // 核心帧
        var core = [Bool](repeating: false, count: len)
        for k in 0..<len {
            let f = feats[k]
            guard f.rmsDb >= minLevel, f.rmsDb <= maxLevel else { continue }
            let noisy = f.flatness >= p.minFlatness || f.highRatio >= p.minHighRatio
            if noisy && f.centroid >= p.minCentroid && f.centroid <= p.maxCentroid { core[k] = true }
        }
        // 连成区间；相距 ≤ 60 ms 的合并——但中间电平掉得很深（> 15 dB）的不合并（那是两件事，比如换气 + 下一字的辅音）
        var runs: [(Int, Int)] = []
        var k = 0
        while k < len {
            if core[k] {
                var j = k
                while j < len && core[j] { j += 1 }
                if let last = runs.last, k - last.1 <= p.mergeFrames {
                    let lvA = median(feats[last.0..<last.1].map(\.rmsDb))
                    let lvB = median(feats[k..<j].map(\.rmsDb))
                    var dip: Float = 0
                    for q in last.1..<k { dip = min(dip, feats[q].rmsDb - min(lvA, lvB)) }
                    if dip >= -p.maxMergeDip {
                        runs[runs.count - 1].1 = j
                    } else {
                        runs.append((k, j))
                    }
                } else {
                    runs.append((k, j))
                }
                k = j
            } else {
                k += 1
            }
        }
        guard !runs.isEmpty else { return nil }

        var best: (start: Int, end: Int, score: Float, conf: Float)? = nil
        for run in runs {
            // 滞回扩展
            let runLevel = median(feats[run.0..<run.1].map(\.rmsDb))
            let extLevel = max(minLevel - 3, runLevel - p.extendBelowRun)
            func extendable(_ q: Int) -> Bool {
                let f = feats[q]
                return f.rmsDb >= extLevel && f.rmsDb <= maxLevel
                    && f.centroid >= p.minExtendCentroid && f.centroid <= p.maxCentroid
            }
            var a = run.0, b = run.1
            var steps = 0
            while a > 0 && steps < p.extendFrames && extendable(a - 1) { a -= 1; steps += 1 }
            steps = 0
            while b < len && steps < p.extendFrames && extendable(b) { b += 1; steps += 1 }

            // 只保留离区间峰值电平 13 dB 以内的部分（去掉前面拖着的底噪）
            let levels = feats[a..<b].map(\.rmsDb).sorted()
            let peak = levels[min(levels.count - 1, Int(Double(levels.count - 1) * 0.9))]
            while a < b && feats[a].rmsDb < peak - p.trimBelowPeak { a += 1 }
            while b > a && feats[b - 1].rmsDb < peak - p.trimBelowPeak { b -= 1 }
            // 两端像齿音（重心很高）的帧去掉
            while a < b && feats[a].centroid > p.maxRegionCentroid { a += 1 }
            while b > a && feats[b - 1].centroid > p.maxRegionCentroid { b -= 1 }
            // 太长的只留靠近下一句的那一段
            if b - a > p.maxFrames { a = b - p.maxFrames }

            let dur = Double(b - a) * fd
            guard dur >= p.minDuration else { continue }
            // 下一句（有声帧或间隙里很响的帧）的位置
            // 响的帧，或电平不低、谱很“尖”（有音调）的帧——没检出音高的起音/哼鸣——都算下一句开始
            var next = len
            for q in b..<len {
                let f = feats[q]
                if f.rmsDb > loudLevel || (f.flatness < p.tonalFlatness && f.rmsDb > activeDb - p.tonalBelowActive) {
                    next = q
                    break
                }
            }
            let distToNext = Double(next - b) * fd
            guard distToNext <= p.maxDistToNext else { continue }
            let touchesPrev = Double(a) * fd <= p.touchSeconds && gap.start > 0
            let touchesNext = distToNext <= p.touchSeconds
            // 填满两个字之间短间隙的噪声：多半是清辅音（s/sh/x/h）
            if touchesPrev && touchesNext && dur < p.shortGapConsonantDuration { continue }
            // 区间整体特征
            let slice = feats[a..<b]
            let medCentroid = median(slice.map(\.centroid))
            let medHigh = median(slice.map(\.highRatio))
            let medFlat = median(slice.map(\.flatness))
            let medLevel = median(slice.map(\.rmsDb))
            guard medCentroid >= p.minRegionCentroid, medCentroid <= p.maxRegionCentroid,
                  medHigh <= p.maxRegionHighRatio else { continue }
            // 高频特别集中的（像 sh/x）要求更安静一些
            let belowActive = medHigh > 0.85 ? p.minRegionBelowActiveBright : p.minRegionBelowActive
            guard medLevel <= activeDb - belowActive else { continue }

            // 置信度：类噪声程度、电平适中、时长适中
            let flatScore = min(1, max(0, (medFlat - 0.05) / 0.2))
            let lvlScore = min(1, max(0, (medLevel - minLevel) / 15))
            let durScore: Float = (dur >= 0.15 && dur <= 0.6) ? 1 : 0.75
            let conf = min(1, max(0.05, (0.35 + 0.35 * flatScore + 0.3 * lvlScore) * durScore))
            let score = conf * Float(dur)
            if best == nil || score > best!.score { best = (a, b, score, conf) }
        }
        guard let pick = best else { return nil }

        // 帧 → 样本（帧中心 ± 半个 hop），两端外扩一点，但不碰到有声帧
        let firstFrame = gap.start + pick.start
        let lastFrame = gap.start + pick.end - 1
        let lowLimit = max(0, gap.start * hop - hop / 2)
        let highLimit = gap.end * hop - hop
        var s0 = firstFrame * hop - hop / 2 - p.padSamples
        var s1 = lastFrame * hop + hop / 2 + p.padSamples
        s0 = max(lowLimit, s0)
        s1 = min(samples.count, min(highLimit, s1))
        guard s1 - s0 >= Int(p.minDuration * 0.8 * track.sampleRate) else { return nil }
        return BreathRegion(startSample: s0, endSample: s1, confidence: pick.conf)
    }

    static func median(_ v: [Float]) -> Float {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[s.count / 2]
    }

    /// 把换气区间衰减 reductionDb（两端 15–25 ms 余弦渐变），返回新数组
    public static func apply(_ samples: [Float], sampleRate: Double, breaths: [BreathRegion], reductionDb: Double) -> [Float] {
        guard reductionDb > 0, !breaths.isEmpty, !samples.isEmpty, sampleRate > 0 else { return samples }
        var out = samples
        let fade = max(1, Int(0.02 * sampleRate))
        out.withUnsafeMutableBufferPointer { y in
            for b in breaths {
                let s0 = max(0, min(y.count, b.startSample))
                let s1 = max(s0, min(y.count, b.endSample))
                let len = s1 - s0
                guard len > 1 else { continue }
                // 置信度低的区间少减一些（≥ 0.5 时按设定值减满）
                let amount = reductionDb * min(1, 0.5 + Double(max(0, b.confidence)))
                let g = Float(pow(10, -amount / 20))
                let f = min(fade, len / 2)
                for i in 0..<len {
                    let w: Float   // 0 = 不变，1 = 全衰减
                    if i < f {
                        w = Float(0.5 - 0.5 * cos(Double.pi * Double(i) / Double(f)))
                    } else if i >= len - f {
                        w = Float(0.5 - 0.5 * cos(Double.pi * Double(len - 1 - i) / Double(f)))
                    } else {
                        w = 1
                    }
                    y[s0 + i] *= 1 + (g - 1) * w
                }
            }
        }
        return out
    }

    // MARK: - 内部

    struct Params {
        let minGapFrames: Int
        let fftSize: Int
        let maxBelowActive: Float = 45    // 换气电平不低于有声电平 − 45 dB
        let minBelowActive: Float = 5     // 单帧不超过有声电平 − 5 dB（有的换气声很响）
        let loudBelowActive: Float = 12   // 间隙里高于有声电平 − 12 dB 且在换气区间之后的帧视为下一句开始
        let tonalFlatness: Float = 0.03
        let tonalBelowActive: Float = 22
        let minExtendCentroid: Float = 700
        let aboveFloor: Float = 6         // 比间隙底噪高 6 dB 以上
        let minFlatness: Float = 0.1
        let minHighRatio: Float = 0.3
        let minCentroid: Float = 1000     // Hz
        let maxCentroid: Float = 4800     // Hz；清辅音 s/sh/x 的重心一般更高
        let extendBelowRun: Float = 12
        let trimBelowPeak: Float = 13
        let maxMergeDip: Float = 15
        let minRegionCentroid: Float = 1200
        let maxRegionCentroid: Float = 4200
        let maxRegionHighRatio: Float = 0.98
        let minRegionBelowActive: Float = 6
        let minRegionBelowActiveBright: Float = 9
        let mergeFrames: Int
        let extendFrames: Int
        let maxFrames: Int
        let minDuration = 0.12
        let maxDuration = 0.8
        let maxDistToNext = 0.2
        let shortGapConsonantDuration = 0.18
        let touchSeconds = 0.05
        let padSamples: Int

        init(track: PitchTrack) {
            let fd = max(track.frameDuration, 1e-9)
            minGapFrames = max(2, Int((0.12 / fd).rounded()))
            fftSize = track.sampleRate > 50_000 ? 2048 : 1024
            mergeFrames = max(1, Int((0.06 / fd).rounded()))
            extendFrames = max(1, Int((0.1 / fd).rounded()))
            maxFrames = max(2, Int((maxDuration / fd).rounded()))
            padSamples = Int(0.015 * track.sampleRate)
        }
    }

    struct Frame {
        var rmsDb: Float = -120
        var flatness: Float = 0
        var highRatio: Float = 0
        var centroid: Float = 0
    }

    static func activeLevel(_ track: PitchTrack) -> Float? {
        var acc = 0.0, cnt = 0
        for i in 0..<track.frameCount where track.isVoiced(i) {
            acc += pow(10, Double(track.rmsDb[i]) / 10)
            cnt += 1
        }
        guard cnt > 0, acc > 0 else { return nil }
        return Float(10 * log10(acc / Double(cnt)))
    }

    /// 乐句间隙：[start, end)，end 是下一句第一个有声帧。只保留 ≥ minFrames 且后面还有有声帧的
    static func phraseGaps(_ track: PitchTrack, minFrames: Int) -> [(start: Int, end: Int)] {
        var gaps: [(start: Int, end: Int)] = []
        let n = track.frameCount
        var i = 0
        while i < n {
            if !track.isVoiced(i) {
                var j = i
                while j < n && !track.isVoiced(j) { j += 1 }
                if j < n && j - i >= minFrames { gaps.append((i, j)) }
                i = j
            } else {
                i += 1
            }
        }
        return gaps
    }

    /// 单帧频谱特征（Hann 窗 FFT）
    final class SpectralFeatures {
        let n: Int
        let log2n: vDSP_Length
        let setup: FFTSetup
        let sampleRate: Double
        var window: [Float]
        var buf: [Float]
        var re: [Float]
        var im: [Float]
        var power: [Float]
        let binLo: Int, binHi: Int, binHigh: Int, binMin: Int, binMax: Int

        init(sampleRate: Double, windowSize: Int) {
            n = windowSize
            var l = 0
            while (1 << l) < n { l += 1 }
            log2n = vDSP_Length(l)
            setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
            self.sampleRate = sampleRate
            window = [Float](repeating: 0, count: n)
            vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
            buf = [Float](repeating: 0, count: n)
            re = [Float](repeating: 0, count: n / 2)
            im = [Float](repeating: 0, count: n / 2)
            power = [Float](repeating: 0, count: n / 2)
            let binHz = sampleRate / Double(windowSize)
            let half = windowSize / 2
            func bin(_ hz: Double) -> Int { max(1, min(half - 1, Int((hz / binHz).rounded()))) }
            binLo = bin(500)       // 平坦度频带
            binHi = bin(8000)
            binHigh = bin(2000)    // 中高频占比分界
            binMin = bin(100)      // 总能量下限
            binMax = bin(min(16000, sampleRate * 0.45))
        }

        deinit { vDSP_destroy_fftsetup(setup) }

        func analyze(_ x: [Float], center: Int) -> Frame {
            let s0 = center - n / 2
            let count = x.count
            x.withUnsafeBufferPointer { xp in
                for k in 0..<n {
                    let j = s0 + k
                    buf[k] = (j >= 0 && j < count) ? xp[j] * window[k] : 0
                }
            }
            re.withUnsafeMutableBufferPointer { rp in
                im.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    buf.withUnsafeBufferPointer { bp in
                        bp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { cp in
                            vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(n / 2))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    ip[0] = 0
                    power.withUnsafeMutableBufferPointer { pp in
                        vDSP_zvmags(&split, 1, pp.baseAddress!, 1, vDSP_Length(n / 2))
                    }
                }
            }
            var f = Frame()
            // 平坦度（几何均值 / 算术均值），加一个很小的底防止 log(0)
            var logSum = 0.0, linSum = 0.0
            for b in binLo...binHi {
                let v = Double(power[b]) + 1e-20
                logSum += log(v)
                linSum += v
            }
            let cnt = Double(binHi - binLo + 1)
            f.flatness = linSum > 1e-18 ? Float(exp(logSum / cnt) / (linSum / cnt)) : 0
            var total = 0.0, high = 0.0, moment = 0.0
            let binHz = sampleRate / Double(n)
            for b in binMin...binMax {
                let v = Double(power[b])
                total += v
                if b >= binHigh { high += v }
                moment += v * Double(b) * binHz
            }
            if total > 1e-18 {
                f.highRatio = Float(high / total)
                f.centroid = Float(moment / total)
            }
            return f
        }
    }
}
