import XCTest
import VocalDSP

final class A2_MixEngineTests: XCTestCase {
    let fs = 44100.0

    // MARK: 素材与设置

    /// 全部效果开启（两个混响 + 延迟 + 饱和 + 所有动态 + 伴奏让位）
    static func fullSettings() -> MixSettings {
        var v = VocalChainSettings()
        v.inputTrimDb = 4
        v.highPassEnabled = true
        v.highPassHz = 84
        v.leveler = LevelerSettings(enabled: true, thresholdDb: -26, maxBoostDb: 1.9, gateDb: -50)
        v.compressor = CompressorSettings(enabled: true, thresholdDb: -22, ratio: 2.5, attackMs: 8, releaseMs: 120, kneeDb: 6, makeupDb: 1)
        v.deEsser = DeEsserSettings(enabled: true, frequency: 5400, thresholdDb: -28, maxReductionDb: 4.5)
        v.harshness = HarshnessSettings(enabled: true, lowHz: 1500, highHz: 4600, thresholdDb: -26, maxReductionDb: 2)
        var bands = EQSettings.defaultBands
        bands[1].gainDb = 1.2
        bands[3].gainDb = -3
        bands[5].gainDb = 1.5
        v.eq = EQSettings(enabled: true, bands: bands)
        v.saturation = SaturationSettings(enabled: true, drive: 0.35, mix: 0.3, lowHz: 165, highHz: 1850, warmth: 0.5)
        v.room = ReverbSettings(enabled: true, preDelayMs: 24, decaySeconds: 0.46, highDecayRatio: 0.63, size: 0.25, diffusion: 0.8,
                                lowCutHz: 300, highCutHz: 8000, width: 0.8, levelDb: -22, duckingDb: 2)
        v.reverb = ReverbSettings(enabled: true, preDelayMs: 61, decaySeconds: 1.78, highDecayRatio: 0.52, size: 0.65, diffusion: 0.8,
                                  lowCutHz: 250, highCutHz: 7000, width: 1, levelDb: -19, duckingDb: 4)
        v.delay = DelaySettings(enabled: true, leftMs: 217, rightMs: 326, feedback: 0.3, lowCutHz: 400, highCutHz: 4500, levelDb: -24, duckingDb: 6)
        let b = BackingSettings(inputTrimDb: 4, volumeDb: -1, duckingEnabled: true, duckLowMidDb: 1.25, duckPresenceDb: 1.95, duckBroadbandDb: 0.5, highShelfDb: -1)
        return MixSettings(vocal: v, backing: b, master: MasterSettings(normalize: true, targetLUFS: -12, ceilingDbTP: -1.5, limiterEnabled: true))
    }

    /// 全部关闭
    static func allOffSettings() -> MixSettings {
        var s = MixSettings()
        s.vocal = A2_ChainTests.allOffVocal()
        s.backing = BackingSettings(inputTrimDb: 0, volumeDb: 0, duckingEnabled: false, duckLowMidDb: 0, duckPresenceDb: 0, duckBroadbandDb: 0, highShelfDb: 0)
        return s
    }

    /// 合成“歌声”：带颤音的谐波音 + 气声，唱 0.8 s 停 0.3 s
    static func syntheticVocal(seconds: Double, fs: Double = 44100) -> [Float] {
        let n = Int(seconds * fs)
        var out = [Float](repeating: 0, count: n)
        let noise = A2T.noise(n, amp: 1, seed: 77)
        var phase = 0.0
        let notes = [220.0, 246.9, 277.2, 329.6, 293.7, 261.6]
        for i in 0..<n {
            let t = Double(i) / fs
            let cyc = t.truncatingRemainder(dividingBy: 1.1)
            let env: Double = cyc < 0.8 ? min(1, cyc / 0.03) * min(1, (0.8 - cyc) / 0.05) : 0
            let f0 = notes[Int(t / 1.1) % notes.count] * (1 + 0.006 * sin(2 * Double.pi * 5.5 * t))
            phase += 2 * Double.pi * f0 / fs
            var v = 0.0
            for h in 1...12 { v += sin(Double(h) * phase) / Double(h * h) * (h == 3 ? 2.0 : 1.0) }
            out[i] = Float(0.12 * env * v) + Float(0.004 * env) * noise[i]
        }
        return out
    }

    static func syntheticBacking(seconds: Double, fs: Double = 44100) -> ([Float], [Float]) {
        let n = Int(seconds * fs)
        let a = A2T.noise(n, amp: 0.05, seed: 11), b = A2T.noise(n, amp: 0.05, seed: 12)
        var l = [Float](repeating: 0, count: n), r = l
        for i in 0..<n {
            let t = Double(i) / fs
            let chord = 0.05 * (sin(2 * Double.pi * 110 * t) + 0.7 * sin(2 * Double.pi * 164.8 * t) + 0.5 * sin(2 * Double.pi * 659.3 * t))
            l[i] = Float(chord) + a[i] * 0.3 + b[i] * 0.1
            r[i] = Float(chord) + b[i] * 0.3 + a[i] * 0.1
        }
        return (l, r)
    }

    /// 用引擎处理（按 block 分块）
    static func render(_ e: MixEngine, vocal: [Float], backing: ([Float], [Float])?, block: Int,
                       between: ((Int) -> Void)? = nil) -> ([Float], [Float]) {
        let n = vocal.count
        var l = [Float](repeating: 0, count: n), r = l
        var i = 0
        while i < n {
            let m = min(block, n - i)
            between?(i)
            vocal.withUnsafeBufferPointer { vp in
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        if let (bl, br) = backing {
                            bl.withUnsafeBufferPointer { blp in
                                br.withUnsafeBufferPointer { brp in
                                    e.process(vocal: vp.baseAddress! + i, backingL: blp.baseAddress! + i, backingR: brp.baseAddress! + i,
                                              outL: lp.baseAddress! + i, outR: rp.baseAddress! + i, frameCount: m)
                                }
                            }
                        } else {
                            e.process(vocal: vp.baseAddress! + i, backingL: nil, backingR: nil,
                                      outL: lp.baseAddress! + i, outR: rp.baseAddress! + i, frameCount: m)
                        }
                    }
                }
            }
            i += m
        }
        return (l, r)
    }

    private func realMaterial(seconds: Double?) -> (vocal: [Float], backing: ([Float], [Float]))? {
        guard let v = A2T.loadMono(A2T.workDir + "Vocal.wav"), let b = A2T.loadStereo(A2T.workDir + "rest.wav") else { return nil }
        let n = min(v.samples.count, b.l.count, seconds.map { Int($0 * fs) } ?? Int.max)
        return (Array(v.samples[0..<n]), (Array(b.l[0..<n]), Array(b.r[0..<n])))
    }

    // MARK: 测试

    /// 结果与块大小无关：64 / 512 / 4096 的输出差 < −100 dB
    func testBlockSizeIndependence() {
        var materials: [(String, [Float], ([Float], [Float])?)] = []
        let sv = A2_MixEngineTests.syntheticVocal(seconds: 6)
        materials.append(("合成", sv, A2_MixEngineTests.syntheticBacking(seconds: 6)))
        materials.append(("合成无伴奏", sv, nil))
        if let real = realMaterial(seconds: 12) { materials.append(("真实素材", real.vocal, real.backing)) }
        for (name, vocal, backing) in materials {
            var outs: [([Float], [Float])] = []
            for block in [4096, 512, 64] {
                let e = MixEngine(sampleRate: fs, maxBlockSize: 4096)
                e.setSettings(A2_MixEngineTests.fullSettings())
                e.setMakeupGainDb(3)
                outs.append(A2_MixEngineTests.render(e, vocal: vocal, backing: backing, block: block))
            }
            let ref = outs[0]
            let pk = Double(max(A2T.peak(ref.0[...]), A2T.peak(ref.1[...])))
            for (k, o) in outs.enumerated().dropFirst() {
                var d: Float = 0
                for i in 0..<o.0.count { d = max(d, abs(o.0[i] - ref.0[i]), abs(o.1[i] - ref.1[i])) }
                let db = 20 * log10(max(Double(d), 1e-30) / pk)
                print(String(format: "[A2] 块大小无关（%@）：块 %d 与 4096 的最大差 %.1f dB", name, [4096, 512, 64][k], db))
                XCTAssertLessThan(db, -100, name)
            }
            XCTAssertTrue(A2T.allFinite(ref.0) && A2T.allFinite(ref.1))
        }
    }

    /// 全部效果关闭、音量 0 dB、无伴奏：输出 = 输入 × 0.7071（中间声像），只有母带延迟
    func testTransparentWhenAllOff() {
        let x = A2T.noise(Int(2 * fs), amp: 0.2, seed: 21)
        let e = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        e.setSettings(A2_MixEngineTests.allOffSettings())
        let lat = e.latencyFrames
        let (l, r) = A2_MixEngineTests.render(e, vocal: x, backing: nil, block: 777)
        var err: Float = 0
        for i in 0..<(x.count - lat) {
            err = max(err, abs(l[i + lat] - x[i] * 0.70710678), abs(r[i + lat] - x[i] * 0.70710678))
        }
        for i in 0..<lat { err = max(err, abs(l[i]), abs(r[i])) }
        print(String(format: "[A2] 全关透明度：延迟 %d 样本，最大误差 %.2e", lat, Double(err)))
        XCTAssertLessThan(err, 1e-6)

        // 带伴奏（不让位、无高架）：输出 = 人声 × 0.7071 + 伴奏
        let (bl, br) = (A2T.noise(x.count, amp: 0.1, seed: 31), A2T.noise(x.count, amp: 0.1, seed: 32))
        let e2 = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        e2.setSettings(A2_MixEngineTests.allOffSettings())
        let (l2, r2) = A2_MixEngineTests.render(e2, vocal: x, backing: (bl, br), block: 512)
        var err2: Float = 0
        for i in 0..<(x.count - lat) {
            err2 = max(err2, abs(l2[i + lat] - (x[i] * 0.70710678 + bl[i])), abs(r2[i + lat] - (x[i] * 0.70710678 + br[i])))
        }
        XCTAssertLessThan(err2, 1e-5)
    }

    /// A/B 原声：输出 = (人声×trim + 伴奏×trim) × bypassGain（经过限幅器，不经过效果和 makeup）
    func testBypassPath() {
        let v = A2_MixEngineTests.syntheticVocal(seconds: 3)
        let (bl, br) = A2_MixEngineTests.syntheticBacking(seconds: 3)
        let e = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        var s = A2_MixEngineTests.fullSettings()
        s.vocal.inputTrimDb = 3
        s.backing.inputTrimDb = -2
        e.setSettings(s)
        e.setMakeupGainDb(6)
        e.setBypass(true, gainDb: -4)
        let (l, r) = A2_MixEngineTests.render(e, vocal: v, backing: (bl, br), block: 512)
        let lat = e.latencyFrames
        let tv = Float(dbToGain(3)), tb = Float(dbToGain(-2)), g = Float(dbToGain(-4))
        var err: Float = 0
        for i in 0..<(v.count - lat) {
            err = max(err, abs(l[i + lat] - (v[i] * tv + bl[i] * tb) * g), abs(r[i + lat] - (v[i] * tv + br[i] * tb) * g))
        }
        print(String(format: "[A2] A/B 原声路径最大误差 %.2e", Double(err)))
        XCTAssertLessThan(err, 1e-5)
    }

    /// A/B 来回切换、静音切换都不爆音
    func testBypassAndMuteTogglesSmooth() {
        let n = Int(6 * fs)
        let v = A2T.sine(n, freq: 220, amp: 0.2)
        let bl = A2T.sine(n, freq: 330, amp: 0.1), br = A2T.sine(n, freq: 165, amp: 0.1)
        var s = A2_MixEngineTests.fullSettings()
        s.vocal.saturation.enabled = false
        s.vocal.deEsser.enabled = false
        s.vocal.eq.bands[5].gainDb = 0
        s.vocal.reverb.highCutHz = 3000
        s.vocal.room.highCutHz = 3000
        s.vocal.delay.highCutHz = 3000
        let e = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        e.setSettings(s)
        e.setMakeupGainDb(4)
        var step = 0
        let (l, r) = A2_MixEngineTests.render(e, vocal: v, backing: (bl, br), block: 256) { i in
            if i > 0 && i % (256 * 50) == 0 {
                step += 1
                e.setBypass(step % 2 == 1, gainDb: step % 4 == 1 ? 2 : -5)
                if step % 3 == 0 { e.setMonitor(vocalMuted: step % 2 == 0, backingMuted: step % 5 == 0) }
                if step % 4 == 0 { e.setMakeupGainDb(step % 8 == 0 ? -3 : 5) }
            }
        }
        XCTAssertTrue(A2T.allFinite(l) && A2T.allFinite(r))
        let p = max(A2T.peak(A2T.highPass4(l, f: 4000)[4410...]), A2T.peak(A2T.highPass4(r, f: 4000)[4410...]))
        print(String(format: "[A2] A/B、静音、makeup 切换：4 kHz 以上瞬态峰值 %.1f dBFS（切换 %d 次）", 20 * log10(Double(max(p, 1e-12))), step))
        XCTAssertLessThan(p, 0.01)
    }

    /// 试听静音：人声静音且无伴奏 → 输出归零；伴奏静音 → 与无伴奏时完全相同
    func testMonitorMutes() {
        let v = A2_MixEngineTests.syntheticVocal(seconds: 2)
        let (bl, br) = A2_MixEngineTests.syntheticBacking(seconds: 2)
        let e = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        e.setSettings(A2_MixEngineTests.fullSettings())
        e.setMonitor(vocalMuted: true, backingMuted: false)
        let (l, _) = A2_MixEngineTests.render(e, vocal: v, backing: nil, block: 512)
        XCTAssertLessThan(A2T.peak(l[...]), 1e-7)

        let e1 = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        e1.setSettings(A2_MixEngineTests.fullSettings())
        e1.setMonitor(vocalMuted: false, backingMuted: true)
        let (a, _) = A2_MixEngineTests.render(e1, vocal: v, backing: (bl, br), block: 512)
        let e2 = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        e2.setSettings(A2_MixEngineTests.fullSettings())
        let (b, _) = A2_MixEngineTests.render(e2, vocal: v, backing: nil, block: 512)
        var d: Float = 0
        for i in 0..<a.count { d = max(d, abs(a[i] - b[i])) }
        XCTAssertLessThan(d, 1e-6)
    }

    /// 处理中途大幅、随机地改设置：不出现 NaN，输出不超过满幅
    func testDrasticSettingChangesStayFinite() {
        let n = Int(10 * fs)
        let v = A2_MixEngineTests.syntheticVocal(seconds: 10).map { $0 * 3 }
        let (bl, br) = A2_MixEngineTests.syntheticBacking(seconds: 10)
        let e = MixEngine(sampleRate: fs, maxBlockSize: 512)
        e.setSettings(A2_MixEngineTests.fullSettings())
        var rng: UInt64 = 2024
        func rand() -> Double {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Double(rng >> 11) / Double(1 << 53)
        }
        let (l, r) = A2_MixEngineTests.render(e, vocal: v, backing: (bl, br), block: 512) { i in
            guard i % 2048 == 0 else { return }
            var s = A2_MixEngineTests.fullSettings()
            s.vocal.inputTrimDb = rand() * 40 - 10
            s.vocal.highPassEnabled = rand() > 0.5
            s.vocal.highPassHz = 20 + rand() * 280
            s.vocal.compressor.ratio = 1 + rand() * 19
            s.vocal.compressor.thresholdDb = -50 + rand() * 50
            s.vocal.eq.bands[2].gainDb = rand() * 36 - 18
            s.vocal.saturation.drive = rand()
            s.vocal.saturation.enabled = rand() > 0.3
            s.vocal.reverb.decaySeconds = 0.1 + rand() * 7.9
            s.vocal.reverb.size = rand()
            s.vocal.reverb.preDelayMs = rand() * 200
            s.vocal.reverb.enabled = rand() > 0.2
            s.vocal.room.enabled = rand() > 0.5
            s.vocal.reverb.levelDb = -60 + rand() * 60
            s.vocal.delay.leftMs = 1 + rand() * 1999
            s.vocal.delay.feedback = rand() * 0.85
            s.vocal.delay.enabled = rand() > 0.3
            s.vocal.volumeDb = -60 + rand() * 72
            s.vocal.pan = rand() * 2 - 1
            s.backing.volumeDb = -60 + rand() * 72
            s.backing.highShelfDb = rand() * 12 - 6
            s.backing.duckingEnabled = rand() > 0.5
            s.master.ceilingDbTP = -3 + rand() * 2.9
            s.master.limiterEnabled = rand() > 0.2
            e.setSettings(s)
            e.setMakeupGainDb(rand() * 30 - 10)
            if rand() > 0.8 { e.setBypass(rand() > 0.5, gainDb: rand() * 20 - 10) }
        }
        XCTAssertTrue(A2T.allFinite(l) && A2T.allFinite(r))
        let pk = max(A2T.peak(l[...]), A2T.peak(r[...]))
        print(String(format: "[A2] 随机大幅改参数 10 s：输出峰值 %.4f", Double(pk)))
        XCTAssertLessThanOrEqual(pk, 1.0)
        XCTAssertEqual(l.count, n)
    }

    /// 表头：处理后能读到合理的值；reset 清空声音状态
    func testMetersAndReset() {
        let v = A2_MixEngineTests.syntheticVocal(seconds: 3)
        let (bl, br) = A2_MixEngineTests.syntheticBacking(seconds: 3)
        let e = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        e.setSettings(A2_MixEngineTests.fullSettings())
        e.setMakeupGainDb(6)
        _ = A2_MixEngineTests.render(e, vocal: Array(v[0..<Int(0.75 * fs)]), backing: (Array(bl[0..<Int(0.75 * fs)]), Array(br[0..<Int(0.75 * fs)])), block: 512)
        let m = e.meters()
        print("[A2] 表头：人声峰值 \(m.vocalPeakDb) 伴奏峰值 \(m.backingPeakDb) 输出 \(m.outputPeakLDb)/\(m.outputPeakRDb) 压缩 \(m.compressorGRDb) 齿音 \(m.deEsserGRDb) 刺耳 \(m.harshnessGRDb) 限幅 \(m.limiterGRDb) 活动度 \(m.vocalActivity) 瞬时 \(m.momentaryLUFS) 短期 \(m.shortTermLUFS)")
        XCTAssertGreaterThan(m.vocalPeakDb, -40)
        XCTAssertGreaterThan(m.backingPeakDb, -40)
        XCTAssertGreaterThan(m.outputPeakLDb, -40)
        XCTAssertGreaterThan(m.outputPeakRDb, -40)
        XCTAssertGreaterThan(m.vocalActivity, 0.5)
        XCTAssertGreaterThanOrEqual(m.compressorGRDb, 0)
        XCTAssertGreaterThanOrEqual(m.limiterGRDb, 0)
        XCTAssertLessThanOrEqual(m.outputPeakLDb, 0.01)

        // reset 后：静音输入 → 输出全 0（混响尾巴被清空）
        e.reset()
        let (l, r) = A2_MixEngineTests.render(e, vocal: [Float](repeating: 0, count: 20000), backing: nil, block: 512)
        XCTAssertLessThan(max(A2T.peak(l[...]), A2T.peak(r[...])), 1e-9)
        XCTAssertEqual(e.meters().outputPeakLDb, -120)
    }

    /// 频谱抽头能收到数据（人声干声 + 输出）
    func testSpectrumTaps() {
        let v = Array(A2_MixEngineTests.syntheticVocal(seconds: 1)[0..<Int(0.75 * fs)])   // 停在唱的地方
        let e = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        e.setSettings(A2_MixEngineTests.fullSettings())
        let vt = SpectrumAnalyzer(fftSize: 4096), ot = SpectrumAnalyzer(fftSize: 4096)
        e.setTaps(vocal: vt, output: ot)
        _ = A2_MixEngineTests.render(e, vocal: v, backing: nil, block: 512)
        let sv = vt.spectrum(sampleRate: fs, pointCount: 64), so = ot.spectrum(sampleRate: fs, pointCount: 64)
        XCTAssertEqual(sv.count, 64)
        XCTAssertEqual(so.count, 64)
        XCTAssertTrue(sv.allSatisfy { $0.isFinite } && so.allSatisfy { $0.isFinite })
        if (sv.max() ?? -120) > -120 || (so.max() ?? -120) > -120 {
            XCTAssertGreaterThan(sv.max() ?? -120, -60)
            XCTAssertGreaterThan(so.max() ?? -120, -60)
        }
        print("[A2] 频谱抽头：人声最大 \(sv.max() ?? -120) dB，输出最大 \(so.max() ?? -120) dB")
    }

    /// 性能：95 秒立体声、全部效果开启（release 下 < 3 秒）
    func testPerformance95Seconds() throws {
        let seconds = 95.0
        let vocal: [Float], backing: ([Float], [Float])
        if let real = realMaterial(seconds: seconds), real.vocal.count > Int(90 * fs) {
            vocal = real.vocal
            backing = real.backing
        } else {
            vocal = A2_MixEngineTests.syntheticVocal(seconds: seconds)
            backing = A2_MixEngineTests.syntheticBacking(seconds: seconds)
        }
        for block in [4096, 512] {
            let e = MixEngine(sampleRate: fs, maxBlockSize: 4096)
            e.setSettings(A2_MixEngineTests.fullSettings())
            e.setMakeupGainDb(2)
            let t0 = Date()
            let (l, r) = A2_MixEngineTests.render(e, vocal: vocal, backing: backing, block: block)
            let dt = Date().timeIntervalSince(t0)
            print(String(format: "[A2] 性能：%.1f 秒音频（块 %d），全部效果开启，MixEngine 用时 %.3f 秒（实时倍数 %.0f×）",
                         Double(vocal.count) / fs, block, dt, Double(vocal.count) / fs / dt))
            XCTAssertTrue(A2T.allFinite(l) && A2T.allFinite(r))
            #if DEBUG
            // debug 构建不做时间断言（只打印）
            #else
            XCTAssertLessThan(dt, 3.0)
            #endif
        }
    }

    /// 用真实素材渲染一版试听文件（温润贴耳风格的参数），写到临时目录，供人工试听
    func testRenderListeningDemo() throws {
        #if DEBUG
        let seconds: Double? = 30
        #else
        let seconds: Double? = nil
        #endif
        guard let real = realMaterial(seconds: seconds) else { throw XCTSkip("没有测试素材") }
        var s = A2_MixEngineTests.fullSettings()
        // 偏“温润贴耳”：混响很轻、无延迟
        s.vocal.room.enabled = false
        s.vocal.delay.enabled = false
        s.vocal.reverb = ReverbSettings(enabled: true, preDelayMs: 62, decaySeconds: 1.15, highDecayRatio: 0.55, size: 0.55, diffusion: 0.8,
                                        lowCutHz: 250, highCutHz: 7000, width: 1, levelDb: -23, duckingDb: 0)
        let e = MixEngine(sampleRate: fs, maxBlockSize: 4096)
        e.setSettings(s)
        e.setMakeupGainDb(6)
        let (l, r) = A2_MixEngineTests.render(e, vocal: real.vocal, backing: real.backing, block: 4096)
        let lat = e.latencyFrames
        let path = A2T.scratch + "demo-warm.wav"
        A2T.writeStereo(path, Array(l[lat...]), Array(r[lat...]), sampleRate: fs)
        print("[A2] 试听文件：\(path)")
        // 纯混响湿声（主混响 0 dB、无干声），检查尾巴的听感
        var w = A2_MixEngineTests.allOffSettings()
        w.vocal.reverb = s.vocal.reverb
        w.vocal.reverb.levelDb = 0
        w.vocal.volumeDb = 0
        w.vocal.inputTrimDb = 4
        let e2 = MixEngine(sampleRate: fs, maxBlockSize: 4096)
        e2.setSettings(w)
        let (dl, dr) = A2_MixEngineTests.render(e2, vocal: real.vocal, backing: nil, block: 4096)
        A2T.writeStereo(A2T.scratch + "demo-reverb-only.wav", dl, dr, sampleRate: fs)
        XCTAssertTrue(A2T.allFinite(l) && A2T.allFinite(r))
    }
}
