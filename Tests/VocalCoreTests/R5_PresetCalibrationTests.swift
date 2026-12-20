import XCTest
@testable import VocalCore
import VocalDSP
import VocalPitch

/// R5：内置预设在用户真实录音上的校准结果（见 Presets.swift 开头的说明）的回归测试。
/// 真实录音不进仓库，这里用 EQ 响应和合成信号锁住校准时确定的“方向”和关系：
/// 温润贴耳不再发闷、齿音靠动态控制而不是靠把高频整体压暗、压缩变轻、各预设彼此拉开且都不刺耳、湿声比的排序。
final class R5_PresetCalibrationTests: XCTestCase {
    let sr = 44100.0

    // MARK: - 工具

    private func preset(_ id: String) throws -> Preset {
        try XCTUnwrap(PresetLibrary.preset(id: id), "缺少预设 \(id)")
    }

    /// EQ 在 [lo, hi] Hz 上的平均响应（dB，对数等距取 48 个点）
    private func eqAverage(_ eq: EQSettings, _ lo: Double, _ hi: Double) -> Double {
        let n = 48
        let fs = (0..<n).map { lo * pow(hi / lo, Double($0) / Double(n - 1)) }
        let r = eq.responseDb(at: fs, sampleRate: sr)
        return r.reduce(0, +) / Double(n)
    }

    /// 相对 500–1600 Hz 的频带响应
    private func relBand(_ eq: EQSettings, _ lo: Double, _ hi: Double) -> Double {
        eqAverage(eq, lo, hi) - eqAverage(eq, 500, 1600)
    }

    /// 简单的确定性噪声
    private struct LCG {
        var s: UInt64
        mutating func next() -> Double {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Double((s >> 11) & ((1 << 53) - 1)) / Double(1 << 53) * 2 - 1
        }
    }

    /// 手机录音式的“偏暗”元音：f0 约 220 Hz，谐波到 11 kHz，700 Hz 以下平、以上 −15 dB/倍频程。
    /// 与用户真实录音（inputTrim 后）元音帧的统计一致：5–10 kHz 占比约 −40 dB、2–5 kHz 约 −26 dB、
    /// 齿音控制侧链（4.3 kHz 高通）比全频低约 30 dB。
    private func vowel(count: Int, f0: Double = 220) -> [Double] {
        var v = [Double](repeating: 0, count: count)
        for i in v.indices {
            let t = Double(i) / sr
            let f = f0 * (1 + 0.006 * sin(2 * .pi * 5.5 * t))
            var s = 0.0
            var h = 1
            while Double(h) * f0 < 11000 {
                let fh = Double(h) * f0
                let amp = fh < 700 ? 1.0 : pow(700 / fh, 2.5)
                s += amp * sin(2 * .pi * f * Double(h) * t + Double(h))
                h += 1
            }
            v[i] = s
        }
        return v
    }

    /// 元音 + 齿音（5–10 kHz 噪声）。电平按 inputTrim 后的歌唱电平设计（真实录音：元音帧中位 −19.7 dBFS、齿音帧 −28.4 dBFS）。
    /// 返回信号，以及元音段、齿音段的样本范围。
    private func vowelAndSibilant(vowelRMSDb: Double = -20, sibilantRMSDb: Double = -27)
        -> (x: [Float], vowel: Range<Int>, sibilant: Range<Int>) {
        let n = Int(3.0 * sr)
        var x = [Float](repeating: 0, count: n)
        let vowel = Int(0.2 * sr)..<Int(1.6 * sr)
        let sib = Int(1.9 * sr)..<Int(2.15 * sr)
        let v = self.vowel(count: vowel.count)
        // 齿音：白噪声经 5–10 kHz 带通（两级二阶）
        var rng = LCG(s: 12345)
        let noise = filtered((0..<sib.count).map { _ in rng.next() },
                             [BiquadCoefficients.highPass(frequency: 5000, q: 0.707, sampleRate: sr),
                              BiquadCoefficients.highPass(frequency: 5000, q: 0.707, sampleRate: sr),
                              BiquadCoefficients.lowPass(frequency: 10000, q: 0.707, sampleRate: sr)])
        func place(_ seg: [Double], _ range: Range<Int>, rmsDb: Double, fadeSeconds: Double) {
            let rms = sqrt(seg.map { $0 * $0 }.reduce(0, +) / Double(max(1, seg.count)))
            let g = pow(10, rmsDb / 20) / max(rms, 1e-12)
            let fade = Int(fadeSeconds * sr)
            for (k, i) in range.enumerated() {
                let e = min(1, Double(min(k, range.count - 1 - k)) / Double(max(1, fade)))
                x[i] = Float(seg[k] * g * e)
            }
        }
        place(v, vowel, rmsDb: vowelRMSDb, fadeSeconds: 0.05)
        place(noise, sib, rmsDb: sibilantRMSDb, fadeSeconds: 0.01)
        return (x, vowel, sib)
    }

    /// 只渲染人声（带效果），关掉响度标准化和限幅，可选关掉空间效果；输出截到输入长度
    private func renderVocal(_ x: [Float], _ s: MixSettings, spaces: Bool = true, deEsser: Bool? = nil) -> [[Float]] {
        var m = s
        m.master.normalize = false
        m.master.limiterEnabled = false
        if !spaces {
            m.vocal.room.enabled = false
            m.vocal.reverb.enabled = false
            m.vocal.delay.enabled = false
        }
        if let d = deEsser { m.vocal.deEsser.enabled = d }
        let r = MixRenderer.render(vocal: x, backing: nil, sampleRate: sr, settings: m, content: .vocalWithEffects)
        return r.audio.channels.map { Array($0.prefix(x.count)) }
    }

    /// 二阶滤波器级联（直接 II 型转置）
    private func filtered(_ x: [Double], _ stages: [BiquadCoefficients]) -> [Double] {
        var y = x
        for c in stages {
            var z1 = 0.0, z2 = 0.0
            for i in y.indices {
                let inp = y[i]
                let out = c.b0 * inp + z1
                z1 = c.b1 * inp - c.a1 * out + z2
                z2 = c.b2 * inp - c.a2 * out
                y[i] = out
            }
        }
        return y
    }

    /// 某段样本在 [lo, hi] Hz 内的能量（dB）：整条先过 4 阶高通 + 2 阶低通，再算该段的均方
    private func bandEnergyDb(_ chans: [[Float]], _ range: Range<Int>, lo: Double, hi: Double) -> Double {
        let stages = [BiquadCoefficients.highPass(frequency: lo, q: 0.707, sampleRate: sr),
                      BiquadCoefficients.highPass(frequency: lo, q: 0.707, sampleRate: sr),
                      BiquadCoefficients.lowPass(frequency: hi, q: 0.707, sampleRate: sr)]
        var e = 0.0, c = 0
        for ch in chans {
            let y = filtered(ch.map(Double.init), stages)
            for i in range { e += y[i] * y[i] }
            c += range.count
        }
        return 10 * log10(max(e / Double(max(1, c)), 1e-30))
    }

    private func rmsDb(_ chans: [[Float]], _ range: Range<Int>? = nil) -> Double {
        var e = 0.0, c = 0
        for ch in chans {
            let r = range ?? 0..<ch.count
            for i in r { e += Double(ch[i]) * Double(ch[i]) }
            c += r.count
        }
        return 10 * log10(max(e / Double(max(1, c)), 1e-30))
    }

    // MARK: - 1. EQ 与音色匹配兼容

    /// 音色匹配（ToneMatch.adjustedEQ）会把增益夹在 EQ 的 ±18 dB；音色匹配的补偿最多 ±6 dB，预设增益不超过 12 dB 才不会被削掉。
    func testPresetEQGainsFitToneMatchRange() {
        for p in PresetLibrary.builtIn {
            for b in p.mix.vocal.eq.bands {
                XCTAssertLessThanOrEqual(abs(b.gainDb), 12, "\(p.id) \(b.label) 增益 \(b.gainDb) 超出音色匹配的范围")
            }
        }
    }

    /// 很小的补偿只应该让 EQ 小幅变化（之前若预设增益超过 12 dB，这里会突然少掉好几 dB）
    func testSmallToneMatchCompensationOnlyNudgesPresetEQ() {
        let comp = ToneMatch.centers.map { $0 > 3000 ? 0.4 : 0.2 }
        for p in PresetLibrary.builtIn where p.mix.vocal.eq.bands.contains(where: { $0.gainDb != 0 }) {
            let adj = ToneMatch.adjustedEQ(p.mix.vocal.eq, compensation: comp, sampleRate: sr)
            for (a, b) in zip(adj.bands, p.mix.vocal.eq.bands) {
                XCTAssertLessThan(abs(a.gainDb - b.gainDb), 1.0, "\(p.id) \(b.label)：\(b.gainDb) → \(a.gainDb)")
            }
        }
    }

    // MARK: - 2. 温润贴耳：高频补足，不再发闷

    /// 上一版温润贴耳 4 kHz 以上比用户最喜欢的成品暗约 1.7–2 dB（元音更暗 6–9 dB），校准后 EQ 的高频提升要明显更多。
    func testWarmIntimateHighFrequencyLiftIsCalibrated() throws {
        let warm = try preset("warm-intimate").mix.vocal.eq
        // 上一版的 EQ（作为对照，不再使用）
        let old = BuiltInPresets.eq("old-warm", low: (165, -4, 0.8), body: (270, 0.3, 1.0), box: (650, -0.5, 1.4),
                                    presence: (1750, 6.8, 0.55), sibilance: (4500, -0.8, 2.0), air: (6000, 8.5, 0.707))
        XCTAssertGreaterThan(relBand(warm, 3900, 8400), relBand(old, 3900, 8400) + 1.5, "3.9–8.4 kHz 要比上一版亮")
        XCTAssertGreaterThan(relBand(warm, 8500, 15400), relBand(old, 8500, 15400) + 3, "8.5–15.4 kHz 要比上一版亮")
        // 但中频清晰度（1.6–3.9 kHz）基本不变：参照在这一段与上一版只差 0.5 dB 左右
        XCTAssertEqual(relBand(warm, 1600, 3900), relBand(old, 1600, 3900), accuracy: 1.5)
        // 低频处理不变
        XCTAssertEqual(relBand(warm, 60, 140), relBand(old, 60, 140), accuracy: 1.0)
    }

    /// 流行柔润的两版参照成品音色几乎一样（各频带差 < 0.6 dB），所以 EQ 与温润贴耳相同，区别在空间和动态
    func testPopSmoothSharesWarmTone() throws {
        let warm = try preset("warm-intimate"), pop = try preset("pop-smooth")
        XCTAssertEqual(pop.mix.vocal.eq.bands.map(\.gainDb), warm.mix.vocal.eq.bands.map(\.gainDb))
        XCTAssertEqual(pop.mix.vocal.eq.bands.map(\.frequency), warm.mix.vocal.eq.bands.map(\.frequency))
        XCTAssertNotEqual(pop.mix.vocal.reverb, warm.mix.vocal.reverb)
        XCTAssertTrue(pop.mix.vocal.delay.enabled && !warm.mix.vocal.delay.enabled)
        XCTAssertGreaterThan(pop.mix.vocal.reverb.duckingDb, 0, "流行柔润的混响随演唱避让")
        XCTAssertGreaterThan(pop.mix.vocal.delay.duckingDb, 0)
    }

    // MARK: - 3. 各预设彼此拉开、方向与名字一致、都不刺耳

    func testPresetToneDirectionsMatchNames() throws {
        let warm = try preset("warm-intimate").mix.vocal.eq
        func d(_ id: String, _ lo: Double, _ hi: Double) throws -> Double {
            relBand(try preset(id).mix.vocal.eq, lo, hi) - relBand(warm, lo, hi)
        }
        // 清透抒情：更亮、更多空气感
        XCTAssertGreaterThan(try d("clear-ballad", 8500, 15400), 1.5)
        XCTAssertGreaterThan(try d("clear-ballad", 3900, 8400), 0.8)
        // 贴耳清晰：2 kHz 一带（咬字）最突出
        XCTAssertGreaterThan(try d("close-clear", 1600, 3900), 1.5)
        // 细腻颗粒：高处更柔、中低频更厚
        XCTAssertLessThan(try d("fine-grain", 8500, 15400), -1.5)
        XCTAssertGreaterThan(try d("fine-grain", 60, 500), 0)
        // 电音：更亮更紧
        XCTAssertGreaterThan(try d("hard-tune", 1600, 3900), 0.5)
        // 原声自然：EQ 不动
        XCTAssertTrue(try preset("natural").mix.vocal.eq.bands.allSatisfy { $0.gainDb == 0 })

        // 没有一个预设在 3.9–8.4 kHz 比温润贴耳高出 3 dB 以上（刺耳），也没有一个（除原声自然）在 1.6–8.4 kHz 比它暗 2.5 dB 以上（发闷）
        for p in PresetLibrary.builtIn where p.id != "natural" {
            let harsh = relBand(p.mix.vocal.eq, 3900, 8400) - relBand(warm, 3900, 8400)
            XCTAssertLessThanOrEqual(harsh, 3, "\(p.id) 3.9–8.4 kHz 比温润贴耳高 \(harsh) dB")
            let dull = relBand(p.mix.vocal.eq, 1600, 8400) - relBand(warm, 1600, 8400)
            XCTAssertGreaterThan(dull, -2.5, "\(p.id) 比温润贴耳暗 \(dull) dB")
        }
    }

    func testPresetsAreAudiblyDifferent() {
        let all = PresetLibrary.builtIn
        for i in all.indices {
            for j in all.indices where j > i {
                let a = all[i], b = all[j]
                let sameTone = a.mix.vocal.eq.bands.map(\.gainDb) == b.mix.vocal.eq.bands.map(\.gainDb)
                let sameSpace = a.mix.vocal.reverb == b.mix.vocal.reverb && a.mix.vocal.delay == b.mix.vocal.delay
                    && a.mix.vocal.room == b.mix.vocal.room
                let samePitch = a.pitch.centerAmount == b.pitch.centerAmount && a.pitch.style == b.pitch.style
                XCTAssertFalse(sameTone && sameSpace && samePitch, "\(a.id) 和 \(b.id) 听起来会一样")
            }
        }
    }

    /// 修音强度：原声自然 < 温润贴耳 = 流行柔润 < 清透抒情 < KTV < 电音
    func testPitchCorrectionStrengthOrdering() throws {
        let c = { (id: String) throws -> Double in try self.preset(id).pitch.centerAmount }
        XCTAssertLessThan(try c("natural"), try c("warm-intimate"))
        XCTAssertEqual(try c("pop-smooth"), try c("warm-intimate"))
        XCTAssertLessThan(try c("warm-intimate"), try c("clear-ballad"))
        XCTAssertLessThan(try c("clear-ballad"), try c("ktv-hall"))
        XCTAssertLessThan(try c("ktv-hall"), try c("hard-tune"))
    }

    // MARK: - 4. 动态：轻压缩 + 强齿音控制

    /// 参照成品几乎没有整体压缩；上一版平均压 3 dB，把换气、字头字尾相对抬高了 4–7 dB
    func testCompressionIsLightAndSibilanceControlIsStrong() {
        for p in PresetLibrary.builtIn {
            let v = p.mix.vocal
            let ctx = p.id
            if ["warm-intimate", "pop-smooth", "clear-ballad", "fine-grain"].contains(p.id) {
                XCTAssertLessThanOrEqual(v.compressor.ratio, 1.6, ctx)
                XCTAssertGreaterThanOrEqual(v.compressor.thresholdDb, -18.5, ctx)
                XCTAssertGreaterThanOrEqual(p.pitch.breathReductionDb, 4, "换气声要收：\(ctx)")
            }
            if p.id != "natural" {
                XCTAssertTrue(v.deEsser.enabled, ctx)
                XCTAssertGreaterThanOrEqual(v.deEsser.maxReductionDb, 10, "齿音控制要足够深，才能配合很强的高频提亮：\(ctx)")
                XCTAssertLessThan(v.deEsser.frequency, 5000, ctx)
            }
        }
    }

    /// 合成的“偏暗元音 + 齿音”：温润贴耳的齿音控制应明显压住齿音，而元音的高频基本不动
    func testWarmDeEsserCatchesSibilantsButLeavesVowels() throws {
        let warm = try preset("warm-intimate").mix
        let sig = vowelAndSibilant()
        let on = renderVocal(sig.x, warm, spaces: false)
        let off = renderVocal(sig.x, warm, spaces: false, deEsser: false)
        let vowelHF = Int(sig.vowel.lowerBound + Int(0.2 * sr))..<Int(sig.vowel.upperBound - Int(0.2 * sr))
        let sibCut = bandEnergyDb(off, sig.sibilant, lo: 5000, hi: 10000) - bandEnergyDb(on, sig.sibilant, lo: 5000, hi: 10000)
        let vowelCut = bandEnergyDb(off, vowelHF, lo: 4000, hi: 10000) - bandEnergyDb(on, vowelHF, lo: 4000, hi: 10000)
        print("R5 齿音控制：齿音压掉 \(sibCut) dB，元音高频压掉 \(vowelCut) dB")
        XCTAssertGreaterThan(sibCut, 5, "齿音应被压 5 dB 以上，实际 \(sibCut)")
        XCTAssertLessThan(vowelCut, 1.5, "元音高频不应被齿音控制压暗，实际 \(vowelCut)")
        XCTAssertGreaterThan(sibCut - vowelCut, 4)
    }

    // MARK: - 5. 空间：湿声比排序

    /// 真实录音上（vocalcli inspect）：贴耳清晰 −28、温润贴耳 −23.4、细腻颗粒 −22.9、清透抒情 −20.2、电音 −17.4、
    /// 流行柔润 −16.6、KTV −12.5 dB。合成信号上绝对值不同，但排序和大致差距要保持
    func testWetToDryOrdering() throws {
        // 有起伏、有停顿的类人声信号（让混响/延迟的避让也起作用）
        let n = Int(4 * sr)
        let v = vowel(count: n, f0: 233)
        let rms = sqrt(v.map { $0 * $0 }.reduce(0, +) / Double(n))
        let g = pow(10, -20.0 / 20) / rms
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let ph = (Double(i) / sr).truncatingRemainder(dividingBy: 1.0)
            guard ph < 0.7 else { continue }
            x[i] = Float(v[i] * g * sin(.pi * ph / 0.7))
        }
        var wet: [String: Double] = [:]
        for id in ["close-clear", "warm-intimate", "clear-ballad", "pop-smooth", "hard-tune", "ktv-hall"] {
            let s = try preset(id).mix
            let w = renderVocal(x, s), d = renderVocal(x, s, spaces: false)
            let e = zip(w, d).map { a, b in zip(a, b).map { $0 - $1 } }
            wet[id] = rmsDb(e) - rmsDb(d)
        }
        print("R5 湿声/干声（合成信号）：\(wet)")
        let order = ["close-clear", "warm-intimate", "clear-ballad", "pop-smooth", "ktv-hall"]
        for k in 1..<order.count {
            XCTAssertLessThan(wet[order[k - 1]]!, wet[order[k]]!, "湿声比排序：\(order[k - 1]) 应少于 \(order[k])，\(wet)")
        }
        XCTAssertLessThan(wet["warm-intimate"]!, wet["hard-tune"]!)
        let gap = wet["pop-smooth"]! - wet["warm-intimate"]!
        XCTAssertTrue((3.5...10).contains(gap), "流行柔润比温润贴耳湿约 7 dB，实际 \(gap)：\(wet)")
        XCTAssertLessThan(wet["close-clear"]!, wet["warm-intimate"]! - 2, "贴耳清晰要明显更干：\(wet)")
        XCTAssertGreaterThan(wet["ktv-hall"]!, wet["pop-smooth"]! + 2, "KTV 要明显更湿：\(wet)")
    }

    // MARK: - 6. 说明文字

    func testSummariesSayHowItSoundsAndWhatSongsFit() {
        for p in PresetLibrary.builtIn {
            XCTAssertTrue(p.summary.contains("适合") || p.summary.contains("用来"), "说明要讲适合什么歌：\(p.id)")
            XCTAssertLessThanOrEqual(p.summary.count, 80, "说明一句话讲完：\(p.id)")
            // 用户可见文字用中文白话：除了 KTV 不出现英文字母
            let letters = p.summary.replacingOccurrences(of: "KTV", with: "").unicodeScalars
                .filter { CharacterSet.letters.contains($0) && $0.isASCII }
            XCTAssertTrue(letters.isEmpty, "说明里有英文：\(p.id) \(p.summary)")
        }
    }
}
