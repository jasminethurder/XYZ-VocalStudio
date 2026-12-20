import XCTest
@testable import VocalDSP

/// 【F】频响曲线编辑器画的“总响应”= EQSettings.responseDb + 低切（两级二阶高通，四阶巴特沃斯）。
/// 这里用真实的人声通道处理正弦信号，确认界面画的曲线和实际听到的一致（误差 < 0.3 dB）。
final class F_EQCurveMatchesChainTests: XCTestCase {
    /// 与 Sources/VocalStudio/EQCurveMath.swift 的 EQResponse.lowCutStageQs 一致
    private let lowCutQs: [Double] = [0.541_196_100_146_197, 1.306_562_964_876_376_5]

    private func uiCurveDb(_ v: VocalChainSettings, at f: Double, sampleRate: Double) -> Double {
        var db = v.eq.responseDb(at: [f], sampleRate: sampleRate)[0]
        if v.highPassEnabled {
            for q in lowCutQs {
                db += BiquadCoefficients.highPass(frequency: v.highPassHz, q: q, sampleRate: sampleRate)
                    .magnitudeDb(at: f, sampleRate: sampleRate)
            }
        }
        return db
    }

    /// 只留低切和 EQ，其余全部关掉
    private func toneOnlySettings() -> VocalChainSettings {
        var v = VocalChainSettings()
        v.leveler.enabled = false
        v.compressor.enabled = false
        v.deEsser.enabled = false
        v.harshness.enabled = false
        v.saturation.enabled = false
        v.room.enabled = false
        v.reverb.enabled = false
        v.delay.enabled = false
        v.highPassEnabled = true
        v.highPassHz = 84
        var bands = EQSettings.defaultBands
        let gains: [Double] = [1.5, 2.0, -3.0, -2.5, -4.0, 3.0]
        for i in bands.indices { bands[i].gainDb = gains[i] }
        v.eq.bands = bands
        return v
    }

    /// 正弦经过人声通道后的增益（dB，左声道，取稳定后的一段）
    private func measuredGainDb(_ v: VocalChainSettings, frequency f: Double, sampleRate sr: Double) -> Double {
        let block = 512
        let chain = VocalChainProcessor(sampleRate: sr, maxBlockSize: block)
        chain.update(v)
        let total = Int(sr * 0.8)
        let measureFrom = Int(sr * 0.4)
        var input = [Float](repeating: 0, count: block)
        var outL = [Float](repeating: 0, count: block)
        var outR = [Float](repeating: 0, count: block)
        var sumIn = 0.0, sumOut = 0.0
        var n = 0
        while n < total {
            let c = min(block, total - n)
            for i in 0..<c {
                input[i] = Float(0.1 * sin(2 * Double.pi * f * Double(n + i) / sr))
            }
            input.withUnsafeBufferPointer { ip in
                outL.withUnsafeMutableBufferPointer { lp in
                    outR.withUnsafeMutableBufferPointer { rp in
                        chain.process(input: ip.baseAddress!, outL: lp.baseAddress!, outR: rp.baseAddress!, frameCount: c)
                    }
                }
            }
            for i in 0..<c where n + i >= measureFrom {
                XCTAssertTrue(outL[i].isFinite)
                sumIn += Double(input[i] * input[i])
                sumOut += Double(outL[i] * outL[i])
            }
            n += c
        }
        return 10 * log10(max(sumOut, 1e-30) / max(sumIn, 1e-30))
    }

    func testDrawnCurveMatchesProcessing() {
        let sr = 48000.0
        let v = toneOnlySettings()
        let ref = 1000.0
        // 以 1 kHz 为基准，消掉声像（等功率居中 -3 dB）等与频率无关的增益
        let refMeasured = measuredGainDb(v, frequency: ref, sampleRate: sr)
        let refDrawn = uiCurveDb(v, at: ref, sampleRate: sr)
        for f in [50.0, 84, 120, 250, 500, 2800, 5500, 10000, 15000] {
            let measured = measuredGainDb(v, frequency: f, sampleRate: sr) - refMeasured
            let drawn = uiCurveDb(v, at: f, sampleRate: sr) - refDrawn
            XCTAssertEqual(measured, drawn, accuracy: 0.3, "频率 \(f) Hz：实际 \(measured) dB，曲线 \(drawn) dB")
        }
    }

    func testLowCutOffMeansFlatBelowEQ() {
        let sr = 44100.0
        var v = toneOnlySettings()
        v.highPassEnabled = false
        v.eq.enabled = false
        let ref = measuredGainDb(v, frequency: 1000, sampleRate: sr)
        for f in [40.0, 100, 5000] {
            XCTAssertEqual(measuredGainDb(v, frequency: f, sampleRate: sr) - ref, 0, accuracy: 0.2)
            XCTAssertEqual(uiCurveDb(v, at: f, sampleRate: sr), 0, accuracy: 1e-9)
        }
    }
}
