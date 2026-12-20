import XCTest
@testable import VocalDSP

final class A1_ResamplerSpectrumTests: XCTestCase {

    private func errorDb(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>) -> Double {
        var e = 0.0, s = 0.0
        for (x, y) in zip(a, b) {
            e += Double(x - y) * Double(x - y)
            s += Double(y) * Double(y)
        }
        return 10 * log10(max(e, 1e-30) / max(s, 1e-30))
    }

    // MARK: 重采样

    func testLengthAndIdentity() {
        let x = A1T.noise(count: 44100, amp: 0.5)
        XCTAssertEqual(Resampler.resample(x, from: 44100, to: 44100), x)
        XCTAssertEqual(Resampler.resample(x, from: 44100, to: 48000).count, 48000)
        XCTAssertEqual(Resampler.resample(Array(x.prefix(1001)), from: 44100, to: 48000).count, Int((1001.0 * 48000 / 44100).rounded()))
        XCTAssertEqual(Resampler.resample(x, from: 48000, to: 22050).count, Int((44100.0 * 22050 / 48000).rounded()))
        XCTAssertEqual(Resampler.resample([], from: 44100, to: 48000), [])
        XCTAssertEqual(Resampler.resample([0.5], from: 44100, to: 48000).count, 1)
    }

    /// 1 kHz 正弦 44.1k → 48k → 44.1k 往返误差 < -80 dB（去掉两端 100 ms）
    func testRoundTrip() {
        let x = A1T.sine(freq: 1000, amp: 0.5, seconds: 3, sampleRate: 44100)
        let up = Resampler.resample(x, from: 44100, to: 48000)
        let back = Resampler.resample(up, from: 48000, to: 44100)
        XCTAssertEqual(back.count, x.count)
        let e = errorDb(back[4410..<(x.count - 4410)], x[4410..<(x.count - 4410)])
        // 与解析的 48 kHz 正弦直接比较（检验时间对齐、无整体延迟）
        let ref48 = A1T.sine(freq: 1000, amp: 0.5, seconds: 3, sampleRate: 48000)
        let e48 = errorDb(up[4800..<(up.count - 4800)], ref48[4800..<(up.count - 4800)])
        // 宽带信号往返（带限噪声：先低通到 18 kHz）
        var nz = A1T.noise(count: 44100 * 2, amp: 0.5, seed: 3)
        let lp1 = BiquadFilter(.lowPass(frequency: 16000, q: 0.54, sampleRate: 44100))
        let lp2 = BiquadFilter(.lowPass(frequency: 16000, q: 1.31, sampleRate: 44100))
        nz.withUnsafeMutableBufferPointer { lp1.process($0.baseAddress!, frameCount: $0.count); lp2.process($0.baseAddress!, frameCount: $0.count) }
        let nzBack = Resampler.resample(Resampler.resample(nz, from: 44100, to: 48000), from: 48000, to: 44100)
        let eNoise = errorDb(nzBack[4410..<(nz.count - 4410)], nz[4410..<(nz.count - 4410)])
        print("[A1] 重采样：1 kHz 往返误差 \(String(format: "%.1f", e)) dB，44.1k→48k 与解析正弦误差 \(String(format: "%.1f", e48)) dB，带限噪声往返误差 \(String(format: "%.1f", eNoise)) dB")
        XCTAssertLessThan(e, -80)
        XCTAssertLessThan(e48, -90)
        XCTAssertLessThan(eNoise, -60)
    }

    /// 阻带 ≥ 90 dB：48k → 44.1k 时 23 kHz（高于新奈奎斯特）应被滤除；19 kHz 通带幅度不变
    func testStopbandAndPassband() {
        let x = A1T.sine(freq: 23000, amp: 0.5, seconds: 1, sampleRate: 48000)
        let y = Resampler.resample(x, from: 48000, to: 44100)
        let leak = A1T.rms(y[4410..<(y.count - 4410)]) / (0.5 / 2.0.squareRoot())
        let p = A1T.sine(freq: 19000, amp: 0.5, seconds: 1, sampleRate: 48000)
        let q = Resampler.resample(p, from: 48000, to: 44100)
        let pass = A1T.db(A1T.toneAmplitude(q[4410..<(q.count - 4410)], freq: 19000, sampleRate: 44100) / 0.5)
        print("[A1] 重采样阻带泄漏 \(String(format: "%.1f", A1T.db(leak))) dB，19 kHz 通带 \(String(format: "%.4f", pass)) dB")
        XCTAssertLessThan(A1T.db(leak), -90)
        XCTAssertEqual(pass, 0, accuracy: 0.05)
    }

    /// 非整数采样率（走系数表插值路径）
    func testArbitraryRatio() {
        let x = A1T.sine(freq: 1000, amp: 0.5, seconds: 2, sampleRate: 44100)
        let y = Resampler.resample(x, from: 44100, to: 47999.5)
        let ref = A1T.sine(freq: 1000, amp: 0.5, seconds: 2, sampleRate: 47999.5)
        let n = min(y.count, ref.count)
        let e = errorDb(y[4800..<(n - 4800)], ref[4800..<(n - 4800)])
        print("[A1] 非整数比例重采样误差 \(String(format: "%.1f", e)) dB")
        XCTAssertLessThan(e, -80)
        XCTAssertTrue(A1T.allFinite(y))
        // 大比例
        let down = Resampler.resample(A1T.sine(freq: 300, amp: 0.5, seconds: 1, sampleRate: 96000), from: 96000, to: 8000)
        XCTAssertEqual(down.count, 8000)
        XCTAssertEqual(A1T.toneAmplitude(down[800..<7200], freq: 300, sampleRate: 8000), 0.5, accuracy: 0.001)
    }

    // MARK: 频谱

    func testSpectrumCalibrationAndShape() {
        let fs = 48000.0
        let sa = SpectrumAnalyzer(fftSize: 8192)
        // 空的时候
        XCTAssertTrue(sa.spectrum(sampleRate: fs, pointCount: 64).allSatisfy { $0 == -120 })
        // 正好落在频点上的满幅正弦 ≈ 0 dB
        let binHz = fs / 8192
        let f0 = binHz * 171      // ≈ 1001.95 Hz
        let x = A1T.sine(freq: f0, amp: 1.0, seconds: 0.5, sampleRate: fs)
        x.withUnsafeBufferPointer { p in
            var off = 0
            while off < p.count { let n = min(512, p.count - off); sa.push(p.baseAddress! + off, count: n); off += n }
        }
        let pts = 400
        let spec = sa.spectrum(sampleRate: fs, pointCount: pts)
        XCTAssertEqual(spec.count, pts)
        let peakIdx = spec.firstIndex(of: spec.max()!)!
        let peakHz = 20 * pow(1000, Double(peakIdx) / Double(pts - 1))
        print("[A1] 频谱：满幅正弦峰值 \(String(format: "%.2f", spec.max()!)) dB @ \(String(format: "%.0f", peakHz)) Hz")
        XCTAssertEqual(Double(spec.max()!), 0, accuracy: 0.1)
        XCTAssertEqual(peakHz, f0, accuracy: f0 * 0.03)
        // 远离正弦的地方很低
        XCTAssertLessThan(spec[0], -80)
        XCTAssertLessThan(spec[pts - 1], -80)
        // 不在频点上的正弦：Hann 窗扇贝损失 ≤ 1.5 dB
        sa.clear()
        let x2 = A1T.sine(freq: 3333.3, amp: 0.5, seconds: 0.5, sampleRate: fs)
        x2.withUnsafeBufferPointer { sa.push($0.baseAddress!, count: $0.count) }
        let spec2 = sa.spectrum(sampleRate: fs, pointCount: pts)
        XCTAssertEqual(Double(spec2.max()!), A1T.db(0.5), accuracy: 1.5)
        XCTAssertLessThanOrEqual(Double(spec2.max()!), A1T.db(0.5) + 0.1)
    }

    /// 白噪声的频谱曲线平滑，不出现锯齿（相邻点在高频段差值不大）；粉红噪声单调大致下降
    func testSpectrumSmoothness() {
        let fs = 44100.0
        let sa = SpectrumAnalyzer(fftSize: 8192)
        let x = A1T.noise(count: 8192, amp: 0.5, seed: 77)
        x.withUnsafeBufferPointer { sa.push($0.baseAddress!, count: $0.count) }
        let spec = sa.spectrum(sampleRate: fs, pointCount: 300)
        XCTAssertTrue(spec.allSatisfy { $0.isFinite && $0 >= -120 })
        // 单帧白噪声（最坏情况，没有时间平均）：每个点覆盖的频点越多，起伏越小
        func maxJump(_ r: Range<Int>) -> Float {
            var m: Float = 0
            for i in r { m = max(m, abs(spec[i + 1] - spec[i])) }
            return m
        }
        let j2k = maxJump(200..<250), j5k = maxJump(250..<299)
        print("[A1] 频谱单帧白噪声相邻点最大差：2–5 kHz \(String(format: "%.2f", j2k)) dB，5–20 kHz \(String(format: "%.2f", j5k)) dB")
        XCTAssertLessThan(j2k, 6)
        XCTAssertLessThan(j5k, 4.5)
        // 多帧平均后（界面会做的时间平滑）非常平滑
        var avg = [Float](repeating: 0, count: 300)
        for seed in 0..<64 {
            let y = A1T.noise(count: 8192, amp: 0.5, seed: UInt64(1000 + seed))
            y.withUnsafeBufferPointer { sa.push($0.baseAddress!, count: $0.count) }
            let sp = sa.spectrum(sampleRate: fs, pointCount: 300)
            for i in 0..<300 { avg[i] += sp[i] / 64 }
        }
        var jAvg: Float = 0
        for i in 200..<299 { jAvg = max(jAvg, abs(avg[i + 1] - avg[i])) }
        print("[A1] 频谱 64 帧平均后 2–20 kHz 相邻点最大差 \(String(format: "%.2f", jAvg)) dB")
        XCTAssertLessThan(jAvg, 0.8)
    }

    /// 音频线程 push 与界面线程 spectrum 并发，不阻塞、不崩溃
    func testConcurrentPushAndRead() {
        let sa = SpectrumAnalyzer(fftSize: 4096)
        let x = A1T.noise(count: 512, amp: 0.3)
        let done = expectation(description: "push")
        DispatchQueue.global().async {
            x.withUnsafeBufferPointer { p in
                for _ in 0..<4000 { sa.push(p.baseAddress!, count: p.count) }
            }
            done.fulfill()
        }
        for _ in 0..<50 {
            let s = sa.spectrum(sampleRate: 44100, pointCount: 128)
            XCTAssertTrue(s.allSatisfy { $0.isFinite })
        }
        wait(for: [done], timeout: 20)
        // 超长的一块：只保留最后 fftSize 个样本
        let big = A1T.noise(count: 20000, amp: 0.3)
        big.withUnsafeBufferPointer { sa.push($0.baseAddress!, count: $0.count) }
        XCTAssertEqual(sa.spectrum(sampleRate: 44100, pointCount: 10).count, 10)
    }
}
