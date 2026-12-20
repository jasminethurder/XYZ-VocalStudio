import XCTest
import VocalPitch

final class B2_PSOLATests: XCTestCase {
    let fs = 44100.0

    /// 恒定比例：targetHz = f0·ratio
    func targets(_ track: PitchTrack, ratio: (Int) -> Double) -> [Float] {
        (0..<track.frameCount).map { i in
            let f = track.frequencies[i]
            return f > 0 ? Float(Double(f) * ratio(i)) : 0
        }
    }

    // MARK: 比例 = 1

    func testUnchangedIsBitExact() {
        let n = Int(fs * 1.5)
        let x = B2Support.saw(count: n, sampleRate: fs) { _ in 220 }
        let tr = B2Support.track(count: n, sampleRate: fs) { _ in 220 }
        // 全 0 = 不变
        XCTAssertEqual(PSOLA.shift(x, sampleRate: fs, track: tr, targetHz: [Float](repeating: 0, count: tr.frameCount)), x)
        // 目标 = 原频率
        XCTAssertEqual(PSOLA.shift(x, sampleRate: fs, track: tr, targetHz: tr.frequencies), x)
    }

    /// 比例极接近 1 但确实走了 PSOLA 合成：窗和互补，必须完美重建
    func testEngineReconstructsAtUnityRatio() {
        let n = Int(fs * 2)
        let vib: (Int) -> Double = { i in 200 * pow(2, 0.4 * sin(2 * .pi * 5.5 * Double(i) / 44100) / 12) }
        let x = B2Support.saw(count: n, sampleRate: fs, f0: vib)
        let tr = B2Support.track(count: n, sampleRate: fs, f0: vib)
        let y = PSOLA.shift(x, sampleRate: fs, track: tr, targetHz: targets(tr) { _ in 1.000002 })
        XCTAssertEqual(y.count, x.count)
        let err = B2Support.errorDb(y[...], x[...])
        B2Support.log("[B2] 比例≈1 重建误差 \(String(format: "%.1f", err)) dB")
        XCTAssertLessThan(err, -90)
    }

    // MARK: 音高准确度

    func testConstantShiftAccuracy() {
        let n = Int(fs * 2)
        for base in [150.0, 220.0, 420.0] {
            let x = B2Support.saw(count: n, sampleRate: fs) { _ in base }
            let tr = B2Support.track(count: n, sampleRate: fs) { _ in base }
            let inDiff = B2Support.maxAbsDiff(x[...])
            for r in [0.8, 0.95, 1.05, 1.26] {
                let y = PSOLA.shift(x, sampleRate: fs, track: tr, targetHz: targets(tr) { _ in r })
                XCTAssertEqual(y.count, n)
                XCTAssertFalse(y.contains { !$0.isFinite })
                let yin = B2Support.YIN(y, sampleRate: fs)
                var errs: [Double] = []
                var s = Int(0.2 * fs)
                while s < Int(1.8 * fs) {
                    let hz = yin.pitch(atSample: s)
                    if hz > 0 { errs.append(B2Support.cents(hz, base * r)) }
                    s += 512
                }
                let med = B2Support.median(errs)
                let medAbs = B2Support.median(errs.map { abs($0) })
                let outDiff = B2Support.maxAbsDiff(y[...])
                // 稳态段幅度起伏
                var levels: [Double] = []
                var b = Int(0.2 * fs)
                while b + 2205 < Int(1.8 * fs) { levels.append(20 * log10(B2Support.rms(y[b..<(b + 2205)]))); b += 2205 }
                let ripple = (levels.max() ?? 0) - (levels.min() ?? 0)
                B2Support.log("[B2] 锯齿 \(Int(base)) Hz × \(r)：音高偏差中位 \(String(format: "%.2f", med)) 音分（绝对中位 \(String(format: "%.2f", medAbs))），"
                      + "一阶差分最大 \(String(format: "%.3f", outDiff)) / 输入 \(String(format: "%.3f", inDiff))，50ms 电平起伏 \(String(format: "%.2f", ripple)) dB")
                XCTAssertGreaterThan(errs.count, 100)
                XCTAssertLessThan(abs(med), 5, "base \(base) ratio \(r)")
                XCTAssertLessThan(medAbs, 5, "base \(base) ratio \(r)")
                XCTAssertLessThanOrEqual(outDiff, 1.5 * inDiff, "base \(base) ratio \(r)")
                XCTAssertLessThan(ripple, 1.0, "base \(base) ratio \(r)")
            }
        }
    }

    /// 带颤音的锯齿：输出音高应逐帧 = 输入音高 × 比例（颤音保留）
    func testVibratoShiftAccuracy() {
        let n = Int(fs * 2.5)
        let vib: (Int) -> Double = { i in 247 * pow(2, 0.5 * sin(2 * .pi * 5.5 * Double(i) / 44100) / 12) }
        let x = B2Support.saw(count: n, sampleRate: fs, f0: vib)
        let tr = B2Support.track(count: n, sampleRate: fs, f0: vib)
        let yinIn = B2Support.YIN(x, sampleRate: fs)
        let inDiff = B2Support.maxAbsDiff(x[...])
        for r in [0.8, 0.95, 1.05, 1.26] {
            let y = PSOLA.shift(x, sampleRate: fs, track: tr, targetHz: targets(tr) { _ in r })
            let yinOut = B2Support.YIN(y, sampleRate: fs)
            var errs: [Double] = []
            var s = Int(0.2 * fs)
            while s < Int(2.3 * fs) {
                let a = yinIn.pitch(atSample: s), b = yinOut.pitch(atSample: s)
                if a > 0 && b > 0 { errs.append(B2Support.cents(b, a * r)) }
                s += 256
            }
            let medAbs = B2Support.median(errs.map { abs($0) })
            let med = B2Support.median(errs)
            let outDiff = B2Support.maxAbsDiff(y[...])
            B2Support.log("[B2] 颤音锯齿 × \(r)：逐帧偏差中位 \(String(format: "%.2f", med))，绝对中位 \(String(format: "%.2f", medAbs)) 音分；"
                  + "一阶差分 \(String(format: "%.3f", outDiff)) / \(String(format: "%.3f", inDiff))")
            XCTAssertGreaterThan(errs.count, 200)
            XCTAssertLessThan(medAbs, 5, "ratio \(r)")
            XCTAssertLessThanOrEqual(outDiff, 1.5 * inDiff, "ratio \(r)")
        }
    }

    /// 其他采样率（48k / 96k，hop 分别 256 / 512）
    func testOtherSampleRates() {
        for (rate, hop) in [(48000.0, 256), (96000.0, 512)] {
            let n = Int(rate * 1.5)
            let x = B2Support.saw(count: n, sampleRate: rate) { _ in 233 }
            let tr = B2Support.track(count: n, sampleRate: rate, hop: hop) { _ in 233 }
            let y = PSOLA.shift(x, sampleRate: rate, track: tr, targetHz: targets(tr) { _ in 1.06 })
            let yin = B2Support.YIN(y, sampleRate: rate)
            var errs: [Double] = []
            var s = Int(0.2 * rate)
            while s < Int(1.3 * rate) {
                let hz = yin.pitch(atSample: s)
                if hz > 0 { errs.append(B2Support.cents(hz, 233 * 1.06)) }
                s += hop
            }
            let med = B2Support.median(errs.map { abs($0) })
            B2Support.log("[B2] \(Int(rate)) Hz 采样率 × 1.06：音高偏差绝对中位 \(String(format: "%.2f", med)) 音分")
            XCTAssertGreaterThan(errs.count, 50)
            XCTAssertLessThan(med, 5)
            XCTAssertLessThanOrEqual(B2Support.maxAbsDiff(y[...]), 1.5 * B2Support.maxAbsDiff(x[...]))
        }
    }

    // MARK: 时间对齐、长度、过渡

    /// 一串音符（中间有静音），移调后长度相同、包络对齐
    func testLengthAndTimeAlignment() {
        let n = Int(fs * 3)
        let noteLen = Int(0.4 * fs), gap = Int(0.15 * fs)
        func f0(_ i: Int) -> Double {
            let k = i / (noteLen + gap), pos = i % (noteLen + gap)
            return pos < noteLen ? [196.0, 220, 247, 262, 294][k % 5] : 0
        }
        var x = B2Support.saw(count: n, sampleRate: fs, f0: { max(f0($0), 100) })
        for i in 0..<n {
            let pos = i % (noteLen + gap)
            if pos >= noteLen { x[i] = 0 } else {
                // 10 ms 起落
                let a = min(1, Double(pos) / 441, Double(noteLen - pos) / 441)
                x[i] *= Float(a)
            }
        }
        let tr = B2Support.track(count: n, sampleRate: fs, f0: f0)
        for r in [0.9, 1.12] {
            let y = PSOLA.shift(x, sampleRate: fs, track: tr, targetHz: targets(tr) { _ in r })
            XCTAssertEqual(y.count, x.count)
            // 5 ms 能量包络互相关
            let blk = 220
            let nb = n / blk
            let ex = (0..<nb).map { B2Support.rms(x[($0 * blk)..<(($0 + 1) * blk)]) }
            let ey = (0..<nb).map { B2Support.rms(y[($0 * blk)..<(($0 + 1) * blk)]) }
            var bestLag = 0
            var best = -Double.infinity
            for lag in -10...10 {
                var s = 0.0
                for i in 0..<nb where i + lag >= 0 && i + lag < nb { s += ex[i] * ey[i + lag] }
                if s > best { best = s; bestLag = lag }
            }
            B2Support.log("[B2] 时间对齐 × \(r)：包络互相关峰值在 \(bestLag) 块（每块 5 ms）")
            XCTAssertEqual(bestLag, 0)
            // 静音段仍是静音
            let silentMid = (noteLen + gap / 2)
            XCTAssertLessThan(B2Support.rms(y[(silentMid - 100)..<(silentMid + 100)]), 1e-6)
        }
    }

    /// 只修中间一段，前后不修的部分必须与原声一致；过渡处无爆音
    func testPartialCorrectionReturnsToOriginal() {
        let n = Int(fs * 3)
        let vib: (Int) -> Double = { i in 233 * pow(2, 0.3 * sin(2 * .pi * 5 * Double(i) / 44100) / 12) }
        let x = B2Support.saw(count: n, sampleRate: fs, f0: vib)
        let tr = B2Support.track(count: n, sampleRate: fs, f0: vib)
        // 0.5–1.4 s 修 +40 音分（50 ms 余弦渐入渐出），其余不修
        let tgt: [Float] = (0..<tr.frameCount).map { i in
            let t = Double(i * 256) / fs
            var w = 0.0
            if t > 0.5 && t < 1.4 {
                w = min(1, (t - 0.5) / 0.05, (1.4 - t) / 0.05)
                w = 0.5 - 0.5 * cos(.pi * w)
            }
            let cents = 40 * w
            return abs(cents) < 0.5 ? 0 : Float(Double(tr.frequencies[i]) * pow(2, cents / 1200))
        }
        let y = PSOLA.shift(x, sampleRate: fs, track: tr, targetHz: tgt)
        // 渐入从 0.5 s 开始、渐出到 1.4 s 结束：紧挨着的不修区就要与原声一致
        let pre = B2Support.errorDb(y[0..<Int(0.499 * fs)], x[0..<Int(0.499 * fs)])
        let post = B2Support.errorDb(y[Int(1.41 * fs)..<n], x[Int(1.41 * fs)..<n])
        let inDiff = B2Support.maxAbsDiff(x[...])
        let outDiff = B2Support.maxAbsDiff(y[...])
        // 中间段的音高
        let yinIn = B2Support.YIN(x, sampleRate: fs), yinOut = B2Support.YIN(y, sampleRate: fs)
        var errs: [Double] = []
        var s = Int(0.65 * fs)
        while s < Int(1.25 * fs) {
            let a = yinIn.pitch(atSample: s), b = yinOut.pitch(atSample: s)
            if a > 0 && b > 0 { errs.append(B2Support.cents(b, a) - 40) }
            s += 256
        }
        let med = B2Support.median(errs.map { abs($0) })
        B2Support.log("[B2] 局部修音：修正前段误差 \(String(format: "%.1f", pre)) dB，修正后段误差 \(String(format: "%.1f", post)) dB，"
              + "中段音高偏差 \(String(format: "%.2f", med)) 音分，一阶差分 \(String(format: "%.3f", outDiff)) / \(String(format: "%.3f", inDiff))")
        XCTAssertLessThan(pre, -90)
        XCTAssertLessThan(post, -90)
        XCTAssertLessThan(med, 12)   // 回到原声需要把合成周期凑整，允许约 10 音分的整体缩放
        XCTAssertLessThanOrEqual(outDiff, 1.5 * inDiff)
    }

    /// 有声/无声交界：噪声段原样通过
    func testUnvoicedPassesThrough() {
        let n = Int(fs * 2)
        var rng = SystemRandomNumberGenerator()
        var x = B2Support.saw(count: n, sampleRate: fs) { _ in 200 }
        for i in Int(0.8 * fs)..<Int(1.2 * fs) { x[i] = Float.random(in: -0.1...0.1, using: &rng) }
        let tr = B2Support.track(count: n, sampleRate: fs) { i in (i > Int(0.8 * fs) && i < Int(1.2 * fs)) ? 0 : 200 }
        let y = PSOLA.shift(x, sampleRate: fs, track: tr, targetHz: targets(tr) { _ in 1.1 })
        let a = Int(0.85 * fs), b = Int(1.15 * fs)
        let err = B2Support.errorDb(y[a..<b], x[a..<b])
        B2Support.log("[B2] 清音段误差 \(String(format: "%.1f", err)) dB")
        XCTAssertLessThan(err, -90)
        XCTAssertFalse(y.contains { !$0.isFinite })
    }

    /// 比例逐渐变化（滑音式修正）也不产生爆音、音高跟随
    func testGlidingRatioNoClicks() {
        let n = Int(fs * 2)
        let x = B2Support.saw(count: n, sampleRate: fs) { _ in 180 }
        let tr = B2Support.track(count: n, sampleRate: fs) { _ in 180 }
        let y = PSOLA.shift(x, sampleRate: fs, track: tr, targetHz: targets(tr) { i in
            pow(2, (Double(i) / Double(tr.frameCount) * 600 - 300) / 1200)
        })
        let inDiff = B2Support.maxAbsDiff(x[...])
        let outDiff = B2Support.maxAbsDiff(y[...])
        let yin = B2Support.YIN(y, sampleRate: fs)
        var errs: [Double] = []
        for f in stride(from: 40, to: tr.frameCount - 40, by: 4) {
            let hz = yin.pitch(atSample: f * 256)
            let want = 180 * pow(2, (Double(f) / Double(tr.frameCount) * 600 - 300) / 1200)
            if hz > 0 { errs.append(abs(B2Support.cents(hz, want))) }
        }
        let med = B2Support.median(errs)
        B2Support.log("[B2] 滑动比例：音高偏差中位 \(String(format: "%.2f", med)) 音分，一阶差分 \(String(format: "%.3f", outDiff)) / \(String(format: "%.3f", inDiff))")
        XCTAssertLessThan(med, 5)
        XCTAssertLessThanOrEqual(outDiff, 1.5 * inDiff)
    }
}
