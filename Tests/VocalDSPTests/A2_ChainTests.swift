import XCTest
import VocalDSP

/// 人声通道、伴奏通道、母带
final class A2_ChainTests: XCTestCase {
    let fs = 44100.0

    /// 全部关闭的人声设置
    static func allOffVocal() -> VocalChainSettings {
        var v = VocalChainSettings()
        v.highPassEnabled = false
        v.leveler.enabled = false
        v.compressor.enabled = false
        v.deEsser.enabled = false
        v.harshness.enabled = false
        v.eq.enabled = false
        v.saturation.enabled = false
        v.room.enabled = false
        v.reverb.enabled = false
        v.delay.enabled = false
        return v
    }

    private func runChain(_ c: VocalChainProcessor, _ x: [Float], block: Int = 512) -> ([Float], [Float], [Float]) {
        var l = [Float](repeating: 0, count: x.count), r = l, act = l
        var i = 0
        while i < x.count {
            let n = min(block, x.count - i)
            x.withUnsafeBufferPointer { xp in
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        c.process(input: xp.baseAddress! + i, outL: lp.baseAddress! + i, outR: rp.baseAddress! + i, frameCount: n)
                    }
                }
            }
            for k in 0..<n { act[i + k] = c.activity[k] }
            i += n
        }
        return (l, r, act)
    }

    private func vocalBandNoise(_ seconds: Double, amp: Float = 0.1, seed: UInt64 = 5) -> [Float] {
        var hp = A2T.Biquad.make("hp", f: 150, q: 0.7071, fs: fs)
        var lp = A2T.Biquad.make("lp", f: 5000, q: 0.7071, fs: fs)
        return lp.run(hp.run(A2T.noise(Int(seconds * fs), amp: amp, seed: seed)))
    }

    // MARK: 人声通道

    /// 全部关闭：输出 = 输入 × 等功率声像（中间 −3 dB）
    func testChainTransparentWithPanLaw() {
        let x = A2T.noise(20000, amp: 0.2)
        for (pan, gl, gr) in [(0.0, 0.70710678, 0.70710678), (-1.0, 1.0, 0.0), (1.0, 0.0, 1.0), (0.5, cos(0.75 * Double.pi / 2), sin(0.75 * Double.pi / 2))] {
            let c = VocalChainProcessor(sampleRate: fs, maxBlockSize: 512)
            var s = A2_ChainTests.allOffVocal()
            s.pan = pan
            c.update(s)
            let (l, r, _) = runChain(c, x)
            var e: Float = 0
            for i in 0..<x.count {
                e = max(e, abs(l[i] - x[i] * Float(gl)), abs(r[i] - x[i] * Float(gr)))
            }
            XCTAssertLessThan(e, 1e-6, "pan=\(pan)")
        }
    }

    /// 低切 24 dB/oct：200 Hz 低切时 50 Hz 衰减 > 40 dB，1 kHz 基本不变
    func testHighPass24dB() throws {
        let c = VocalChainProcessor(sampleRate: fs, maxBlockSize: 512)
        var s = A2_ChainTests.allOffVocal()
        s.highPassEnabled = true
        s.highPassHz = 200
        c.update(s)
        let lo = A2T.sine(Int(fs), freq: 50, amp: 0.3)
        let (l, _, _) = runChain(c, lo)
        let att = 20 * log10(A2T.rms(l[22050...]) / (A2T.rms(lo[22050...]) * 0.70710678))
        let c2 = VocalChainProcessor(sampleRate: fs, maxBlockSize: 512)
        c2.update(s)
        let hi = A2T.sine(Int(fs), freq: 1000, amp: 0.3)
        let (l2, _, _) = runChain(c2, hi)
        let pass = 20 * log10(A2T.rms(l2[22050...]) / (A2T.rms(hi[22050...]) * 0.70710678))
        print(String(format: "[A2] 低切 200 Hz：50 Hz %.1f dB，1 kHz %.2f dB", att, pass))
        if BiquadCoefficients.highPass(frequency: 200, q: 0.7071, sampleRate: fs) == .identity {
            throw XCTSkip("A1 的 BiquadCoefficients 还是桩")
        }
        XCTAssertLessThan(att, -40)
        XCTAssertLessThan(abs(pass), 0.2)
    }

    /// 混响发送电平：levelDb ≈ 输出里湿声比干声低多少 dB
    func testReverbSendLevelCalibration() {
        let x = vocalBandNoise(10)
        for level in [-10.0, -23.0] {
            var s = A2_ChainTests.allOffVocal()
            let dryChain = VocalChainProcessor(sampleRate: fs, maxBlockSize: 512)
            dryChain.update(s)
            let (dl, _, _) = runChain(dryChain, x)
            s.reverb = ReverbSettings()
            s.reverb.enabled = true
            s.reverb.levelDb = level
            s.reverb.lowCutHz = 100
            s.reverb.highCutHz = 12000
            let wetChain = VocalChainProcessor(sampleRate: fs, maxBlockSize: 512)
            wetChain.update(s)
            let (wl, _, _) = runChain(wetChain, x)
            var wet = [Float](repeating: 0, count: x.count)
            for i in 0..<x.count { wet[i] = wl[i] - dl[i] }
            let ratio = 20 * log10(A2T.rms(wet[Int(3 * fs)...]) / A2T.rms(dl[Int(3 * fs)...]))
            print(String(format: "[A2] 主混响 levelDb=%.0f → 湿声/干声 %.2f dB", level, ratio))
            XCTAssertEqual(ratio, level, accuracy: 2.0)
        }
    }

    /// 避让：持续唱（活动度≈1）时混响降低约 duckingDb
    func testReverbDuckingFollowsActivity() throws {
        let x = vocalBandNoise(6, amp: 0.3)
        func wetRms(ducking: Double) -> (Double, Float) {
            var s = A2_ChainTests.allOffVocal()
            let d = VocalChainProcessor(sampleRate: fs, maxBlockSize: 512)
            d.update(s)
            let (dl, _, _) = runChain(d, x)
            s.reverb.enabled = true
            s.reverb.levelDb = -10
            s.reverb.duckingDb = ducking
            let w = VocalChainProcessor(sampleRate: fs, maxBlockSize: 512)
            w.update(s)
            let (wl, _, act) = runChain(w, x)
            var wet = [Float](repeating: 0, count: x.count)
            for i in 0..<x.count { wet[i] = wl[i] - dl[i] }
            return (A2T.rms(wet[Int(3 * fs)...]), act[Int(4 * fs)])
        }
        let (plain, act) = wetRms(ducking: 0)
        if act == 0 { throw XCTSkip("A1 的 ActivityDetector 还是桩") }
        let (ducked, _) = wetRms(ducking: 12)
        let diff = 20 * log10(ducked / plain)
        print(String(format: "[A2] 混响避让 12 dB（活动度 %.2f）：湿声变化 %.2f dB", act, diff))
        XCTAssertGreaterThan(act, 0.9)
        XCTAssertEqual(diff, -12, accuracy: 1.5)
    }

    /// 效果开关、低切开关、声像大幅变化不爆音；关闭后的效果不再输出
    func testChainTogglesAreSmooth() {
        let total = Int(6 * fs)
        let x = A2T.sine(total, freq: 220, amp: 0.25)
        let c = VocalChainProcessor(sampleRate: fs, maxBlockSize: 256)
        var s = A2_ChainTests.allOffVocal()
        s.reverb.enabled = true
        s.reverb.highCutHz = 3000
        s.room.enabled = true
        s.room.highCutHz = 3000
        s.delay.enabled = true
        s.delay.highCutHz = 3000
        c.update(s)
        var l = [Float](repeating: 0, count: total), r = l
        var i = 0, step = 0
        while i < total {
            let n = min(256, total - i)
            if i > 0 && i % (256 * 40) == 0 {
                step += 1
                s.reverb.enabled.toggle()
                if step % 2 == 0 { s.delay.enabled.toggle() }
                if step % 3 == 0 { s.room.enabled.toggle() }
                s.highPassEnabled.toggle()
                s.highPassHz = step % 2 == 0 ? 60 : 250
                s.pan = step % 2 == 0 ? -0.8 : 0.8
                s.volumeDb = step % 2 == 0 ? -12 : 3
                s.reverb.levelDb = step % 2 == 0 ? -30 : -6
                c.update(s)
            }
            x.withUnsafeBufferPointer { xp in
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        c.process(input: xp.baseAddress! + i, outL: lp.baseAddress! + i, outR: rp.baseAddress! + i, frameCount: n)
                    }
                }
            }
            i += n
        }
        XCTAssertTrue(A2T.allFinite(l) && A2T.allFinite(r))
        let p = max(A2T.peak(A2T.highPass4(l, f: 4000)[...]), A2T.peak(A2T.highPass4(r, f: 4000)[...]))
        print(String(format: "[A2] 人声通道开关切换：4 kHz 以上瞬态峰值 %.1f dBFS", 20 * log10(Double(max(p, 1e-12)))))
        XCTAssertLessThan(p, 0.01)

        // 关闭全部空间效果后，等尾巴淡出，输出回到纯干声
        s = A2_ChainTests.allOffVocal()
        c.update(s)
        let y = A2T.noise(Int(fs), amp: 0.1)
        let (l2, _, _) = runChain(c, y)
        var e: Float = 0
        for k in Int(0.8 * fs)..<y.count { e = max(e, abs(l2[k] - y[k] * 0.70710678)) }
        XCTAssertLessThan(e, 1e-5)
    }

    // MARK: 伴奏通道

    private func runBacking(_ b: BackingProcessor, _ l: [Float], _ r: [Float], activity: Float, block: Int = 512) -> ([Float], [Float]) {
        var ol = l, or = r
        let act = [Float](repeating: activity, count: block)
        var i = 0
        while i < l.count {
            let n = min(block, l.count - i)
            ol.withUnsafeMutableBufferPointer { lp in
                or.withUnsafeMutableBufferPointer { rp in
                    act.withUnsafeBufferPointer { ap in
                        b.process(left: lp.baseAddress! + i, right: rp.baseAddress! + i, activity: ap.baseAddress!, frameCount: n)
                    }
                }
            }
            i += n
        }
        return (ol, or)
    }

    func testBackingTransparentWithoutActivity() {
        let l = A2T.noise(30000, amp: 0.3, seed: 1), r = A2T.noise(30000, amp: 0.3, seed: 2)
        let b = BackingProcessor(sampleRate: fs, maxBlockSize: 512)
        b.update(BackingSettings())
        let (ol, or) = runBacking(b, l, r, activity: 0)
        var e: Float = 0
        for i in 0..<l.count { e = max(e, abs(ol[i] - l[i]), abs(or[i] - r[i])) }
        XCTAssertLessThan(e, 1e-6)

        // 音量 + inputTrim
        let b2 = BackingProcessor(sampleRate: fs, maxBlockSize: 512)
        b2.update(BackingSettings(inputTrimDb: -3, volumeDb: -3, duckingEnabled: false))
        let (ol2, _) = runBacking(b2, l, r, activity: 1)
        XCTAssertEqual(A2T.rms(ol2) / A2T.rms(l), dbToGain(-6), accuracy: 1e-4)
    }

    func testBackingDuckingBands() throws {
        if BiquadCoefficients.bandPass(frequency: 267, q: 0.9, sampleRate: fs) == .identity {
            throw XCTSkip("A1 的 BiquadCoefficients 还是桩")
        }
        let n = Int(2 * fs)
        func measure(_ freq: Double, side: Bool, settings: BackingSettings, activity: Float) -> Double {
            let s = A2T.sine(n, freq: freq, amp: 0.2)
            let r = side ? s.map { -$0 } : s
            let b = BackingProcessor(sampleRate: fs, maxBlockSize: 512)
            b.update(settings)
            let (ol, _) = runBacking(b, s, r, activity: activity)
            return 20 * log10(A2T.rms(ol[Int(fs)...]) / A2T.rms(s[Int(fs)...]))
        }
        let st = BackingSettings(duckingEnabled: true, duckLowMidDb: 4, duckPresenceDb: 5, duckBroadbandDb: 0)
        let lowMid = measure(267, side: false, settings: st, activity: 1)
        let pres = measure(2161, side: false, settings: st, activity: 1)
        let sideLow = measure(267, side: true, settings: st, activity: 1)
        let far = measure(8000, side: false, settings: st, activity: 1)
        let idle = measure(267, side: false, settings: st, activity: 0)
        var off = st
        off.duckingEnabled = false
        let disabled = measure(267, side: false, settings: off, activity: 1)
        var broad = st
        broad.duckBroadbandDb = 3
        let broad8k = measure(8000, side: true, settings: broad, activity: 1)
        print(String(format: "[A2] 伴奏让位：267 Hz %.2f dB，2.16 kHz %.2f dB，侧声道 267 Hz %.2f dB，8 kHz %.2f dB，不唱时 %.2f dB，关闭 %.2f dB，整体 3 dB → %.2f dB",
                     lowMid, pres, sideLow, far, idle, disabled, broad8k))
        XCTAssertEqual(lowMid, -4, accuracy: 0.5)
        XCTAssertEqual(pres, -5, accuracy: 0.7)
        XCTAssertEqual(sideLow, 0, accuracy: 0.01)
        XCTAssertGreaterThan(far, -0.6)
        XCTAssertEqual(idle, 0, accuracy: 0.01)
        XCTAssertEqual(disabled, 0, accuracy: 0.01)
        XCTAssertEqual(broad8k, -3, accuracy: 0.1)
    }

    func testBackingHighShelf() throws {
        if BiquadCoefficients.highShelf(frequency: 6200, q: 0.7071, gainDb: 6, sampleRate: fs) == .identity {
            throw XCTSkip("A1 的 BiquadCoefficients 还是桩")
        }
        let s = A2T.sine(Int(fs), freq: 14000, amp: 0.1)
        let b = BackingProcessor(sampleRate: fs, maxBlockSize: 512)
        b.update(BackingSettings(duckingEnabled: false, highShelfDb: 6))
        let (ol, _) = runBacking(b, s, s, activity: 0)
        let g = 20 * log10(A2T.rms(ol[22050...]) / A2T.rms(s[22050...]))
        print(String(format: "[A2] 伴奏高架 +6 dB @14 kHz → %.2f dB", g))
        XCTAssertEqual(g, 6, accuracy: 0.6)
    }

    // MARK: 母带

    func testMasterMakeupAndSafetyClip() {
        let m = MasterProcessor(sampleRate: fs, maxBlockSize: 512)
        m.update(MasterSettings(normalize: true, targetLUFS: -14, ceilingDbTP: -1, limiterEnabled: false))
        m.setMakeupGainDb(6)
        var l = A2T.sine(2048, freq: 440, amp: 0.05), r = l
        let ref = l
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                m.process(left: lp.baseAddress!, right: rp.baseAddress!, frameCount: 2048)
            }
        }
        let lat = m.latencyFrames
        var e: Float = 0
        for i in 0..<(2048 - lat) { e = max(e, abs(l[i + lat] - ref[i] * Float(dbToGain(6)))) }
        XCTAssertLessThan(e, 1e-6)

        // makeup 变化是平滑的
        m.setMakeupGainDb(-6)
        var c = [Float](repeating: 0.1, count: 8192), c2 = c
        c.withUnsafeMutableBufferPointer { lp in
            c2.withUnsafeMutableBufferPointer { rp in
                m.process(left: lp.baseAddress!, right: rp.baseAddress!, frameCount: 8192)
            }
        }
        var maxStep: Float = 0
        for i in (lat + 2)..<8192 { maxStep = max(maxStep, abs(c[i] - c[i - 1])) }
        XCTAssertLessThan(maxStep, 1e-4)
        XCTAssertLessThan(c[lat + 1], 0.1 * Float(dbToGain(6)) + 1e-6)
        XCTAssertEqual(c[8191], 0.1 * Float(dbToGain(-6)), accuracy: 0.1 * Float(dbToGain(-6)) * 0.1)

        // 软削波：超出 0.999 才起作用，输出不超过 1，NaN → 0
        let m2 = MasterProcessor(sampleRate: fs, maxBlockSize: 512)
        m2.update(MasterSettings(limiterEnabled: false))
        let vals: [Float] = [0.5, -0.9, 0.999, 1.5, -3, 20, .nan, .infinity, 0.25]
        let lat2 = m2.latencyFrames
        var x = [Float](repeating: 0, count: 600)
        for (k, v) in vals.enumerated() { x[100 + k * 40] = v }
        var y = x
        x.withUnsafeMutableBufferPointer { lp in
            y.withUnsafeMutableBufferPointer { rp in
                m2.process(left: lp.baseAddress!, right: rp.baseAddress!, frameCount: 600)
            }
        }
        func at(_ k: Int) -> Float { x[100 + k * 40 + lat2] }
        XCTAssertEqual(at(0), 0.5); XCTAssertEqual(at(1), -0.9); XCTAssertEqual(at(2), 0.999); XCTAssertEqual(at(8), 0.25)
        for v in x { XCTAssertTrue(v.isFinite); XCTAssertLessThanOrEqual(abs(v), 1.0) }
        XCTAssertGreaterThan(at(3), 0.999)
        XCTAssertLessThan(at(4), -0.999)
        XCTAssertEqual(m2.latencyFrames, Limiter(sampleRate: fs, maxBlockSize: 512).latencyFrames)
    }
}
