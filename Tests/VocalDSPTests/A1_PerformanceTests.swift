import XCTest
@testable import VocalDSP

/// 性能（release 下才检查耗时上限，debug 只打印）与真实素材的整条处理
final class A1_PerformanceTests: XCTestCase {

    /// 95 秒单声道人声（素材不存在时用合成信号）
    private func vocal95() throws -> ([Float], Double) {
        if let w = try A1T.readWav("Vocal.wav") {
            return (w.channels[0], w.sampleRate)
        }
        let fs = 44100.0
        var x = A1T.noise(count: Int(95 * fs), amp: 0.1)
        let s = A1T.sine(freq: 220, amp: 0.2, seconds: 95, sampleRate: fs)
        for i in 0..<x.count { x[i] += s[i] }
        return (x, fs)
    }

    private func run(_ x: [Float], block: Int = 4096, _ body: (UnsafeMutablePointer<Float>, Int) -> Void) -> Double {
        var y = x
        return A1T.time {
            A1T.processInBlocks(&y, block: block) { p, n, _ in body(p, n) }
        }
    }

    func testProcessorSpeed() throws {
        let (x, fs) = try vocal95()
        let seconds = Double(x.count) / fs
        var results: [(String, Double)] = []

        let eq = ParametricEQ(sampleRate: fs)
        var eqs = EQSettings()
        for i in 0..<eqs.bands.count { eqs.bands[i].gainDb = Double(i % 2 == 0 ? 2 : -2) }
        eqs.bands.append(EQBand(kind: .lowCut, frequency: 84, slopeDbPerOct: 24))
        eqs.bands.append(EQBand(kind: .highCut, frequency: 16000, slopeDbPerOct: 24))
        eq.update(eqs)
        results.append(("EQ（8 段，含两个 24 dB 切）", run(x) { eq.process($0, frameCount: $1) }))

        let comp = Compressor(sampleRate: fs)
        comp.update(CompressorSettings(enabled: true, thresholdDb: -24, ratio: 3))
        results.append(("压缩器", run(x) { comp.process($0, frameCount: $1) }))

        let lev = Leveler(sampleRate: fs)
        lev.update(LevelerSettings(enabled: true))
        results.append(("轻声提升", run(x) { lev.process($0, frameCount: $1) }))

        let de = DeEsser(sampleRate: fs)
        de.update(DeEsserSettings())
        results.append(("齿音控制", run(x) { de.process($0, frameCount: $1) }))

        let harsh = HarshnessControl(sampleRate: fs)
        harsh.update(HarshnessSettings(enabled: true))
        results.append(("刺耳控制", run(x) { harsh.process($0, frameCount: $1) }))

        let sat = Saturator(sampleRate: fs, maxBlockSize: 4096)
        sat.update(SaturationSettings(enabled: true, drive: 0.4, mix: 0.4))
        results.append(("饱和（4 倍过采样）", run(x) { sat.process($0, frameCount: $1) }))

        let act = ActivityDetector(sampleRate: fs)
        var actOut = [Float](repeating: 0, count: 4096)
        results.append(("活动度", run(x) { p, n in
            actOut.withUnsafeMutableBufferPointer { act.process(input: p, output: $0.baseAddress!, frameCount: n) }
        }))

        let lim = Limiter(sampleRate: fs, maxBlockSize: 4096)
        lim.update(ceilingDb: -1)
        var l = x.map { $0 * 4 }, r = l
        let tLim = A1T.time {
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    var off = 0
                    while off < lp.count {
                        let n = min(4096, lp.count - off)
                        lim.process(left: lp.baseAddress! + off, right: rp.baseAddress! + off, frameCount: n)
                        off += n
                    }
                }
            }
        }
        results.append(("限幅器（立体声）", tLim))

        let rt = RealtimeLoudness(sampleRate: fs)
        let tRt = A1T.time {
            x.withUnsafeBufferPointer { p in
                var off = 0
                while off < p.count {
                    let n = min(4096, p.count - off)
                    rt.process(left: p.baseAddress! + off, right: p.baseAddress! + off, frameCount: n)
                    off += n
                }
            }
        }
        results.append(("实时响度表（立体声）", tRt))

        results.append(("综合响度（立体声）", A1T.time { _ = LoudnessMeter.integratedLUFS([x, x], sampleRate: fs) }))
        results.append(("真峰值（立体声）", A1T.time { _ = LoudnessMeter.truePeakDb([x, x], sampleRate: fs) }))
        results.append(("短期响度曲线", A1T.time { _ = LoudnessMeter.shortTermCurve([x, x], sampleRate: fs) }))
        results.append(("重采样 44.1k→48k", A1T.time { _ = Resampler.resample(x, from: fs, to: 48000) }))

        let sa = SpectrumAnalyzer(fftSize: 8192)
        x.withUnsafeBufferPointer { sa.push($0.baseAddress!, count: 8192) }
        let tSpec = A1T.time { for _ in 0..<100 { _ = sa.spectrum(sampleRate: fs, pointCount: 512) } } / 100
        results.append(("频谱一帧（8192 点 FFT → 512 点）", tSpec))

        #if DEBUG
        let mode = "debug"
        #else
        let mode = "release"
        #endif
        print("[A1] 性能（\(mode)，\(String(format: "%.1f", seconds)) 秒单声道）：")
        for (name, t) in results {
            print("[A1]   \(name)：\(String(format: "%.4f", t)) s（\(String(format: "%.0f", seconds / max(t, 1e-9)))× 实时）")
        }
        #if !DEBUG
        let dict = Dictionary(uniqueKeysWithValues: results)
        XCTAssertLessThan(dict["EQ（8 段，含两个 24 dB 切）"]!, 0.1)
        XCTAssertLessThan(dict["压缩器"]!, 0.1)
        XCTAssertLessThan(dict["饱和（4 倍过采样）"]!, 0.5)
        XCTAssertLessThan(dict["限幅器（立体声）"]!, 0.5)
        XCTAssertLessThan(tSpec, 0.01)
        #endif
    }

    /// 真实人声走一遍 A1 的处理器（接近“温润贴耳”预设），检查输出正常，并把结果写到临时目录方便试听
    func testRealVocalChain() throws {
        let w = try A1T.requireWav("Vocal.wav")
        let fs = w.sampleRate
        var input = w.channels[0]
        let inLUFS = LoudnessMeter.integratedLUFS([input], sampleRate: fs)
        // inputTrim：把歌唱段电平大致拉到 -20 dBFS 附近
        let trim = Float(pow(10, (-23 - inLUFS) / 20))
        for i in 0..<input.count { input[i] *= trim }

        func chain(deEsser: Bool) -> ([Float], Float, Float, Float) {
            var x = input
            let hp = ParametricEQ(sampleRate: fs)
            hp.update(EQSettings(enabled: true, bands: [EQBand(kind: .lowCut, frequency: 84, slopeDbPerOct: 24)]))
            let lev = Leveler(sampleRate: fs)
            lev.update(LevelerSettings(enabled: true, thresholdDb: -26, maxBoostDb: 2, gateDb: -50))
            let comp = Compressor(sampleRate: fs)
            comp.update(CompressorSettings(enabled: true, thresholdDb: -24, ratio: 2.5, attackMs: 8, releaseMs: 120, kneeDb: 6, makeupDb: 2))
            let de = DeEsser(sampleRate: fs)
            de.update(DeEsserSettings(enabled: deEsser, frequency: 5400, thresholdDb: -28, maxReductionDb: 4.5))
            let harsh = HarshnessControl(sampleRate: fs)
            harsh.update(HarshnessSettings(enabled: true, lowHz: 1500, highHz: 4600, thresholdDb: -26, maxReductionDb: 1.8))
            let eq = ParametricEQ(sampleRate: fs)
            eq.update(EQSettings(enabled: true, bands: [
                EQBand(kind: .peak, frequency: 260, gainDb: 1.2, q: 0.7, label: "厚度"),
                EQBand(kind: .peak, frequency: 2500, gainDb: -3, q: 0.9, label: "清晰/刺耳"),
                EQBand(kind: .highShelf, frequency: 10000, gainDb: 1, q: 0.707, label: "空气感"),
            ]))
            let sat = Saturator(sampleRate: fs, maxBlockSize: 512)
            sat.update(SaturationSettings(enabled: true, drive: 0.25, mix: 0.25, lowHz: 150, highHz: 2500, warmth: 0.6))
            var maxGR: Float = 0, maxDe: Float = 0, maxBoost: Float = 0
            A1T.processInBlocks(&x, block: 512) { p, n, _ in
                hp.process(p, frameCount: n)
                lev.process(p, frameCount: n)
                comp.process(p, frameCount: n)
                de.process(p, frameCount: n)
                harsh.process(p, frameCount: n)
                eq.process(p, frameCount: n)
                sat.process(p, frameCount: n)
                maxGR = max(maxGR, comp.gainReductionDb)
                maxDe = max(maxDe, de.gainReductionDb)
                maxBoost = max(maxBoost, lev.currentBoostDb)
            }
            return (x, maxGR, maxDe, maxBoost)
        }
        let (x, maxGR, maxDe, maxBoost) = chain(deEsser: true)
        let (xNoDe, _, _, _) = chain(deEsser: false)
        XCTAssertTrue(A1T.allFinite(x))
        let outLUFS = LoudnessMeter.integratedLUFS([x], sampleRate: fs)
        let outTP = LoudnessMeter.truePeakDb([x], sampleRate: fs)
        // > 6 kHz 能量：开齿音控制应比不开低；< 3 kHz 基本不变
        func bandEnergy(_ s: [Float], hp: Double?, lp: Double?) -> Double {
            var y = s
            y.withUnsafeMutableBufferPointer { p in
                if let h = hp { BiquadFilter(.highPass(frequency: h, q: 0.707, sampleRate: fs)).process(p.baseAddress!, frameCount: p.count) }
                if let l = lp { BiquadFilter(.lowPass(frequency: l, q: 0.707, sampleRate: fs)).process(p.baseAddress!, frameCount: p.count) }
            }
            return A1T.rms(y[...])
        }
        let hiDelta = A1T.db(bandEnergy(x, hp: 6000, lp: nil) / bandEnergy(xNoDe, hp: 6000, lp: nil))
        let loDelta = A1T.db(bandEnergy(x, hp: nil, lp: 3000) / bandEnergy(xNoDe, hp: nil, lp: 3000))
        print("[A1] 真实人声链路：输入 \(String(format: "%.2f", inLUFS)) LUFS → trim 后 -23 → 输出 \(String(format: "%.2f", outLUFS)) LUFS，真峰值 \(String(format: "%.2f", outTP)) dBTP；压缩最大 \(String(format: "%.1f", maxGR)) dB，齿音最大 \(String(format: "%.1f", maxDe)) dB，轻声提升最大 \(String(format: "%.1f", maxBoost)) dB；齿音控制使 >6 kHz 能量变化 \(String(format: "%.2f", hiDelta)) dB、<3 kHz 变化 \(String(format: "%.2f", loDelta)) dB")
        XCTAssertTrue(outLUFS > -30 && outLUFS < -15)
        XCTAssertGreaterThan(maxGR, 1)
        XCTAssertGreaterThan(maxDe, 0.5)
        XCTAssertLessThan(hiDelta, -0.3)
        XCTAssertLessThan(abs(loDelta), 0.2)
        A1T.writeWav([x], sampleRate: fs, name: "A1_vocal_chain.wav")
    }
}
