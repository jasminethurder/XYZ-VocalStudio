import XCTest
@testable import VocalDSP

final class A1_DynamicsTests: XCTestCase {
    let fs = 44100.0

    // MARK: 压缩器

    private func compress(_ x: [Float], _ s: CompressorSettings, block: Int = 512) -> ([Float], Compressor) {
        let c = Compressor(sampleRate: fs)
        c.update(s)
        var y = x
        A1T.processInBlocks(&y, block: block) { p, n, _ in c.process(p, frameCount: n) }
        return (y, c)
    }

    /// 静态曲线：-10 dBFS 正弦，阈值 -20，比例 4 → 稳态约 -17.5 dBFS
    func testCompressorStaticCurve() {
        let amp = pow(10, -10.0 / 20)
        let x = A1T.sine(freq: 1000, amp: amp, seconds: 2, sampleRate: fs)
        let s = CompressorSettings(enabled: true, thresholdDb: -20, ratio: 4, attackMs: 8, releaseMs: 120, kneeDb: 6, makeupDb: 0)
        let (y, c) = compress(x, s)
        let outPeak = A1T.db(Double(A1T.peak(y[Int(1.5 * fs)...])))
        print("[A1] 压缩器静态曲线：-10 dBFS → \(String(format: "%.2f", outPeak)) dBFS，表头 GR = \(c.gainReductionDb) dB")
        XCTAssertEqual(outPeak, -17.5, accuracy: 0.25)
        XCTAssertEqual(Double(c.gainReductionDb), 7.5, accuracy: 0.3)

        // 拐点中心（-20 dBFS 输入，6 dB 软拐点）：衰减 (1−1/4)·3²/12 = 0.5625 dB
        let x2 = A1T.sine(freq: 1000, amp: pow(10, -20.0 / 20), seconds: 2, sampleRate: fs)
        let (y2, _) = compress(x2, s)
        XCTAssertEqual(A1T.db(Double(A1T.peak(y2[Int(1.5 * fs)...]))), -20.5625, accuracy: 0.15)

        // 拐点以下不动
        let x3 = A1T.sine(freq: 1000, amp: pow(10, -30.0 / 20), seconds: 1, sampleRate: fs)
        let (y3, c3) = compress(x3, s)
        XCTAssertEqual(A1T.db(Double(A1T.peak(y3[Int(0.5 * fs)...]))), -30, accuracy: 0.01)
        XCTAssertEqual(c3.gainReductionDb, 0, accuracy: 0.01)

        // 硬拐点 + makeup：-6 dBFS，阈值 -24，比例 3，makeup 4 → -24 + 18/3 + 4 = -14
        let x4 = A1T.sine(freq: 500, amp: pow(10, -6.0 / 20), seconds: 2, sampleRate: fs)
        let s4 = CompressorSettings(enabled: true, thresholdDb: -24, ratio: 3, attackMs: 5, releaseMs: 200, kneeDb: 0, makeupDb: 4)
        let (y4, _) = compress(x4, s4)
        XCTAssertEqual(A1T.db(Double(A1T.peak(y4[Int(1.5 * fs)...]))), -14, accuracy: 0.25)
    }

    func testCompressorAttackAndRelease() {
        // 安静 → 突然变响：攻击时间内逐渐压下去；再变安静：释放后回到原电平
        var x = A1T.sine(freq: 1000, amp: 0.01, seconds: 1, sampleRate: fs)
        x += A1T.sine(freq: 1000, amp: 0.5, seconds: 1, sampleRate: fs)
        x += A1T.sine(freq: 1000, amp: 0.01, seconds: 2, sampleRate: fs)
        let s = CompressorSettings(enabled: true, thresholdDb: -30, ratio: 4, attackMs: 10, releaseMs: 100, kneeDb: 0, makeupDb: 0)
        let (y, _) = compress(x, s)
        let early = A1T.peak(y[44100..<(44100 + 100)])
        let settled = A1T.peak(y[(44100 + 30000)..<(44100 + 31000)])
        XCTAssertGreaterThan(early, settled * 1.5, "攻击需要时间")
        // 释放后（>1 s）回到原电平
        let tail = A1T.peak(y[(88200 + 60000)...])
        XCTAssertEqual(Double(tail), 0.01, accuracy: 0.0005)
        XCTAssertTrue(A1T.allFinite(y))
    }

    func testCompressorDisabledIsTransparent() {
        let x = A1T.noise(count: 44100, amp: 0.8)
        let (y, c) = compress(x, CompressorSettings(enabled: false, thresholdDb: -40, ratio: 10, makeupDb: 6))
        XCTAssertEqual(x, y)
        XCTAssertEqual(c.gainReductionDb, 0)
        // 开启 → 关闭：平滑回到 0 dB，之后逐样本透明
        let c2 = Compressor(sampleRate: fs)
        c2.update(CompressorSettings(enabled: true, thresholdDb: -40, ratio: 10, makeupDb: 6))
        var warm = x
        A1T.processInBlocks(&warm, block: 512) { p, n, _ in c2.process(p, frameCount: n) }
        c2.update(CompressorSettings(enabled: false))
        var settle = x
        A1T.processInBlocks(&settle, block: 512) { p, n, _ in c2.process(p, frameCount: n) }
        var y2 = x
        A1T.processInBlocks(&y2, block: 512) { p, n, _ in c2.process(p, frameCount: n) }
        XCTAssertEqual(x, y2)
    }

    // MARK: 轻声提升

    private func level(_ ampDb: Double, _ s: LevelerSettings) -> (Double, Float) {
        let amp = pow(10, ampDb / 20) * 2.0.squareRoot()     // 正弦 RMS = ampDb
        let x = A1T.sine(freq: 300, amp: amp, seconds: 2, sampleRate: fs)
        let l = Leveler(sampleRate: fs)
        l.update(s)
        var y = x
        A1T.processInBlocks(&y, block: 512) { p, n, _ in l.process(p, frameCount: n) }
        let gain = A1T.db(A1T.rms(y[Int(1.5 * fs)...]) / A1T.rms(x[Int(1.5 * fs)...]))
        return (gain, l.currentBoostDb)
    }

    func testLevelerBoostsQuietSinging() {
        let s = LevelerSettings(enabled: true, thresholdDb: -26, maxBoostDb: 2, gateDb: -50)
        let (gQuiet, b) = level(-36, s)            // (−26 − (−36))·0.5 = 5 → 封顶 2 dB
        XCTAssertEqual(gQuiet, 2, accuracy: 0.1)
        XCTAssertEqual(Double(b), 2, accuracy: 0.1)
        let (gMid, _) = level(-29, s)              // (−26 − (−29))·0.5 = 1.5 dB（抬升后包络变化，稳态略小）
        XCTAssertGreaterThan(gMid, 1.0)
        XCTAssertLessThan(gMid, 1.6)
        let (gLoud, _) = level(-18, s)             // 高于阈值：不抬
        XCTAssertEqual(gLoud, 0, accuracy: 0.01)
        let (gNoise, _) = level(-60, s)            // 低于门限：不抬
        XCTAssertEqual(gNoise, 0, accuracy: 0.01)
        let (gOff, _) = level(-36, LevelerSettings(enabled: false))
        XCTAssertEqual(gOff, 0, accuracy: 1e-9)
    }

    func testLevelerDoesNotBlowUpLoudOnsets() {
        // 长时间轻声（抬满 2 dB）后突然很响：字头的抬升应迅速撤掉
        var x = A1T.sine(freq: 300, amp: 0.02, seconds: 2, sampleRate: fs)
        x += A1T.sine(freq: 300, amp: 0.5, seconds: 1, sampleRate: fs)
        let l = Leveler(sampleRate: fs)
        l.update(LevelerSettings(enabled: true, thresholdDb: -26, maxBoostDb: 4, gateDb: -50))
        var y = x
        A1T.processInBlocks(&y, block: 512) { p, n, _ in l.process(p, frameCount: n) }
        // 字头之后：最初几毫秒内迅速撤掉抬升，5 ms 后 < 1.5 dB，50 ms 后接近 0 dB
        let onset = 88200
        var traj: [String] = []
        for ms in [0, 1, 2, 3, 5, 10, 20, 30, 50] {
            let a = onset + ms * 44
            traj.append(String(format: "%dms:%.2f", ms, A1T.db(Double(A1T.peak(y[a..<(a + 150)]) / 0.5))))
        }
        print("[A1] 轻声提升字头增益轨迹（dB）：" + traj.joined(separator: " "))
        let gFirst = A1T.peak(y[onset..<(onset + 220)]) / 0.5
        XCTAssertLessThan(A1T.db(Double(gFirst)), 4.1)
        let g5 = A1T.peak(y[(onset + 220)..<(onset + 1323)]) / 0.5
        XCTAssertLessThan(A1T.db(Double(g5)), 1.5)
        let g50 = A1T.peak(y[(onset + 2205)..<(onset + 6000)]) / 0.5
        XCTAssertLessThan(A1T.db(Double(g50)), 0.1)
    }

    // MARK: 齿音 / 刺耳

    func testDeEsserReducesSibilanceOnly() {
        let s = DeEsserSettings(enabled: true, frequency: 5500, thresholdDb: -28, maxReductionDb: 6)
        func run(_ f: Double, _ s: DeEsserSettings) -> (Double, Float, [Float], [Float]) {
            let x = A1T.sine(freq: f, amp: pow(10, -10.0 / 20), seconds: 1, sampleRate: fs)
            let d = DeEsser(sampleRate: fs)
            d.update(s)
            var y = x
            A1T.processInBlocks(&y, block: 512) { p, n, _ in d.process(p, frameCount: n) }
            let g = A1T.db(A1T.rms(y[22050...]) / A1T.rms(x[22050...]))
            return (g, d.gainReductionDb, x, y)
        }
        let (g8k, gr, _, _) = run(8000, s)
        print("[A1] 齿音控制：8 kHz -10 dBFS 衰减 \(String(format: "%.2f", g8k)) dB，表头 \(gr) dB")
        // 设定最多 6 dB：高频段实际衰减约 6 dB（互补分频在 2 倍分频点附近有约 1.5 dB 的过冲）
        XCTAssertLessThan(g8k, -5)
        XCTAssertGreaterThan(g8k, -7.8)
        XCTAssertEqual(Double(gr), 6, accuracy: 0.1)
        let (g14k, _, _, _) = run(14000, s)
        XCTAssertEqual(g14k, -6.3, accuracy: 0.5)
        let (g500, _, x500, y500) = run(500, s)
        XCTAssertEqual(g500, 0, accuracy: 0.05)
        // 关闭：逐样本相同
        var off = s
        off.enabled = false
        let (_, _, xo, yo) = run(8000, off)
        XCTAssertEqual(xo, yo)
        // 低于阈值：逐样本相同（g = 1）
        XCTAssertLessThan(abs(A1T.db(A1T.rms(y500[1000...]) / A1T.rms(x500[1000...]))), 0.05)
    }

    func testHarshnessControlCutsBandByMaxReduction() {
        let s = HarshnessSettings(enabled: true, lowHz: 2000, highHz: 4500, thresholdDb: -26, maxReductionDb: 2.5)
        func run(_ f: Double) -> ([Float], [Float], HarshnessControl) {
            let x = A1T.sine(freq: f, amp: pow(10, -10.0 / 20), seconds: 1, sampleRate: fs)
            let h = HarshnessControl(sampleRate: fs)
            h.update(s)
            var y = x
            A1T.processInBlocks(&y, block: 512) { p, n, _ in h.process(p, frameCount: n) }
            return (x, y, h)
        }
        let center = (2000.0 * 4500).squareRoot()
        let (x, y, h) = run(center)
        let g = A1T.db(A1T.rms(y[22050...]) / A1T.rms(x[22050...]))
        XCTAssertEqual(g, -2.5, accuracy: 0.1)          // 中心处 BP(x) = x → out = g·x
        XCTAssertEqual(Double(h.gainReductionDb), 2.5, accuracy: 0.1)
        let (x2, y2, _) = run(300)
        XCTAssertEqual(x2, y2)                            // 远离频段、低于阈值：完全不动
    }

    // MARK: 活动度

    func testActivityDetectorMapping() {
        func activity(_ db: Double) -> Float {
            let x = A1T.sine(freq: 300, amp: pow(10, db / 20), seconds: 1.5, sampleRate: fs)
            let a = ActivityDetector(sampleRate: fs)
            var out = [Float](repeating: -1, count: x.count)
            x.withUnsafeBufferPointer { xi in
                out.withUnsafeMutableBufferPointer { o in
                    a.process(input: xi.baseAddress!, output: o.baseAddress!, frameCount: x.count)
                }
            }
            XCTAssertTrue(out.allSatisfy { $0 >= 0 && $0 <= 1 })
            return out.last!
        }
        XCTAssertEqual(activity(-15), 1, accuracy: 1e-6)
        XCTAssertEqual(activity(-70), 0, accuracy: 1e-6)
        let mid = activity(-33)
        XCTAssertGreaterThan(mid, 0.3)
        XCTAssertLessThan(mid, 0.9)
        XCTAssertLessThan(activity(-38), mid)
        // 静音
        let a = ActivityDetector(sampleRate: fs)
        var z = [Float](repeating: 0, count: 1000)
        z.withUnsafeMutableBufferPointer { a.process(input: $0.baseAddress!, output: $0.baseAddress!, frameCount: 1000) }
        XCTAssertTrue(z.allSatisfy { $0 == 0 })
    }

    // MARK: 参数大幅跳变

    func testDynamicsParameterJumpsAreSmooth() {
        var x = A1T.sine(freq: 200, amp: 0.4, seconds: 4, sampleRate: fs)
        // 叠一点 6 kHz 让齿音/刺耳检测有东西可压
        let hi = A1T.sine(freq: 6000, amp: 0.05, seconds: 4, sampleRate: fs)
        for i in 0..<x.count { x[i] += hi[i] }
        let reference = x

        let comp = Compressor(sampleRate: fs)
        let lev = Leveler(sampleRate: fs)
        let de = DeEsser(sampleRate: fs)
        let harsh = HarshnessControl(sampleRate: fs)
        let compA = CompressorSettings(enabled: true, thresholdDb: -10, ratio: 2, attackMs: 8, releaseMs: 120, kneeDb: 6, makeupDb: 0)
        let compB = CompressorSettings(enabled: true, thresholdDb: -40, ratio: 20, attackMs: 8, releaseMs: 50, kneeDb: 0, makeupDb: 12)
        let compC = CompressorSettings(enabled: false)
        let deA = DeEsserSettings(enabled: true, frequency: 5000, thresholdDb: -10, maxReductionDb: 2)
        let deB = DeEsserSettings(enabled: true, frequency: 9000, thresholdDb: -50, maxReductionDb: 12)
        let deC = DeEsserSettings(enabled: false)
        let hA = HarshnessSettings(enabled: true, lowHz: 2000, highHz: 4500, thresholdDb: -10, maxReductionDb: 1)
        let hB = HarshnessSettings(enabled: true, lowHz: 5000, highHz: 8000, thresholdDb: -50, maxReductionDb: 8)
        let hC = HarshnessSettings(enabled: false)
        let lA = LevelerSettings(enabled: true, thresholdDb: -10, maxBoostDb: 8, gateDb: -60)
        let lC = LevelerSettings(enabled: false)
        let seq: [(CompressorSettings, DeEsserSettings, HarshnessSettings, LevelerSettings)] = [
            (compA, deA, hA, lC), (compB, deB, hB, lA), (compC, deC, hC, lC), (compB, deA, hB, lA),
            (compA, deB, hA, lC), (compC, deC, hC, lA), (compB, deB, hB, lC), (compA, deA, hA, lA),
        ]
        A1T.processInBlocks(&x, block: 256) { p, n, off in
            let step = min(seq.count - 1, off / Int(0.5 * fs))
            let (c, d, h, l) = seq[step]
            lev.update(l); comp.update(c); de.update(d); harsh.update(h)
            lev.process(p, frameCount: n)
            comp.process(p, frameCount: n)
            de.process(p, frameCount: n)
            harsh.process(p, frameCount: n)
        }
        XCTAssertTrue(A1T.allFinite(x))
        // 输出减去“去掉 6 kHz 后的参考”在 12 kHz 以上不应出现咔哒
        let residual = A1T.highFrequencyResidual(x, cutoff: 12000, sampleRate: fs, range: 2000..<x.count)
        let refResidual = A1T.highFrequencyResidual(reference, cutoff: 12000, sampleRate: fs, range: 2000..<x.count)
        print("[A1] 动态参数跳变：12 kHz 以上残余 \(String(format: "%.1f", A1T.db(Double(residual)))) dBFS（原信号 \(String(format: "%.1f", A1T.db(Double(refResidual)))) dBFS）")
        XCTAssertLessThan(A1T.db(Double(residual)), -40)
    }

    func testExtremeSettingsNoNaN() {
        var x = A1T.noise(count: 44100, amp: 1.0)
        x[1000] = 30         // 超大样本
        let comp = Compressor(sampleRate: fs)
        comp.update(CompressorSettings(enabled: true, thresholdDb: .nan, ratio: .infinity, attackMs: 0, releaseMs: 0, kneeDb: -5, makeupDb: 100))
        let lev = Leveler(sampleRate: fs)
        lev.update(LevelerSettings(enabled: true, thresholdDb: 0, maxBoostDb: 100, gateDb: -200))
        let de = DeEsser(sampleRate: fs)
        de.update(DeEsserSettings(enabled: true, frequency: 0, thresholdDb: -200, maxReductionDb: 1000))
        let harsh = HarshnessControl(sampleRate: fs)
        harsh.update(HarshnessSettings(enabled: true, lowHz: 9000, highHz: 10, thresholdDb: .nan, maxReductionDb: .infinity))
        A1T.processInBlocks(&x, block: 4096) { p, n, _ in
            lev.process(p, frameCount: n)
            comp.process(p, frameCount: n)
            de.process(p, frameCount: n)
            harsh.process(p, frameCount: n)
        }
        XCTAssertTrue(A1T.allFinite(x))
        XCTAssertTrue(comp.gainReductionDb.isFinite && de.gainReductionDb.isFinite && harsh.gainReductionDb.isFinite)
    }
}

/// 输入里偶尔出现 NaN/Inf（上游出错）时：各处理器的内部状态不被“污染”，之后的输出恢复正常；
/// 活动度和限幅器输出始终是有限值
final class A1_RobustnessTests: XCTestCase {
    func testNonFiniteInputRecovers() {
        let fs = 44100.0
        func block(_ k: Int) -> [Float] {
            var b = A1T.sine(freq: 300, amp: 0.3, seconds: 512 / fs, sampleRate: fs)
            if k == 2 { b[100] = .nan; b[200] = .infinity; b[300] = -.infinity }
            return b
        }
        let eq = ParametricEQ(sampleRate: fs)
        var eqs = EQSettings()
        eqs.bands[1].gainDb = 6
        eqs.bands.append(EQBand(kind: .lowCut, frequency: 80, slopeDbPerOct: 24))
        eq.update(eqs)
        let comp = Compressor(sampleRate: fs); comp.update(CompressorSettings(enabled: true, thresholdDb: -30, ratio: 4))
        let lev = Leveler(sampleRate: fs); lev.update(LevelerSettings(enabled: true))
        let de = DeEsser(sampleRate: fs); de.update(DeEsserSettings(enabled: true))
        let harsh = HarshnessControl(sampleRate: fs); harsh.update(HarshnessSettings(enabled: true))
        let sat = Saturator(sampleRate: fs, maxBlockSize: 512); sat.update(SaturationSettings(enabled: true, drive: 0.5, mix: 0.5))
        let act = ActivityDetector(sampleRate: fs)
        let lim = Limiter(sampleRate: fs, maxBlockSize: 512); lim.update(ceilingDb: -1)
        let meter = RealtimeLoudness(sampleRate: fs)
        var activity = [Float](repeating: 0, count: 512)
        for k in 0..<40 {
            var b = block(k)
            var r = b
            b.withUnsafeMutableBufferPointer { p in
                r.withUnsafeMutableBufferPointer { q in
                    let x = p.baseAddress!
                    activity.withUnsafeMutableBufferPointer { act.process(input: x, output: $0.baseAddress!, frameCount: 512) }
                    lev.process(x, frameCount: 512)
                    comp.process(x, frameCount: 512)
                    de.process(x, frameCount: 512)
                    harsh.process(x, frameCount: 512)
                    eq.process(x, frameCount: 512)
                    sat.process(x, frameCount: 512)
                    q.baseAddress!.update(from: x, count: 512)
                    meter.process(left: x, right: q.baseAddress!, frameCount: 512)
                    lim.process(left: x, right: q.baseAddress!, frameCount: 512)
                }
            }
            XCTAssertTrue(activity.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 }, "block \(k)")
            XCTAssertTrue(A1T.allFinite(b) && A1T.allFinite(r), "限幅器输出必须有限 block \(k)")
            if k >= 4 {
                XCTAssertGreaterThan(A1T.peak(b[...]), 0.01, "恢复后应有正常输出 block \(k)")
            }
        }
        XCTAssertTrue(meter.momentaryLUFS.isFinite && meter.shortTermLUFS.isFinite)
        XCTAssertTrue(comp.gainReductionDb.isFinite && de.gainReductionDb.isFinite && harsh.gainReductionDb.isFinite && lim.gainReductionDb.isFinite)
    }
}
