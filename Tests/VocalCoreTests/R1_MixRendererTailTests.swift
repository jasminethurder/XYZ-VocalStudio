import XCTest
@testable import VocalCore
import VocalDSP

/// 【R1】导出结尾的混响/延迟尾巴、开头结尾的去咔哒淡入淡出。
///
/// 问题：用户的录音唱完最后一个字 0.5 秒左右文件就结束了；之前导出严格等于原长度，
/// 混响开着时尾巴在最后一个样本处被一刀切断（KTV 预设结尾最后 20 ms 还有 −40 dB），听起来像“咔”地断掉。
/// 现在：带人声效果的导出在原长度之后继续渲染（≤ 3 秒），去掉听不见的部分，最后一段淡出到 0。
final class R1_MixRendererTailTests: XCTestCase {
    let sr = 44100.0

    /// 一直唱到文件最后一个样本的人声（模拟“唱完就停”的手机录音）
    func vocalToTheEnd(seconds: Double, amp: Float = 0.2) -> [Float] {
        let n = Int(seconds * sr)
        return (0..<n).map { i in
            let t = Double(i) / sr
            var v = 0.0
            for h in 1...6 { v += sin(2 * .pi * 233 * Double(h) * t) / Double(h) }
            return amp * Float(0.5 * v * (0.8 + 0.2 * sin(2 * .pi * 3 * t)))
        }
    }

    func backing(seconds: Double, amp: Float = 0.05) -> AudioData {
        let n = Int(seconds * sr)
        let l = (0..<n).map { amp * Float(sin(2 * .pi * 110 * Double($0) / sr) + 0.5 * sin(2 * .pi * 165 * Double($0) / sr)) }
        let r = (0..<n).map { amp * Float(sin(2 * .pi * 110 * Double($0) / sr + 0.3) + 0.5 * sin(2 * .pi * 220 * Double($0) / sr)) }
        return AudioData(channels: [l, r], sampleRate: sr)
    }

    func spaceOff(_ s: MixSettings) -> MixSettings {
        var s = s
        s.vocal.reverb.enabled = false
        s.vocal.room.enabled = false
        s.vocal.delay.enabled = false
        return s
    }

    func rmsDb(_ x: ArraySlice<Float>) -> Double {
        guard !x.isEmpty else { return -240 }
        let e = x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count)
        return 10 * log10(max(e, 1e-24))
    }

    func requireRealDSP() throws {
        let tone = (0..<Int(sr)).map { Float(0.1 * sin(2 * .pi * 1000 * Double($0) / sr)) }
        if LoudnessMeter.integratedLUFS([tone, tone], sampleRate: sr) < -100 { throw XCTSkip("VocalDSP 还是桩") }
    }

    // MARK: -

    /// 混响开着、唱到最后一个样本：导出比原长度长，尾巴真的有混响，结尾淡出到 0；原长度内的内容不变
    func testReverbTailIsRenderedAndFadesOut() throws {
        try requireRealDSP()
        let v = vocalToTheEnd(seconds: 4)
        let b = backing(seconds: 4)
        let n = v.count
        for id in ["warm-intimate", "ktv-hall", "pop-smooth"] {
            let s = try XCTUnwrap(PresetLibrary.preset(id: id)).mix
            let tail = MixRenderer.tailSeconds(for: s)
            XCTAssertGreaterThan(tail, 0.2, "\(id) 开着混响，应该有尾巴")
            XCTAssertLessThanOrEqual(tail, MixRenderer.maxTailSeconds)

            let r = MixRenderer.render(vocal: v, backing: b, sampleRate: sr, settings: s, content: .fullMix)
            let out = r.audio
            let len = out.frameCount
            print("R1 尾巴（\(id)）：估算 \(String(format: "%.2f", tail)) s，实际多出 \(String(format: "%.2f", Double(len - n) / sr)) s，真峰值 \(String(format: "%.2f", r.truePeakDb)) dBTP")
            XCTAssertGreaterThan(len, n + Int(0.2 * sr), "\(id)：混响尾巴应该被渲染出来")
            XCTAssertLessThanOrEqual(len, n + Int(MixRenderer.maxTailSeconds * sr) + 1, "\(id)：尾巴最长 3 秒")
            for ch in out.channels {
                XCTAssertTrue(ch.allSatisfy(\.isFinite), "\(id)：输出有 NaN/Inf")
                // 尾巴开头确实有混响（而不是补的静音）
                XCTAssertGreaterThan(rmsDb(ch[n..<(n + Int(0.1 * sr))]), -60, "\(id)：原长度之后应该还能听到混响")
                // 文件最后一个样本 ≈ 0，最后 10 ms 已经听不见
                XCTAssertLessThan(abs(ch[len - 1]), 1e-5, "\(id)：结尾要淡出到 0")
                XCTAssertLessThan(rmsDb(ch[(len - Int(0.01 * sr))...]), -70, "\(id)：结尾 10 ms 应该已经听不见")
            }
            XCTAssertLessThanOrEqual(r.truePeakDb, s.master.ceilingDbTP + 0.1, "\(id)：真峰值超过上限")

            // 原长度内与“不加尾巴”的渲染逐样本相同（尾巴只是在后面接着渲染，不改变歌曲本身）
            let same = MixRenderer.renderPass(vocal: v, backing: b, sampleRate: sr, settings: s, makeupDb: r.makeupGainDb,
                                              vocalMuted: false, backingMuted: false, progress: nil)
            XCTAssertEqual(same[0].count, n)
            var d: Float = 0
            for c in 0..<2 { for i in 0..<n { d = max(d, abs(same[c][i] - out.channels[c][i])) } }
            XCTAssertLessThan(d, 1e-6, "\(id)：加尾巴不应改变原长度内的内容")
        }
    }

    /// 尾巴在 3 秒处被截住时（超长混响），也要淡出到 0，不能一刀切
    func testVeryLongReverbIsCappedAndFaded() throws {
        try requireRealDSP()
        let v = vocalToTheEnd(seconds: 2)
        var s = PresetLibrary.defaultPreset.mix
        s.vocal.reverb.enabled = true
        s.vocal.reverb.decaySeconds = 8
        s.vocal.reverb.levelDb = 0
        s.vocal.reverb.duckingDb = 0
        XCTAssertEqual(MixRenderer.tailSeconds(for: s), MixRenderer.maxTailSeconds, accuracy: 1e-9)
        let r = MixRenderer.render(vocal: v, backing: nil, sampleRate: sr, settings: s, content: .vocalWithEffects)
        let len = r.audio.frameCount
        XCTAssertEqual(len, v.count + Int(MixRenderer.maxTailSeconds * sr), accuracy: Int(0.02 * sr), "8 秒混响：尾巴应该用满 3 秒")
        for ch in r.audio.channels {
            XCTAssertTrue(ch.allSatisfy(\.isFinite))
            XCTAssertLessThan(abs(ch[len - 1]), 1e-6, "截住的尾巴也要淡出到 0")
            // 淡出是平滑的：最后 1 秒每 200 ms 的电平单调下降（混响本身有调制起伏，允许 1 dB），最后 200 ms 已经很轻
            let w = Int(0.2 * sr)
            var levels: [Double] = []
            var k = len - 5 * w
            while k + w <= len { levels.append(rmsDb(ch[k..<(k + w)])); k += w }
            for j in 1..<levels.count { XCTAssertLessThan(levels[j], levels[j - 1] + 1, "淡出不平滑：\(levels)") }
            XCTAssertLessThan(levels.last!, levels.first! - 20, "淡出应该把尾巴压下去：\(levels)")
        }
    }

    /// 空间效果全关：没有尾巴，长度与歌曲相同；干声和伴奏分轨永远与歌曲等长
    func testNoTailWithoutSpaceEffectsAndForDryOrBackingStems() throws {
        try requireRealDSP()
        let v = vocalToTheEnd(seconds: 3)
        let b = backing(seconds: 3)
        let s = PresetLibrary.preset(id: "ktv-hall")!.mix
        XCTAssertEqual(MixRenderer.tailSeconds(for: spaceOff(s)), 0)
        for content in ExportContent.allCases {
            let off = MixRenderer.render(vocal: v, backing: b, sampleRate: sr, settings: spaceOff(s), content: content)
            XCTAssertEqual(off.audio.frameCount, v.count, "空间效果全关时不加尾巴：\(content)")
            let on = MixRenderer.render(vocal: v, backing: b, sampleRate: sr, settings: s, content: content)
            switch content {
            case .tunedDryVocal, .backing:
                XCTAssertEqual(on.audio.frameCount, v.count, "\(content) 应与歌曲等长")
            case .fullMix, .vocalWithEffects:
                XCTAssertGreaterThan(on.audio.frameCount, v.count, "\(content) 应带混响尾巴")
            }
            for ch in on.audio.channels { XCTAssertTrue(ch.allSatisfy(\.isFinite), "\(content)") }
        }
    }

    /// 录音第一个/最后一个样本处还有声音：导出开头和结尾都没有台阶（咔哒声）
    func testEdgesDoNotClick() throws {
        try requireRealDSP()
        let n = Int(2 * sr)
        // 正弦在第一个样本就是最大值、最后一个样本也接近最大值（最坏情况）
        let v = (0..<n).map { Float(0.3 * cos(2 * .pi * 440 * Double($0) / sr)) }
        var s = MixSettings()
        s.vocal.highPassEnabled = false
        s.vocal.compressor.enabled = false
        s.vocal.deEsser.enabled = false
        s.vocal.eq.enabled = false
        s = spaceOff(s)
        s.master.normalize = false
        let r = MixRenderer.render(vocal: v, backing: nil, sampleRate: sr, settings: s, content: .fullMix)
        let x = r.audio.channels[0]
        XCTAssertEqual(x.count, n)
        func d2(_ i: Int) -> Float { abs(x[i + 1] - 2 * x[i] + x[i - 1]) }
        var steady: Float = 0
        for i in Int(0.5 * sr)..<Int(1.5 * sr) { steady = max(steady, d2(i)) }
        // 开头：第一个样本很小，前 20 ms 的二阶差分不超过稳态
        XCTAssertLessThan(abs(x[0]), 0.01, "开头第一个样本应该从 0 附近开始")
        var head: Float = 0
        for i in 1..<Int(0.02 * sr) { head = max(head, d2(i)) }
        // 结尾：最后一个样本很小，最后 20 ms 的二阶差分不超过稳态
        XCTAssertLessThan(abs(x[n - 1]), 0.01, "结尾最后一个样本应该淡到 0 附近")
        var tail: Float = 0
        for i in (n - Int(0.02 * sr))..<(n - 1) { tail = max(tail, d2(i)) }
        print("R1 边缘：稳态二阶差分 \(steady)，开头 \(head)，结尾 \(tail)")
        // 256 样本的线性淡入淡出在拐角处留下约 2 倍稳态的二阶差分（听不出来）；不淡的话是 0.3（稳态的数百倍）
        XCTAssertLessThan(head, steady * 3, "开头有咔哒声")
        XCTAssertLessThan(tail, steady * 3, "结尾有咔哒声")
    }

    /// 尾巴长度估算：越长的混响/越大的反馈尾巴越长；异常值不会出 NaN
    func testTailEstimateIsSane() {
        var s = spaceOff(MixSettings())
        XCTAssertEqual(MixRenderer.tailSeconds(for: s), 0)
        s.vocal.room = ReverbSettings.defaultRoom
        s.vocal.room.enabled = true
        let room = MixRenderer.tailSeconds(for: s)
        XCTAssertGreaterThan(room, 0.1)
        XCTAssertLessThan(room, 1)
        s.vocal.reverb.enabled = true
        s.vocal.reverb.decaySeconds = 2.5
        s.vocal.reverb.levelDb = -16
        let hall = MixRenderer.tailSeconds(for: s)
        XCTAssertGreaterThan(hall, room)
        s = spaceOff(MixSettings())
        s.vocal.delay.enabled = true
        s.vocal.delay.feedback = 0.2
        let shortFb = MixRenderer.tailSeconds(for: s)
        s.vocal.delay.feedback = 0.6
        XCTAssertGreaterThan(MixRenderer.tailSeconds(for: s), shortFb)
        s.vocal.delay.leftMs = .nan
        s.vocal.delay.feedback = .infinity
        s.vocal.reverb.enabled = true
        s.vocal.reverb.decaySeconds = .nan
        let weird = MixRenderer.tailSeconds(for: s)
        XCTAssertTrue(weird.isFinite && weird >= 0 && weird <= MixRenderer.maxTailSeconds)
    }
}
