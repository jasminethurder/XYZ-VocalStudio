import XCTest
@testable import VocalDSP

final class A1_BiquadEQTests: XCTestCase {

    // MARK: 双二阶系数与解析响应

    func testCookbookKeyPoints() {
        let fs = 48000.0
        let lp = BiquadCoefficients.lowPass(frequency: 1000, q: 0.7071067811865476, sampleRate: fs)
        XCTAssertEqual(lp.magnitudeDb(at: 1000, sampleRate: fs), -3.0103, accuracy: 0.01)
        XCTAssertEqual(lp.magnitudeDb(at: 10, sampleRate: fs), 0, accuracy: 0.001)
        let hp = BiquadCoefficients.highPass(frequency: 1000, q: 0.7071067811865476, sampleRate: fs)
        XCTAssertEqual(hp.magnitudeDb(at: 1000, sampleRate: fs), -3.0103, accuracy: 0.01)
        XCTAssertEqual(hp.magnitudeDb(at: 20000, sampleRate: fs), 0, accuracy: 0.01)
        // 二阶高通在 100 Hz 约 -40 dB
        XCTAssertEqual(hp.magnitudeDb(at: 100, sampleRate: fs), -40, accuracy: 0.2)
        let bp = BiquadCoefficients.bandPass(frequency: 3000, q: 1.2, sampleRate: fs)
        XCTAssertEqual(bp.magnitudeDb(at: 3000, sampleRate: fs), 0, accuracy: 0.001)
        let pk = BiquadCoefficients.peak(frequency: 2500, q: 1.0, gainDb: 6, sampleRate: fs)
        XCTAssertEqual(pk.magnitudeDb(at: 2500, sampleRate: fs), 6, accuracy: 0.001)
        let pkCut = BiquadCoefficients.peak(frequency: 2500, q: 1.0, gainDb: -9, sampleRate: fs)
        XCTAssertEqual(pkCut.magnitudeDb(at: 2500, sampleRate: fs), -9, accuracy: 0.001)
        let ls = BiquadCoefficients.lowShelf(frequency: 200, q: 0.707, gainDb: 5, sampleRate: fs)
        XCTAssertEqual(ls.magnitudeDb(at: 5, sampleRate: fs), 5, accuracy: 0.02)
        XCTAssertEqual(ls.magnitudeDb(at: 200, sampleRate: fs), 2.5, accuracy: 0.02)
        XCTAssertEqual(ls.magnitudeDb(at: 15000, sampleRate: fs), 0, accuracy: 0.02)
        let hs = BiquadCoefficients.highShelf(frequency: 8000, q: 0.707, gainDb: -4, sampleRate: fs)
        XCTAssertEqual(hs.magnitudeDb(at: 24000, sampleRate: fs), -4, accuracy: 0.05)
        XCTAssertEqual(hs.magnitudeDb(at: 50, sampleRate: fs), 0, accuracy: 0.01)
        let ap = BiquadCoefficients.allPass(frequency: 1000, q: 0.7, sampleRate: fs)
        for f in [20.0, 500, 1000, 5000, 20000] {
            XCTAssertEqual(ap.magnitudeDb(at: f, sampleRate: fs), 0, accuracy: 1e-6)
        }
    }

    func testExtremeParametersStayFinite() {
        let fs = 44100.0
        let cases: [BiquadCoefficients] = [
            .lowPass(frequency: 0, q: 0, sampleRate: fs),
            .highPass(frequency: 1e9, q: 1e9, sampleRate: fs),
            .peak(frequency: .nan, q: .infinity, gainDb: 1000, sampleRate: fs),
            .lowShelf(frequency: -5, q: -1, gainDb: .nan, sampleRate: 0),
            .highShelf(frequency: 30000, q: 0.0001, gainDb: -100, sampleRate: fs),
            .bandPass(frequency: 21000, q: 50, sampleRate: fs),
        ]
        for c in cases {
            for v in [c.b0, c.b1, c.b2, c.a1, c.a2] { XCTAssertTrue(v.isFinite) }
            XCTAssertTrue(c.magnitudeDb(at: 1000, sampleRate: fs).isFinite)
            // 稳定性：极点在单位圆内
            XCTAssertLessThan(abs(c.a2), 1.0)
            XCTAssertLessThan(abs(c.a1), 1.0 + c.a2 + 1e-12)
        }
    }

    /// 实际滤波（稳态正弦）的增益与解析 magnitudeDb 一致
    func testBiquadFilterMatchesMagnitude() {
        let fs = 44100.0
        let filters: [BiquadCoefficients] = [
            .lowPass(frequency: 3000, q: 0.9, sampleRate: fs),
            .highPass(frequency: 200, q: 0.6, sampleRate: fs),
            .peak(frequency: 1000, q: 2, gainDb: 9, sampleRate: fs),
            .highShelf(frequency: 6000, q: 0.707, gainDb: 6, sampleRate: fs),
        ]
        for c in filters {
            for f in [60.0, 400, 1000, 2500, 7000, 14000] {
                let f0 = BiquadFilter(c)
                var x = A1T.sine(freq: f, amp: 0.5, seconds: 0.5, sampleRate: fs)
                x.withUnsafeMutableBufferPointer { f0.process($0.baseAddress!, frameCount: $0.count) }
                let measured = A1T.db(A1T.toneAmplitude(x[11025...], freq: f, sampleRate: fs) / 0.5)
                XCTAssertEqual(measured, c.magnitudeDb(at: f, sampleRate: fs), accuracy: 0.02, "f=\(f)")
            }
        }
    }

    // MARK: 参数均衡器

    private func testSettings() -> EQSettings {
        EQSettings(enabled: true, bands: [
            EQBand(kind: .lowCut, frequency: 90, q: 1.0, slopeDbPerOct: 24, label: "低切"),
            EQBand(kind: .lowShelf, frequency: 150, gainDb: 3, q: 0.707, label: "低频"),
            EQBand(kind: .peak, frequency: 320, gainDb: 1.5, q: 0.9, label: "厚度"),
            EQBand(kind: .peak, frequency: 2800, gainDb: -3.5, q: 1.0, label: "清晰"),
            EQBand(kind: .peak, frequency: 5500, gainDb: 4, q: 3, label: "齿音区"),
            EQBand(kind: .highShelf, frequency: 10000, gainDb: 2.5, q: 0.707, label: "空气感"),
            EQBand(kind: .highCut, frequency: 16000, q: 0.707, slopeDbPerOct: 12, label: "高切"),
            EQBand(kind: .peak, enabled: false, frequency: 1000, gainDb: 12, q: 1, label: "关闭的"),
        ])
    }

    /// responseDb 与实际处理一致（误差 < 0.1 dB，50 Hz–15 kHz）
    func testEQResponseMatchesProcessing() {
        for fs in [44100.0, 48000.0] {
            let settings = testSettings()
            let freqs: [Double] = [50, 70, 90, 120, 200, 320, 500, 1000, 2000, 2800, 4000, 5500, 7000, 10000, 12500, 15000]
            let predicted = settings.responseDb(at: freqs, sampleRate: fs)
            for (i, f) in freqs.enumerated() {
                let eq = ParametricEQ(sampleRate: fs)
                eq.update(settings)
                var x = A1T.sine(freq: f, amp: 0.25, seconds: 0.6, sampleRate: fs)
                A1T.processInBlocks(&x, block: 512) { p, n, _ in eq.process(p, frameCount: n) }
                let measured = A1T.db(A1T.toneAmplitude(x[Int(0.3 * fs)...], freq: f, sampleRate: fs) / 0.25)
                XCTAssertEqual(measured, predicted[i], accuracy: 0.1, "fs=\(fs) f=\(f)")
            }
            // 单个频段的响应之和 = 总响应
            var sum = [Double](repeating: 0, count: freqs.count)
            for b in settings.bands {
                let r = b.responseDb(at: freqs, sampleRate: fs)
                for i in 0..<freqs.count { sum[i] += r[i] }
            }
            for i in 0..<freqs.count { XCTAssertEqual(sum[i], predicted[i], accuracy: 1e-9) }
        }
    }

    /// 24 dB/oct 低切：在截止频率处 -3 dB（q = 0.707），一个倍频程以下约 -24 dB
    func testSteepCutSlopes() {
        let fs = 48000.0
        let band = EQBand(kind: .lowCut, frequency: 100, q: 0.7071067811865476, slopeDbPerOct: 24)
        let r = band.responseDb(at: [100, 50, 25, 1000], sampleRate: fs)
        XCTAssertEqual(r[0], -3.01, accuracy: 0.05)
        XCTAssertEqual(r[1], -24.1, accuracy: 0.5)
        XCTAssertEqual(r[2], -48.2, accuracy: 0.6)
        XCTAssertEqual(r[3], 0, accuracy: 0.01)
        let hc = EQBand(kind: .highCut, frequency: 8000, q: 0.7071067811865476, slopeDbPerOct: 12)
        XCTAssertEqual(hc.responseDb(at: [8000], sampleRate: fs)[0], -3.01, accuracy: 0.05)
        // 谐振：q 提高后在截止频率附近出现峰
        let res = EQBand(kind: .lowCut, frequency: 100, q: 2.0, slopeDbPerOct: 24)
        let rr = res.responseDb(at: [100, 120, 140], sampleRate: fs)
        XCTAssertGreaterThan(rr.max()!, 3)
    }

    func testDisabledEQIsBitTransparent() {
        let fs = 44100.0
        let x = A1T.noise(count: 44100, amp: 0.5)
        // 整个 EQ 关闭
        var s = testSettings()
        s.enabled = false
        let eq = ParametricEQ(sampleRate: fs)
        eq.update(s)
        var y = x
        A1T.processInBlocks(&y, block: 333) { p, n, _ in eq.process(p, frameCount: n) }
        XCTAssertEqual(x, y)
        // 默认 6 段全是 0 dB
        let eq2 = ParametricEQ(sampleRate: fs)
        eq2.update(EQSettings())
        var y2 = x
        A1T.processInBlocks(&y2, block: 512) { p, n, _ in eq2.process(p, frameCount: n) }
        XCTAssertEqual(x, y2)
        // 从开启平滑过渡到关闭后，也应完全透明
        let eq3 = ParametricEQ(sampleRate: fs)
        eq3.update(testSettings())
        var warm = x
        A1T.processInBlocks(&warm, block: 512) { p, n, _ in eq3.process(p, frameCount: n) }
        eq3.update(s)
        var settle = x
        A1T.processInBlocks(&settle, block: 512) { p, n, _ in eq3.process(p, frameCount: n) }
        var y3 = x
        A1T.processInBlocks(&y3, block: 512) { p, n, _ in eq3.process(p, frameCount: n) }
        XCTAssertEqual(x, y3)
        XCTAssertEqual(s.responseDb(at: [100, 1000], sampleRate: fs), [0, 0])
    }

    /// 参数大幅跳变：不产生咔哒声（高频残余 < -40 dBFS），没有 NaN
    func testParameterJumpsAreSmooth() {
        let fs = 44100.0
        var x = A1T.sine(freq: 220, amp: 0.5, seconds: 3, sampleRate: fs)
        let eq = ParametricEQ(sampleRate: fs)
        let a = testSettings()
        var b = testSettings()
        b.bands[2].gainDb = -18
        b.bands[2].frequency = 220
        b.bands[3].gainDb = 18
        b.bands[3].frequency = 300
        b.bands[0].frequency = 180
        b.bands[1].kind = .peak
        b.bands[5].enabled = false
        var c = b
        c.enabled = false
        let sequence = [a, b, a, c, b, c, a]
        eq.update(a)
        A1T.processInBlocks(&x, block: 512) { p, n, off in
            let step = off / Int(0.4 * fs)
            if step < sequence.count { eq.update(sequence[step]) }
            eq.process(p, frameCount: n)
        }
        XCTAssertTrue(A1T.allFinite(x))
        let residual = A1T.highFrequencyResidual(x, cutoff: 8000, sampleRate: fs, range: 2000..<x.count)
        XCTAssertLessThan(A1T.db(Double(residual)), -40, "参数跳变产生了高频瞬态")
    }
}
