import XCTest
import VocalDSP

final class A2_ReverbTests: XCTestCase {
    let fs = 44100.0

    private func flatSettings(decay: Double, size: Double = 0.6, ratio: Double = 1.0) -> ReverbSettings {
        ReverbSettings(enabled: true, preDelayMs: 0, decaySeconds: decay, highDecayRatio: ratio, size: size, diffusion: 0.75,
                       lowCutHz: 20, highCutHz: 20000, width: 1, levelDb: 0, duckingDb: 0)
    }

    private func impulseResponse(_ s: ReverbSettings, seconds: Double, sampleRate: Double = 44100) -> ([Float], [Float]) {
        let r = Reverb(sampleRate: sampleRate, maxBlockSize: 512)
        r.update(s)
        var x = [Float](repeating: 0, count: Int(seconds * sampleRate))
        x[0] = 1
        return A2T.runReverb(r, x)
    }

    /// RT60（Schroeder 反向积分，-5…-35 dB 外推）与设定误差 < 20%
    func testRT60MatchesDecaySetting() {
        for size in [0.25, 0.6, 1.0] {
            for decay in [0.5, 1.5, 3.0] {
                let (l, r) = impulseResponse(flatSettings(decay: decay, size: size), seconds: decay * 2.2 + 0.4)
                let rt = A2T.rt60([l, r], sampleRate: fs)
                let err = abs(rt - decay) / decay
                print(String(format: "[A2] 混响 size=%.2f decay=%.2f s → 实测 RT60=%.3f s（误差 %.1f%%）", size, decay, rt, err * 100))
                XCTAssertLessThan(err, 0.2, "size=\(size) decay=\(decay) 实测 \(rt)")
            }
        }
    }

    /// 其他采样率下 RT60 依然正确
    func testRT60AtOtherSampleRates() {
        for sr in [48000.0, 96000.0] {
            let (l, r) = impulseResponse(flatSettings(decay: 1.5), seconds: 3.6, sampleRate: sr)
            let rt = A2T.rt60([l, r], sampleRate: sr)
            print(String(format: "[A2] 混响 fs=%.0f decay=1.5 → RT60=%.3f", sr, rt))
            XCTAssertLessThan(abs(rt - 1.5) / 1.5, 0.2)
        }
    }

    /// highDecayRatio = 0.4：8 kHz 频带衰减明显快于 500 Hz 频带，且 500 Hz 仍接近 decaySeconds
    func testHighFrequencyDecaysFaster() {
        let decay = 2.0
        let (l, r) = impulseResponse(flatSettings(decay: decay, ratio: 0.4), seconds: 5)
        let lo = A2T.rt60([A2T.octaveBand(l, center: 500), A2T.octaveBand(r, center: 500)], sampleRate: fs, from: -5, to: -30)
        let hi = A2T.rt60([A2T.octaveBand(l, center: 8000), A2T.octaveBand(r, center: 8000)], sampleRate: fs, from: -5, to: -30)
        print(String(format: "[A2] 混响 ratio=0.4：500 Hz RT60=%.3f s，8 kHz RT60=%.3f s（比值 %.2f）", lo, hi, hi / lo))
        XCTAssertLessThan(abs(lo - decay) / decay, 0.2)
        XCTAssertLessThan(hi, lo * 0.6)
        XCTAssertGreaterThan(hi, decay * 0.25)
    }

    /// 不同 decay / size 下湿声能量大致一致（长混响不会响很多），并且 levelDb≈0 时湿声 RMS ≈ 干声 RMS
    func testEnergyNormalization() {
        // 人声频段的噪声（150 Hz–5 kHz）
        var hp = A2T.Biquad.make("hp", f: 150, q: 0.7071, fs: fs)
        var lp1 = A2T.Biquad.make("lp", f: 5000, q: 0.5412, fs: fs)
        var lp2 = A2T.Biquad.make("lp", f: 5000, q: 1.3066, fs: fs)
        let x = lp2.run(lp1.run(hp.run(A2T.noise(Int(12 * fs), amp: 0.3, seed: 99))))
        let inRms = A2T.rms(x[Int(4 * fs)...])
        var gains = [Double]()
        for size in [0.2, 0.8] {
            for decay in [0.5, 1.5, 3.0] {
                let r = Reverb(sampleRate: fs, maxBlockSize: 512)
                r.update(flatSettings(decay: decay, size: size, ratio: 0.6))
                let (l, rr) = A2T.runReverb(r, x)
                let outRms = (A2T.rms(l[Int(4 * fs)...]) + A2T.rms(rr[Int(4 * fs)...])) / 2
                let db = 20 * log10(outRms / inRms)
                print(String(format: "[A2] 混响 size=%.1f decay=%.1f 湿声/干声 %.2f dB", size, decay, db))
                gains.append(db)
            }
        }
        let spread = gains.max()! - gains.min()!
        XCTAssertLessThan(spread, 3.0, "不同 decay/size 的湿声能量差 \(spread) dB")
        for g in gains { XCTAssertLessThan(abs(g), 2.5) }
    }

    /// 60 秒白噪声（最长衰减、最大扩散）不发散、无 NaN
    func testLongNoiseStable() {
        for size in [0.0, 1.0] {
            let r = Reverb(sampleRate: fs, maxBlockSize: 1024)
            r.update(ReverbSettings(enabled: true, preDelayMs: 200, decaySeconds: 8, highDecayRatio: 1, size: size, diffusion: 1,
                                    lowCutHz: 20, highCutHz: 20000, width: 1, levelDb: 0, duckingDb: 0))
            let x = A2T.noise(Int(60 * fs), amp: 0.5)
            let (l, rr) = A2T.runReverb(r, x, block: 1024)
            XCTAssertTrue(A2T.allFinite(l) && A2T.allFinite(rr))
            let mid = A2T.rms(l[Int(20 * fs)..<Int(30 * fs)])
            let end = A2T.rms(l[Int(50 * fs)..<Int(60 * fs)])
            let inRms = A2T.rms(x)
            print(String(format: "[A2] 混响 60 s 噪声 size=%.0f：输入 RMS %.3f，20–30 s %.3f，50–60 s %.3f，峰值 %.3f",
                         size, inRms, mid, end, Double(A2T.peak(l[...]))))
            XCTAssertLessThan(end / mid, 1.3)
            XCTAssertGreaterThan(end / mid, 0.7)
            XCTAssertLessThan(end, inRms * 3)
        }
    }

    /// 左右去相关：width = 1 时相关系数 < 0.5；width = 0 时完全单声道
    func testStereoDecorrelation() {
        let x = A2T.noise(Int(6 * fs), amp: 0.3, seed: 7)
        for (width, check) in [(1.0, { (c: Double) in c < 0.5 }), (0.0, { (c: Double) in c > 0.999 })] {
            let r = Reverb(sampleRate: fs, maxBlockSize: 512)
            var s = ReverbSettings()
            s.width = width
            r.update(s)
            let (l, rr) = A2T.runReverb(r, x)
            let c = A2T.correlation(l[Int(2 * fs)...], rr[Int(2 * fs)...])
            print(String(format: "[A2] 混响 width=%.0f 左右相关系数 %.3f", width, c))
            XCTAssertTrue(check(c), "width=\(width) 相关系数 \(c)")
        }
        // 冲激响应的左右相关也要低
        let (l, rr) = impulseResponse(flatSettings(decay: 1.5), seconds: 2)
        let c = A2T.correlation(l[...], rr[...])
        print(String(format: "[A2] 混响冲激响应左右相关 %.3f", c))
        XCTAssertLessThan(abs(c), 0.3)
    }

    /// 与调用块大小无关
    func testBlockSizeIndependent() {
        let x = A2T.noise(Int(2 * fs), amp: 0.3, seed: 3)
        var outs = [[Float]]()
        for block in [1, 37, 512, 4096] {
            let r = Reverb(sampleRate: fs, maxBlockSize: 4096)
            r.update(ReverbSettings())
            let (l, rr) = A2T.runReverb(r, x, block: block)
            outs.append(l + rr)
        }
        for o in outs.dropFirst() {
            var maxDiff: Float = 0
            for i in 0..<o.count { maxDiff = max(maxDiff, abs(o[i] - outs[0][i])) }
            XCTAssertLessThan(maxDiff, 1e-6)
        }
    }

    /// 参数快速大幅变化时没有咔哒声（4 kHz 以上的瞬态 < -40 dBFS）、没有 NaN
    func testParameterChangesAreSmooth() {
        let total = Int(8 * fs)
        let x = A2T.sine(total, freq: 220, amp: 0.3)
        let r = Reverb(sampleRate: fs, maxBlockSize: 512)
        var s = ReverbSettings(enabled: true, preDelayMs: 0, decaySeconds: 1.2, highDecayRatio: 0.6, size: 0.2, diffusion: 0.5,
                               lowCutHz: 150, highCutHz: 3000, width: 1, levelDb: 0, duckingDb: 0)
        r.update(s)
        var l = [Float](repeating: 0, count: total), rr = l
        var i = 0, step = 0
        while i < total {
            let n = min(512, total - i)
            if i > 0 && i % (512 * 20) == 0 {
                step += 1
                // 大幅跳变
                s.preDelayMs = step % 2 == 0 ? 0 : 200
                s.size = step % 3 == 0 ? 1 : 0.1
                s.decaySeconds = step % 2 == 0 ? 6 : 0.3
                s.highDecayRatio = step % 2 == 0 ? 1 : 0.2
                s.diffusion = step % 2 == 0 ? 1 : 0
                s.width = step % 2 == 0 ? 0 : 1
                s.lowCutHz = step % 2 == 0 ? 20 : 200
                r.update(s)
            }
            x.withUnsafeBufferPointer { xp in
                l.withUnsafeMutableBufferPointer { lp in
                    rr.withUnsafeMutableBufferPointer { rp in
                        r.process(input: xp.baseAddress! + i, outL: lp.baseAddress! + i, outR: rp.baseAddress! + i, frameCount: n)
                    }
                }
            }
            i += n
        }
        XCTAssertTrue(A2T.allFinite(l) && A2T.allFinite(rr))
        let hl = A2T.highPass4(l, f: 4000), hr = A2T.highPass4(rr, f: 4000)
        let p = max(A2T.peak(hl[4410...]), A2T.peak(hr[4410...]))
        print(String(format: "[A2] 混响参数跳变：4 kHz 以上瞬态峰值 %.1f dBFS（主信号峰值 %.1f dBFS）",
                     20 * log10(Double(max(p, 1e-12))), 20 * log10(Double(A2T.peak(l[...])))))
        XCTAssertLessThan(p, 0.01)
    }

    /// 非法参数（NaN/极端值）不产生 NaN
    func testInvalidSettingsSafe() {
        let r = Reverb(sampleRate: fs, maxBlockSize: 256)
        r.update(ReverbSettings(enabled: true, preDelayMs: .nan, decaySeconds: .infinity, highDecayRatio: -3, size: 7, diffusion: .nan,
                                lowCutHz: -10, highCutHz: 1e9, width: .nan, levelDb: 0, duckingDb: 0))
        let (l, rr) = A2T.runReverb(r, A2T.noise(44100), block: 256)
        XCTAssertTrue(A2T.allFinite(l) && A2T.allFinite(rr))
        r.reset()
        let (l2, _) = A2T.runReverb(r, [Float](repeating: 0, count: 1000), block: 256)
        XCTAssertLessThan(A2T.peak(l2[...]), 1e-12)
    }

    /// 预延迟：冲激后最早的非零输出出现在预延迟之后
    func testPreDelay() {
        var s = flatSettings(decay: 1.0)
        s.preDelayMs = 100
        let (l, r) = impulseResponse(s, seconds: 0.3)
        let pd = Int(0.1 * fs)
        XCTAssertLessThan(max(A2T.peak(l[0..<(pd - 2)]), A2T.peak(r[0..<(pd - 2)])), 1e-6)
        XCTAssertGreaterThan(A2T.peak(l[pd...]), 1e-3)
    }

    /// 回声密度（Abel–Huang 归一化回声密度）：尾巴要像噪声一样密（不颗粒），预延迟后约 100 ms 内达到 ≈1
    func testEchoDensity() {
        for (name, s) in [("近场房间", ReverbSettings.defaultRoom), ("主混响", ReverbSettings())] {
            var st = s
            st.enabled = true
            let pre = Int(st.preDelayMs / 1000 * fs)
            let (l, _) = impulseResponse(st, seconds: 1.0)
            let win = Int(0.02 * fs)
            func ned(at t: Int) -> Double {
                let seg = l[max(0, t - win / 2)..<min(l.count, t + win / 2)]
                let sd = A2T.rms(seg)
                let cnt = seg.filter { Double(abs($0)) > sd }.count
                return Double(cnt) / Double(seg.count) / 0.3173
            }
            let times = [30, 60, 100, 150, 250]
            let vals = times.map { ned(at: pre + Int(Double($0) / 1000 * fs)) }
            print("[A2] \(name) 回声密度（预延迟后 ms → NED）：" + zip(times, vals).map { String(format: "%d→%.2f", $0, $1) }.joined(separator: "  "))
            XCTAssertGreaterThan(vals[2], 0.8)
            XCTAssertGreaterThan(vals[4], 0.85)
        }
    }
}
