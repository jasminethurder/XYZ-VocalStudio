import XCTest
@testable import VocalCore
import VocalDSP
import VocalPitch

final class C_MixRendererTests: XCTestCase {
    let sr = 44100.0

    /// 依赖模块（VocalDSP 的响度表、混音引擎）还是桩时跳过需要真实处理的测试
    func requireRealDSP() throws {
        let n = Int(sr) * 2
        let tone = (0..<n).map { Float(0.1 * sin(2 * .pi * 1000 * Double($0) / sr)) }
        let l = LoudnessMeter.integratedLUFS([tone, tone], sampleRate: sr)
        if l < -100 { throw XCTSkip("VocalDSP 的响度表还没实现") }
    }

    /// 类似人声的测试信号：有起伏的谐波音 + 停顿
    func vocalLike(seconds: Double, amp: Float = 0.1) -> [Float] {
        let n = Int(seconds * sr)
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sr
            let phrase = t.truncatingRemainder(dividingBy: 2.0)
            guard phrase < 1.5 else { continue }
            let env = sin(.pi * phrase / 1.5)
            let f0 = 220 * (1 + 0.01 * sin(2 * .pi * 5.5 * t))
            var v = 0.0
            for h in 1...8 { v += sin(2 * .pi * f0 * Double(h) * t) / Double(h) }
            x[i] = amp * Float(env * v * 0.5)
        }
        return x
    }

    func backingLike(seconds: Double, amp: Float = 0.05) -> AudioData {
        let n = Int(seconds * sr)
        var l = [Float](repeating: 0, count: n), r = l
        var rng = Dither(seed: 7)
        for i in 0..<n {
            let t = Double(i) / sr
            let chord = sin(2 * .pi * 110 * t) + 0.7 * sin(2 * .pi * 164.8 * t) + 0.5 * sin(2 * .pi * 277.2 * t)
            l[i] = amp * Float(chord * 0.5 + 0.2 * (rng.uniform() - 0.5))
            r[i] = amp * Float(chord * 0.45 + 0.2 * (rng.uniform() - 0.5))
        }
        return AudioData(channels: [l, r], sampleRate: sr)
    }

    func assertFinite(_ a: AudioData, file: StaticString = #filePath, line: UInt = #line) {
        for ch in a.channels { XCTAssertTrue(ch.allSatisfy(\.isFinite), "输出有 NaN/Inf", file: file, line: line) }
    }

    func testOutputShape() {
        let v = vocalLike(seconds: 3)
        let b = backingLike(seconds: 2.5)   // 伴奏短一些：自动补零
        for content in ExportContent.allCases {
            let r = MixRenderer.render(vocal: v, backing: b, sampleRate: sr, settings: PresetLibrary.defaultPreset.mix, content: content)
            XCTAssertEqual(r.audio.channelCount, 2, "\(content)")
            // 带效果的内容结尾有混响/延迟尾巴（R1），干声等长
            assertRenderLength(r.audio.frameCount, input: v.count, settings: PresetLibrary.defaultPreset.mix, content: content,
                               sampleRate: sr, "\(content)")
            XCTAssertEqual(r.audio.sampleRate, sr)
            assertFinite(r.audio)
        }
        let empty = MixRenderer.render(vocal: [], backing: nil, sampleRate: sr, settings: MixSettings())
        XCTAssertEqual(empty.audio.frameCount, 0)
    }

    func testDryVocalPeakProtection() {
        var v = vocalLike(seconds: 2, amp: 0.5)
        v[1000] = 1.6
        let r = MixRenderer.render(vocal: v, backing: nil, sampleRate: sr, settings: MixSettings(), content: .tunedDryVocal)
        let peak = r.audio.channels[0].map { abs($0) }.max()!
        XCTAssertEqual(Double(peak), dbToGain(-1), accuracy: 1e-4, "峰值保护到 -1 dBFS")
        XCTAssertEqual(r.audio.channels[0], r.audio.channels[1])
        // 波形形状不变（只是整体缩放）
        let g = r.audio.channels[0][1000] / v[1000]
        XCTAssertEqual(r.audio.channels[0][5000], v[5000] * g, accuracy: 1e-6)

        let quiet = vocalLike(seconds: 1, amp: 0.2)
        let r2 = MixRenderer.render(vocal: quiet, backing: nil, sampleRate: sr, settings: MixSettings(), content: .tunedDryVocal)
        XCTAssertEqual(r2.audio.channels[0], quiet, "峰值没超就原样输出")
        XCTAssertEqual(r2.makeupGainDb, 0)
    }

    func testProgressIsMonotonic() {
        let v = vocalLike(seconds: 2)
        var values: [Double] = []
        _ = MixRenderer.render(vocal: v, backing: backingLike(seconds: 2), sampleRate: sr,
                               settings: PresetLibrary.defaultPreset.mix, progress: { values.append($0) })
        XCTAssertFalse(values.isEmpty)
        XCTAssertEqual(values.last ?? 0, 1, accuracy: 1e-9)
        XCTAssertEqual(values, values.sorted(), "进度应单调")
    }

    /// 延迟补偿：效果全关时，脉冲在输出里的位置与输入一致
    func testLatencyCompensation() throws {
        try requireRealDSP()
        var s = MixSettings()
        s.vocal.highPassEnabled = false
        s.vocal.leveler.enabled = false
        s.vocal.compressor.enabled = false
        s.vocal.deEsser.enabled = false
        s.vocal.harshness.enabled = false
        s.vocal.eq.enabled = false
        s.vocal.saturation.enabled = false
        s.vocal.room.enabled = false
        s.vocal.reverb.enabled = false
        s.vocal.delay.enabled = false
        s.backing.duckingEnabled = false
        s.master.normalize = false
        s.master.limiterEnabled = true
        s.master.ceilingDbTP = -1
        var v = [Float](repeating: 0, count: 20_000)
        v[7_000] = 0.25
        let r = MixRenderer.render(vocal: v, backing: nil, sampleRate: sr, settings: s)
        let out = r.audio.channels[0]
        let idx = out.indices.max { abs(out[$0]) < abs(out[$1]) }!
        XCTAssertEqual(idx, 7_000, accuracy: 2, "延迟没补偿：峰值在 \(idx)")
        XCTAssertGreaterThan(abs(out[idx]), 0.1)
    }

    func testNormalizeHitsTarget() throws {
        try requireRealDSP()
        let v = vocalLike(seconds: 12, amp: 0.08)
        let b = backingLike(seconds: 12, amp: 0.04)
        var s = PresetLibrary.defaultPreset.mix
        s.vocal.inputTrimDb = 3
        s.backing.inputTrimDb = 3
        let r = MixRenderer.render(vocal: v, backing: b, sampleRate: sr, settings: s)
        XCTAssertEqual(r.integratedLUFS, s.master.targetLUFS, accuracy: 0.6, "综合响度 \(r.integratedLUFS)")
        XCTAssertLessThanOrEqual(r.truePeakDb, s.master.ceilingDbTP + 0.15, "真峰值 \(r.truePeakDb)")
        // 结果里报告的数值与重新测量一致
        XCTAssertEqual(LoudnessMeter.integratedLUFS(r.audio.channels, sampleRate: sr), r.integratedLUFS, accuracy: 0.01)
        assertFinite(r.audio)

        // 关闭 normalize：补偿增益 0
        var s2 = s
        s2.master.normalize = false
        XCTAssertEqual(MixRenderer.makeupGainDb(vocal: v, backing: b, sampleRate: sr, settings: s2), 0)
        let r2 = MixRenderer.render(vocal: v, backing: b, sampleRate: sr, settings: s2)
        XCTAssertEqual(r2.makeupGainDb, 0)

        // makeupGainDb 与 measurePreMasterLUFS 一致
        let pre = MixRenderer.measurePreMasterLUFS(vocal: v, backing: b, sampleRate: sr, settings: s)
        XCTAssertEqual(MixRenderer.makeupGainDb(vocal: v, backing: b, sampleRate: sr, settings: s), s.master.targetLUFS - pre, accuracy: 1e-9)
    }

    /// 分轨沿用完整混音的补偿增益：限幅器关闭时，人声分轨 + 伴奏分轨 = 完整混音
    func testStemsUseFullMixGain() throws {
        try requireRealDSP()
        let v = vocalLike(seconds: 8, amp: 0.08)
        let b = backingLike(seconds: 8, amp: 0.04)
        var s = PresetLibrary.defaultPreset.mix
        s.master.limiterEnabled = false
        s.master.targetLUFS = -20      // 低一点，避免触发安全软削波
        let full = MixRenderer.render(vocal: v, backing: b, sampleRate: sr, settings: s, content: .fullMix)
        let vocalOnly = MixRenderer.render(vocal: v, backing: b, sampleRate: sr, settings: s, content: .vocalWithEffects)
        let backingOnly = MixRenderer.render(vocal: v, backing: b, sampleRate: sr, settings: s, content: .backing)
        XCTAssertEqual(vocalOnly.makeupGainDb, full.makeupGainDb, accuracy: 1e-9)
        XCTAssertEqual(backingOnly.makeupGainDb, full.makeupGainDb, accuracy: 1e-9)
        XCTAssertEqual(full.integratedLUFS, -20, accuracy: 0.1)
        // （人声分轨有停顿，响度门限会去掉静音段，所以它的综合响度可能比完整混音还高，这里不比较）
        XCTAssertLessThan(backingOnly.integratedLUFS, full.integratedLUFS)
        var maxErr: Float = 0, peak: Float = 0
        for c in 0..<2 {
            for i in 0..<v.count {
                let f = full.audio.channels[c][i]
                maxErr = max(maxErr, abs(f - vocalOnly.audio.channels[c][i] - backingOnly.audio.channels[c][i]))
                peak = max(peak, abs(f))
            }
        }
        XCTAssertLessThan(20 * log10(Double(maxErr / peak)), -60, "分轨相加应等于完整混音")
    }

    func testBypassGain() throws {
        try requireRealDSP()
        let v = vocalLike(seconds: 6, amp: 0.1)
        var s = MixSettings()
        s.vocal.inputTrimDb = 6
        let target = -14.0
        let g = MixRenderer.bypassGainDb(vocal: v, backing: nil, sampleRate: sr, settings: s, targetLUFS: target)
        // 手算：人声 × trim × bypassGain 放在 L/R
        let k = Float(dbToGain(6 + g))
        let ch = v.map { $0 * k }
        XCTAssertEqual(LoudnessMeter.integratedLUFS([ch, ch], sampleRate: sr), target, accuracy: 0.05)
        XCTAssertEqual(MixRenderer.bypassGainDb(vocal: [Float](repeating: 0, count: 1000), backing: nil, sampleRate: sr,
                                                settings: s, targetLUFS: target), 0, "静音时不给增益")
    }
}
