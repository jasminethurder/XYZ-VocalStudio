import XCTest
@testable import VocalDSP

final class A1_LimiterLoudnessTests: XCTestCase {

    // MARK: 限幅器

    /// flush = true 时在末尾补零把延迟线里的尾巴冲出来（像离线渲染那样），否则输出在结尾被截断
    private func limit(_ l: [Float], _ r: [Float], fs: Double, ceiling: Double = -1, release: Double = 80,
                       enabled: Bool = true, block: Int = 512, flush: Bool = false) -> ([Float], [Float], Limiter) {
        let lim = Limiter(sampleRate: fs, maxBlockSize: block)
        lim.update(ceilingDb: ceiling, releaseMs: release, enabled: enabled)
        let pad = flush ? lim.latencyFrames + 64 : 0
        var L = l + [Float](repeating: 0, count: pad)
        var R = r + [Float](repeating: 0, count: pad)
        L.withUnsafeMutableBufferPointer { lp in
            R.withUnsafeMutableBufferPointer { rp in
                var off = 0
                while off < lp.count {
                    let n = min(block, lp.count - off)
                    lim.process(left: lp.baseAddress! + off, right: rp.baseAddress! + off, frameCount: n)
                    off += n
                }
            }
        }
        return (L, R, lim)
    }

    /// +6 dBFS 的各种信号经 ceiling -1 dB 后，真峰值 ≤ -0.9 dBTP
    func testTruePeakCeiling() {
        for fs in [44100.0, 48000.0] {
            let gain = pow(10, 6.0 / 20)
            let n = Int(fs * 2)
            var signals: [(String, [Float], [Float])] = []
            let s997 = A1T.sine(freq: 997, amp: gain, seconds: 2, sampleRate: fs)
            signals.append(("997 Hz 正弦", s997, s997))
            let s6k = A1T.sine(freq: 6000, amp: gain, seconds: 2, sampleRate: fs, phase: 0.3)
            signals.append(("6 kHz 正弦", s6k, A1T.sine(freq: 6000, amp: gain, seconds: 2, sampleRate: fs, phase: 1.1)))
            let nz = A1T.noise(count: n, amp: Float(gain), seed: 7)
            signals.append(("白噪声", nz, A1T.noise(count: n, amp: Float(gain), seed: 8)))
            // 鼓点状脉冲：每 250 ms 一个衰减的噪声/正弦冲击，中间很安静
            var drum = [Float](repeating: 0, count: n)
            let nzd = A1T.noise(count: n, amp: 1, seed: 9)
            for start in stride(from: 1000, to: n - 5000, by: Int(0.25 * fs)) {
                for i in 0..<4000 {
                    let env = Float(exp(-Double(i) / 300))
                    drum[start + i] = Float(gain) * env * (0.6 * nzd[start + i] + 0.4 * Float(sin(2 * Double.pi * 80 * Double(i) / fs)))
                }
            }
            for i in 0..<n { drum[i] += 0.01 * nzd[(i * 7) % n] }
            signals.append(("鼓点脉冲", drum, drum.map { $0 * 0.7 }))
            // 采样点之间的峰值：fs/4 正弦相位 45°，采样峰值 +6 dB 时真峰值约 +9 dB
            let isp = A1T.sine(freq: fs / 4, amp: gain * 2.0.squareRoot(), seconds: 2, sampleRate: fs, phase: Double.pi / 4)
            signals.append(("fs/4 样本间峰值", isp, isp))

            for (name, l, r) in signals {
                let (L, R, lim) = limit(l, r, fs: fs, flush: true)
                let tp = LoudnessMeter.truePeakDb([L, R], sampleRate: fs)
                let sp = LoudnessMeter.samplePeakDb([L, R])
                print("[A1] 限幅 \(Int(fs)) \(name)：输入真峰值 \(String(format: "%.2f", LoudnessMeter.truePeakDb([l, r], sampleRate: fs))) → 输出真峰值 \(String(format: "%.3f", tp)) dBTP，采样峰值 \(String(format: "%.2f", sp))，GR \(String(format: "%.1f", lim.gainReductionDb)) dB")
                XCTAssertLessThanOrEqual(tp, -0.9, "\(name) @\(fs)")
                XCTAssertTrue(A1T.allFinite(L) && A1T.allFinite(R))
                // 不过度压低：正弦稳态输出峰值应接近 ceiling
                if name.contains("997") {
                    XCTAssertGreaterThan(Double(A1T.peak(L[(n / 2)...])), pow(10, -1.3 / 20))
                }
            }
        }
    }

    /// 低于 ceiling 的信号：只延迟 latencyFrames，逐样本不变
    func testLatencyAndTransparencyBelowCeiling() {
        let fs = 44100.0
        let x = A1T.noise(count: 20000, amp: 0.5)
        let lim = Limiter(sampleRate: fs, maxBlockSize: 512)
        XCTAssertEqual(lim.latencyFrames, Int((0.0015 * fs).rounded()))
        let (L, R, _) = limit(x, x, fs: fs, ceiling: -1)
        let lat = lim.latencyFrames
        for i in 0..<(x.count - lat) {
            XCTAssertEqual(L[i + lat], x[i])
            XCTAssertEqual(R[i + lat], x[i])
        }
        XCTAssertTrue(L[0..<lat].allSatisfy { $0 == 0 })
        // 关闭时：很响的信号也只延迟
        let loud = A1T.noise(count: 20000, amp: 4)
        let (L2, _, lim2) = limit(loud, loud, fs: fs, ceiling: -1, enabled: false)
        for i in 0..<(loud.count - lat) { XCTAssertEqual(L2[i + lat], loud[i]) }
        XCTAssertEqual(lim2.gainReductionDb, 0)
    }

    /// 立体声联动：右声道安静，但跟着左声道一起被压
    func testStereoLink() {
        let fs = 48000.0
        let l = A1T.sine(freq: 440, amp: 2.0, seconds: 1, sampleRate: fs)
        let r = A1T.sine(freq: 440, amp: 0.1, seconds: 1, sampleRate: fs)
        let (L, R, _) = limit(l, r, fs: fs)
        let gl = A1T.peak(L[24000...]) / 2.0
        let gr = A1T.peak(R[24000...]) / 0.1
        XCTAssertEqual(Double(gl), Double(gr), accuracy: 0.01)
        XCTAssertLessThan(gr, 0.5)
    }

    /// 参数跳变不出咔哒，输出无 NaN
    func testLimiterParameterChangesAreSmooth() {
        let fs = 44100.0
        var x = A1T.sine(freq: 200, amp: 1.5, seconds: 3, sampleRate: fs)
        var y = x
        let lim = Limiter(sampleRate: fs, maxBlockSize: 256)
        let seq: [(Double, Double, Bool)] = [(-1, 80, true), (-12, 10, true), (-1, 500, false), (-6, 50, true), (0, 5, true), (-3, 80, false)]
        x.withUnsafeMutableBufferPointer { xp in
            y.withUnsafeMutableBufferPointer { yp in
                var off = 0
                while off < xp.count {
                    let n = min(256, xp.count - off)
                    let (c, r, e) = seq[min(seq.count - 1, off / Int(0.5 * fs))]
                    lim.update(ceilingDb: c, releaseMs: r, enabled: e)
                    lim.process(left: xp.baseAddress! + off, right: yp.baseAddress! + off, frameCount: n)
                    off += n
                }
            }
        }
        XCTAssertTrue(A1T.allFinite(x))
        let residual = A1T.highFrequencyResidual(x, cutoff: 12000, sampleRate: fs, range: 2000..<x.count)
        print("[A1] 限幅参数跳变：12 kHz 以上残余 \(String(format: "%.1f", A1T.db(Double(residual)))) dBFS")
        XCTAssertLessThan(A1T.db(Double(residual)), -40)
    }

    /// 真实素材：原始混音整体加 10 dB 后限幅，真峰值 ≤ ceiling + 0.1
    func testRealMaterialLimiting() throws {
        let w = try A1T.requireWav("full32.wav")
        let fs = w.sampleRate
        let g = Float(pow(10, 10.0 / 20))
        let l = w.channels[0].map { $0 * g }
        let r = (w.channels.count > 1 ? w.channels[1] : w.channels[0]).map { $0 * g }
        var L: [Float] = [], R: [Float] = []
        let t = A1T.time { (L, R, _) = limit(l, r, fs: fs, ceiling: -1.5, block: 4096, flush: true) }
        let tp = LoudnessMeter.truePeakDb([L, R], sampleRate: fs)
        print("[A1] 真实素材限幅：输入真峰值 \(String(format: "%.2f", LoudnessMeter.truePeakDb([l, r], sampleRate: fs))) → \(String(format: "%.3f", tp)) dBTP，耗时 \(String(format: "%.3f", t)) s")
        XCTAssertLessThanOrEqual(tp, -1.4)
        XCTAssertTrue(A1T.allFinite(L) && A1T.allFinite(R))
    }

    // MARK: 响度

    func testKWeightingCoefficientsAt48k() {
        let (pre, rlb) = A1KWeighting.coefficients(sampleRate: 48000)
        // ITU-R BS.1770-4 给出的 48 kHz 系数
        XCTAssertEqual(pre.b0, 1.53512485958697, accuracy: 1e-8)
        XCTAssertEqual(pre.b1, -2.69169618940638, accuracy: 1e-8)
        XCTAssertEqual(pre.b2, 1.19839281085285, accuracy: 1e-8)
        XCTAssertEqual(pre.a1, -1.69065929318241, accuracy: 1e-8)
        XCTAssertEqual(pre.a2, 0.73248077421585, accuracy: 1e-8)
        XCTAssertEqual(rlb.b0, 1.0)
        XCTAssertEqual(rlb.b1, -2.0)
        XCTAssertEqual(rlb.b2, 1.0)
        XCTAssertEqual(rlb.a1, -1.99004745483398, accuracy: 1e-8)
        XCTAssertEqual(rlb.a2, 0.99007225036621, accuracy: 1e-8)
    }

    private func stereoSine(db: Double, seconds: Double, fs: Double) -> [[Float]] {
        let s = A1T.sine(freq: 1000, amp: pow(10, db / 20), seconds: seconds, sampleRate: fs)
        return [s, s]
    }

    /// EBU Tech 3341 案例 1–5
    func testEBU3341() {
        for fs in [44100.0, 48000.0] {
            // 案例 1、2
            let c1 = LoudnessMeter.integratedLUFS(stereoSine(db: -23, seconds: 20, fs: fs), sampleRate: fs)
            let c2 = LoudnessMeter.integratedLUFS(stereoSine(db: -33, seconds: 20, fs: fs), sampleRate: fs)
            // 案例 3：-36 / -23 / -36 dBFS，10 s / 60 s / 10 s
            func seq(_ parts: [(Double, Double)]) -> [[Float]] {
                var l: [Float] = []
                for (db, sec) in parts { l += stereoSine(db: db, seconds: sec, fs: fs)[0] }
                return [l, l]
            }
            let c3 = LoudnessMeter.integratedLUFS(seq([(-36, 10), (-23, 60), (-36, 10)]), sampleRate: fs)
            // 案例 4：-72 / -36 / -23 / -36 / -72，10/10/60/10/10 s
            let c4 = LoudnessMeter.integratedLUFS(seq([(-72, 10), (-36, 10), (-23, 60), (-36, 10), (-72, 10)]), sampleRate: fs)
            // 案例 5：-26 / -20 / -26 dBFS，20 / 20.1 / 20 s
            let c5 = LoudnessMeter.integratedLUFS(seq([(-26, 20), (-20, 20.1), (-26, 20)]), sampleRate: fs)
            print("[A1] EBU 3341 @\(Int(fs))：案例1 \(String(format: "%.3f", c1))，案例2 \(String(format: "%.3f", c2))，案例3 \(String(format: "%.3f", c3))，案例4 \(String(format: "%.3f", c4))，案例5 \(String(format: "%.3f", c5)) LUFS")
            XCTAssertEqual(c1, -23, accuracy: 0.1)
            XCTAssertEqual(c2, -33, accuracy: 0.1)
            XCTAssertEqual(c3, -23, accuracy: 0.1)
            XCTAssertEqual(c4, -23, accuracy: 0.1)
            XCTAssertEqual(c5, -23, accuracy: 0.1)
            // 单声道按单声道计算：同样的 -23 dBFS 正弦只有一个声道，低 3 dB
            let mono = LoudnessMeter.integratedLUFS([stereoSine(db: -23, seconds: 20, fs: fs)[0]], sampleRate: fs)
            XCTAssertEqual(mono, -26.01, accuracy: 0.1)
        }
        XCTAssertEqual(LoudnessMeter.integratedLUFS([[Float](repeating: 0, count: 100000)], sampleRate: 44100), -120)
        XCTAssertEqual(LoudnessMeter.integratedLUFS([[0.1, 0.2]], sampleRate: 44100), -120)
        XCTAssertEqual(LoudnessMeter.integratedLUFS([], sampleRate: 44100), -120)
    }

    func testTruePeakAndSamplePeak() {
        for fs in [44100.0, 48000.0] {
            // fs/4、相位 45°：采样点都在 ±0.707·A，真峰值在采样点之间
            let s = A1T.faded(A1T.sine(freq: fs / 4, amp: 2.0.squareRoot(), seconds: 1, sampleRate: fs, phase: Double.pi / 4), samples: 2000)
            let sp = LoudnessMeter.samplePeakDb([s])
            let tp = LoudnessMeter.truePeakDb([s], sampleRate: fs)
            print("[A1] 真峰值 @\(Int(fs))：采样峰值 \(String(format: "%.3f", sp)) dBFS，真峰值 \(String(format: "%.3f", tp)) dBTP")
            XCTAssertEqual(sp, 0, accuracy: 0.01)
            XCTAssertEqual(tp, 3.01, accuracy: 0.1)
            // 普通 1 kHz 正弦：真峰值 ≈ 采样峰值 ≈ 正弦幅度
            let s1 = A1T.sine(freq: 997, amp: 0.5, seconds: 1, sampleRate: fs)
            XCTAssertEqual(LoudnessMeter.truePeakDb([s1], sampleRate: fs), A1T.db(0.5), accuracy: 0.02)
        }
        XCTAssertEqual(LoudnessMeter.truePeakDb([[Float](repeating: 0, count: 100)], sampleRate: 44100), -120)
        XCTAssertEqual(LoudnessMeter.samplePeakDb([[]]), -120)
    }

    func testShortTermCurveAndRealtimeMeter() {
        let fs = 48000.0
        let st = stereoSine(db: -23, seconds: 10, fs: fs)
        let curve = LoudnessMeter.shortTermCurve(st, sampleRate: fs, hopSeconds: 0.1)
        XCTAssertEqual(curve.count, 100)
        for v in curve[20..<80] { XCTAssertEqual(v, -23, accuracy: 0.1) }
        XCTAssertTrue(curve.allSatisfy { $0.isFinite && $0 >= -120 })

        // 实时表：分块喂入
        let meter = RealtimeLoudness(sampleRate: fs)
        st[0].withUnsafeBufferPointer { l in
            st[1].withUnsafeBufferPointer { r in
                var off = 0
                while off < l.count {
                    let n = min(512, l.count - off)
                    meter.process(left: l.baseAddress! + off, right: r.baseAddress! + off, frameCount: n)
                    off += n
                }
            }
        }
        XCTAssertEqual(Double(meter.momentaryLUFS), -23, accuracy: 0.1)
        XCTAssertEqual(Double(meter.shortTermLUFS), -23, accuracy: 0.1)
        meter.reset()
        XCTAssertEqual(meter.momentaryLUFS, -120)
    }

    func testRealMaterialLoudness() throws {
        let w = try A1T.requireWav("full32.wav")
        var lufs = 0.0, tp = 0.0
        let t = A1T.time {
            lufs = LoudnessMeter.integratedLUFS(w.channels, sampleRate: w.sampleRate)
            tp = LoudnessMeter.truePeakDb(w.channels, sampleRate: w.sampleRate)
        }
        let curve = LoudnessMeter.shortTermCurve(w.channels, sampleRate: w.sampleRate)
        print("[A1] full32.wav：综合响度 \(String(format: "%.2f", lufs)) LUFS，真峰值 \(String(format: "%.2f", tp)) dBTP，短期曲线 \(curve.count) 点，测量耗时 \(String(format: "%.3f", t)) s")
        XCTAssertTrue(lufs > -40 && lufs < 0)
        XCTAssertTrue(tp.isFinite)
    }
}
