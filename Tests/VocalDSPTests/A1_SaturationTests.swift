import XCTest
@testable import VocalDSP

final class A1_SaturationTests: XCTestCase {
    let fs = 44100.0

    /// 频率响应（f 为相对过采样率的归一化频率，周期/样本）
    private func response(_ h: [Double], _ f: Double) -> (mag: Double, phase: Double) {
        var re = 0.0, im = 0.0
        for (i, v) in h.enumerated() {
            re += v * cos(2 * Double.pi * f * Double(i))
            im -= v * sin(2 * Double.pi * f * Double(i))
        }
        return ((re * re + im * im).squareRoot(), atan2(im, re))
    }

    /// 过采样滤波器：通带到 0.45·fs 平坦、阻带（≥ 0.55·fs）≥ 80 dB；最小相位版本幅度不变、低频群延迟很小
    func testOversamplerFilterDesign() {
        let h = A1Oversampler4x.prototype
        let lin = A1Oversampler4x.linearPhasePrototype
        var worstPass = 0.0
        var worstStop = -300.0
        var f = 0.0
        while f <= 0.5 {
            let base = f * 4    // 相对原采样率
            let m = 20 * log10(max(response(h, f).mag, 1e-20))
            if base <= 0.45 { worstPass = max(worstPass, abs(m)) }
            if base >= 0.55 { worstStop = max(worstStop, m) }
            f += 0.0005
        }
        // 群延迟（1 kHz、5 kHz @44.1k），单位：原采样点
        func groupDelay(_ fHz: Double) -> Double {
            let fn = fHz / (4 * fs)
            let d = 1e-6
            var p1 = response(h, fn - d).phase, p2 = response(h, fn + d).phase
            if p2 - p1 > Double.pi { p2 -= 2 * Double.pi }
            if p1 - p2 > Double.pi { p1 -= 2 * Double.pi }
            return -(p2 - p1) / (2 * Double.pi * 2 * d) / 4
        }
        print("[A1] 过采样滤波器：通带波动 \(String(format: "%.4f", worstPass)) dB，阻带 \(String(format: "%.1f", worstStop)) dB，群延迟 1k=\(String(format: "%.2f", groupDelay(1000))) 5k=\(String(format: "%.2f", groupDelay(5000))) 原采样点（线性相位版为 \(Double(lin.count - 1) / 8)）")
        XCTAssertLessThan(worstPass, 0.05)
        XCTAssertLessThan(worstStop, -80)
        XCTAssertLessThan(groupDelay(1000), 3)
        XCTAssertLessThan(groupDelay(5000), 3.5)
    }

    private func saturate(_ x: [Float], _ s: SaturationSettings, block: Int = 512) -> [Float] {
        let sat = Saturator(sampleRate: fs, maxBlockSize: 4096)
        sat.update(s)
        var y = x
        A1T.processInBlocks(&y, block: block) { p, n, _ in sat.process(p, frameCount: n) }
        return y
    }

    func testTransparentWhenOff() {
        let x = A1T.noise(count: 44100, amp: 0.9)
        XCTAssertEqual(x, saturate(x, SaturationSettings(enabled: true, drive: 0, mix: 1)))
        XCTAssertEqual(x, saturate(x, SaturationSettings(enabled: true, drive: 1, mix: 0)))
        XCTAssertEqual(x, saturate(x, SaturationSettings(enabled: false, drive: 1, mix: 1)))
        // 开启 → 关闭：平滑淡出后逐样本透明
        let sat = Saturator(sampleRate: fs, maxBlockSize: 512)
        sat.update(SaturationSettings(enabled: true, drive: 0.8, mix: 0.8))
        var warm = x
        A1T.processInBlocks(&warm, block: 512) { p, n, _ in sat.process(p, frameCount: n) }
        XCTAssertNotEqual(warm, x)
        sat.update(SaturationSettings(enabled: false, drive: 0.8, mix: 0.8))
        var settle = x
        A1T.processInBlocks(&settle, block: 512) { p, n, _ in sat.process(p, frameCount: n) }
        var y = x
        A1T.processInBlocks(&y, block: 512) { p, n, _ in sat.process(p, frameCount: n) }
        XCTAssertEqual(x, y)
    }

    /// warmth=0 只产生奇次谐波；warmth=1 产生明显的偶次谐波
    func testHarmonicContent() {
        let f0 = 441.0
        let x = A1T.sine(freq: f0, amp: 0.3, seconds: 1.5, sampleRate: fs)
        func harmonics(_ warmth: Double) -> (Double, Double, Double) {
            let y = saturate(x, SaturationSettings(enabled: true, drive: 0.6, mix: 1, lowHz: 100, highHz: 4000, warmth: warmth))
            let seg = y[22050...]
            let h1 = A1T.toneAmplitude(seg, freq: f0, sampleRate: fs)
            let h2 = A1T.toneAmplitude(seg, freq: 2 * f0, sampleRate: fs)
            let h3 = A1T.toneAmplitude(seg, freq: 3 * f0, sampleRate: fs)
            return (A1T.db(h1), A1T.db(h2 / h1), A1T.db(h3 / h1))
        }
        let (_, h2a, h3a) = harmonics(0)
        let (_, h2b, h3b) = harmonics(1)
        print("[A1] 饱和谐波：warmth=0 → 2次 \(String(format: "%.1f", h2a)) dB, 3次 \(String(format: "%.1f", h3a)) dB；warmth=1 → 2次 \(String(format: "%.1f", h2b)) dB, 3次 \(String(format: "%.1f", h3b)) dB")
        XCTAssertLessThan(h2a, -70)
        XCTAssertGreaterThan(h3a, -40)
        XCTAssertGreaterThan(h2b, -35)
        XCTAssertGreaterThan(h3b, -50)
    }

    /// 4 倍过采样：5 kHz 强驱动时，混叠分量（非谐波位置）远低于基波
    func testAliasingIsSuppressed() {
        let f0 = 5000.0
        let x = A1T.sine(freq: f0, amp: 0.4, seconds: 1, sampleRate: fs)
        let y = saturate(x, SaturationSettings(enabled: true, drive: 0.5, mix: 1, lowHz: 100, highHz: 12000, warmth: 0.5))
        let seg = y[22050...]
        let fund = A1T.toneAmplitude(seg, freq: f0, sampleRate: fs)
        // 谐波 25/30/35/40/45 kHz 若混叠会落在 19.1/14.1/9.1/4.1/0.9 kHz
        var worst = -300.0
        for h in 5...9 {
            let f = Double(h) * f0
            let alias = abs(f - fs * (f / fs).rounded())
            worst = max(worst, A1T.db(A1T.toneAmplitude(seg, freq: alias, sampleRate: fs) / fund))
        }
        let h3 = A1T.db(A1T.toneAmplitude(seg, freq: 3 * f0, sampleRate: fs) / fund)
        print("[A1] 饱和混叠：3 次谐波 \(String(format: "%.1f", h3)) dB，最大混叠 \(String(format: "%.1f", worst)) dB")
        XCTAssertLessThan(worst, -80)
    }

    /// 并联加回不产生梳状滤波：强饱和时，基波增益随频率平滑变化——只在频段内被压低（单谷形），任何频率都不被抬高
    func testNoCombFiltering() {
        var gains: [Double] = []
        var freqs: [Double] = []
        var f = 200.0
        while f < 4000 {
            freqs.append(f)
            let x = A1T.sine(freq: f, amp: 0.3, seconds: 0.4, sampleRate: fs)
            let y = saturate(x, SaturationSettings(enabled: true, drive: 1, mix: 1, lowHz: 150, highHz: 5000, warmth: 0.3))
            gains.append(A1T.db(A1T.toneAmplitude(y[8820...], freq: f, sampleRate: fs) / 0.3))
            f *= 1.12
        }
        print("[A1] 饱和基波增益（drive=1, mix=1）：" + zip(freqs, gains).map { String(format: "%.0f:%.2f", $0, $1) }.joined(separator: " "))
        XCTAssertLessThan(gains.max()!, 0.2, "饱和把某些频率抬高了（梳状滤波/相位错位）")
        // 单谷形：先单调下降，再单调上升（允许 0.05 dB 的测量误差）
        let minIndex = gains.firstIndex(of: gains.min()!)!
        for i in 1..<gains.count {
            if i <= minIndex { XCTAssertLessThan(gains[i], gains[i - 1] + 0.05) }
            else { XCTAssertGreaterThan(gains[i], gains[i - 1] - 0.05) }
        }
    }

    func testParameterJumpsAreSmoothAndFinite() {
        var x = A1T.sine(freq: 220, amp: 0.4, seconds: 3, sampleRate: fs)
        let sat = Saturator(sampleRate: fs, maxBlockSize: 1024)
        let seq = [
            SaturationSettings(enabled: true, drive: 0.2, mix: 0.3, lowHz: 150, highHz: 2500, warmth: 0.5),
            SaturationSettings(enabled: true, drive: 1.0, mix: 1.0, lowHz: 100, highHz: 3000, warmth: 1.0),
            SaturationSettings(enabled: false, drive: 1.0, mix: 1.0),
            SaturationSettings(enabled: true, drive: 0.7, mix: 0.5, lowHz: 400, highHz: 1000, warmth: 0.0),
            SaturationSettings(enabled: true, drive: 0.0, mix: 0.5),
            SaturationSettings(enabled: true, drive: 0.9, mix: 0.9, lowHz: 150, highHz: 2000, warmth: 0.8),
        ]
        A1T.processInBlocks(&x, block: 1024) { p, n, off in
            sat.update(seq[min(seq.count - 1, off / Int(0.5 * fs))])
            sat.process(p, frameCount: n)
        }
        XCTAssertTrue(A1T.allFinite(x))
        let residual = A1T.highFrequencyResidual(x, cutoff: 12000, sampleRate: fs, range: 2000..<x.count)
        print("[A1] 饱和参数跳变：12 kHz 以上残余 \(String(format: "%.1f", A1T.db(Double(residual)))) dBFS")
        XCTAssertLessThan(A1T.db(Double(residual)), -40)
        // 极端输入
        var big = A1T.noise(count: 20000, amp: 50)
        let sat2 = Saturator(sampleRate: fs, maxBlockSize: 4096)
        sat2.update(SaturationSettings(enabled: true, drive: .nan, mix: 5, lowHz: -1, highHz: .infinity, warmth: 9))
        sat2.update(SaturationSettings(enabled: true, drive: 1, mix: 1, lowHz: 30000, highHz: 10, warmth: 1))
        A1T.processInBlocks(&big, block: 4096) { p, n, _ in sat2.process(p, frameCount: n) }
        XCTAssertTrue(A1T.allFinite(big))
    }
}
