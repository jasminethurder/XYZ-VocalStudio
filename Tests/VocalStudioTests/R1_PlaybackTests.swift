import XCTest
@testable import VocalStudio
import VocalCore
import VocalDSP

// 【R1】播放引擎（PlaybackEngine / PlaybackRenderContext）的回归测试：
// - 试听 = 导出：同一工程、同一设置，512 帧块的实时渲染与 MixRenderer 离线渲染逐样本一致（补偿延迟后 < −60 dB）
// - A/B 原声等响度
// - 走带边界（开始、跳转、循环、A/B、修音缓冲热替换、静音、暂停、播放到末尾）不爆音
// - 播放到末尾后混响/延迟尾巴自然响完，不会在还听得见时被切断
// - 没有伴奏的工程
// - 渲染回调（音频线程）不分配、不释放内存
// 测试不连声卡：PlaybackEngine.offlineForTesting 让 play() 只建渲染上下文，由测试拉取音频。

@MainActor
final class R1_PlaybackTests: XCTestCase {
    let sr = R1Sig.sr

    func preset(_ id: String) -> MixSettings {
        var s = (PresetLibrary.preset(id: id) ?? PresetLibrary.defaultPreset).mix
        s.vocal.inputTrimDb = 6
        s.backing.inputTrimDb = 6
        return s
    }

    func relDb(_ a: [Float], _ aOffset: Int, _ b: [Float], count: Int) -> Double {
        var maxErr: Float = 0, peak: Float = 0
        for i in 0..<count {
            maxErr = max(maxErr, abs(a[aOffset + i] - b[i]))
            peak = max(peak, abs(b[i]))
        }
        return 20 * log10(Double(max(maxErr, 1e-12)) / Double(max(peak, 1e-12)))
    }

    // MARK: 试听 = 导出

    func testPlaybackMatchesExportRender() throws {
        // 第一个样本就有声音（检查开头淡入也一致），最后一个样本还在唱（检查结尾淡出和混响尾巴）
        let vocal = R1Sig.vocalLike(seconds: 9, lead: 0)
        let backing = R1Sig.backingLike(seconds: 9, lead: 0)
        let n = vocal.count
        for id in ["warm-intimate", "pop-smooth", "ktv-hall"] {
            let s = preset(id)
            let export = MixRenderer.render(vocal: vocal, backing: backing, sampleRate: sr, settings: s, content: .fullMix)
            XCTAssertGreaterThanOrEqual(export.audio.frameCount, n)
            for block in [512, 471, 1024, 137] {
                let e = R1Play.engine(vocal: vocal, backing: backing, settings: s, makeupDb: export.makeupGainDb)
                let lat = e.latencyFrames
                try e.play()
                let out = R1Play.pull(e, frames: export.audio.frameCount + lat, block: block)
                let dL = relDb(out.l, lat, export.audio.channels[0], count: n)
                let dR = relDb(out.r, lat, export.audio.channels[1], count: n)
                print("R1 试听 vs 导出（\(id)，\(block) 帧块）：L \(String(format: "%.1f", dL)) dB，R \(String(format: "%.1f", dR)) dB")
                XCTAssertLessThan(max(dL, dR), -60, "\(id) / \(block) 帧块：试听与导出不一致")
                // 结尾的混响尾巴：试听停下后继续处理静音，导出也多渲染了尾巴（导出最后一段有淡出，只比前一半）
                let tail = export.audio.frameCount - n
                if tail > 8 {
                    let half = tail / 2
                    let tl = Array(export.audio.channels[0][n..<(n + half)])
                    let d = relDb(out.l, lat + n, tl, count: half)
                    print("R1 尾巴（\(id)，\(block)）：长度 \(tail)，前一半差异 \(d) dB")
                    XCTAssertLessThan(d, -60, "\(id)：导出的尾巴与试听停下后的尾巴不一致（\(d) dB）")
                }
            }
        }
    }

    // MARK: A/B 等响度

    func testABOriginalIsLoudnessMatched() throws {
        let vocal = R1Sig.vocalLike(seconds: 12, amp: 0.2)
        let backing = R1Sig.backingLike(seconds: 12, amp: 0.1)
        for id in ["warm-intimate", "ktv-hall"] {
            for normalize in [true, false] {
                var s = preset(id)
                s.master.normalize = normalize
                // 与 AppState.runLoudnessMeasurement 相同的算法
                let makeup = MixRenderer.makeupGainDb(vocal: vocal, backing: backing, sampleRate: sr, settings: s)
                let target = normalize ? s.master.targetLUFS
                    : MixRenderer.measurePreMasterLUFS(vocal: vocal, backing: backing, sampleRate: sr, settings: s)
                let bypass = MixRenderer.bypassGainDb(vocal: vocal, backing: backing, sampleRate: sr, settings: s, targetLUFS: target)

                let ep = R1Play.engine(vocal: vocal, backing: backing, settings: s, makeupDb: makeup)
                try ep.play()
                let processed = R1Play.pull(ep, frames: vocal.count)
                let eo = R1Play.engine(vocal: vocal, backing: backing, settings: s, makeupDb: makeup)
                eo.setBypass(original: true, gainDb: bypass)
                try eo.play()
                let original = R1Play.pull(eo, frames: vocal.count)
                let lp = LoudnessMeter.integratedLUFS([processed.l, processed.r], sampleRate: sr)
                let lo = LoudnessMeter.integratedLUFS([original.l, original.r], sampleRate: sr)
                print("R1 A/B（\(id)，normalize=\(normalize)）：处理后 \(String(format: "%.2f", lp)) LUFS，原声 \(String(format: "%.2f", lo)) LUFS")
                XCTAssertEqual(lo, lp, accuracy: 0.5, "\(id)：A/B 原声与处理后的响度差太多")
            }
        }
    }

    // MARK: 走带边界不爆音

    /// 一串界面操作：跳转、A/B、静音、修音热替换、循环、暂停、跳到末尾
    func runTransportScript(_ e: PlaybackEngine, frames: Int, replacement: [Float]) -> (l: [Float], r: [Float]) {
        let total = frames + Int(3 * sr)
        return R1Play.pull(e, frames: total) { b, _ in
            switch b {
            case 40: e.seek(toFrame: 100_000)
            case 60: e.setBypass(original: true, gainDb: 1)
            case 70: e.setBypass(original: false, gainDb: 1)
            case 80: e.setMonitor(vocalMuted: true, backingMuted: false)
            case 90: e.setMonitor(vocalMuted: false, backingMuted: false)
            case 95: e.setMonitor(vocalMuted: false, backingMuted: true)
            case 100: e.setMonitor(vocalMuted: false, backingMuted: false)
            case 110: e.replaceTuned(replacement)
            case 120: e.setLoop(enabled: true, start: 150_000 / self.sr, end: 180_000 / self.sr)
            case 112: e.replaceTuned(replacement.map { -$0 })          // 交叉淡化还没完又来一次
            case 300: e.setLoop(enabled: false, start: 0, end: 0)
            case 310: e.pause()
            case 320: try? e.play()
            case 330: e.seek(toFrame: frames - 30_000)
            case 335: e.seek(toFrame: frames - 20_000)                  // 跳转的淡出还没完又跳
            default: break
            }
        }
    }

    func testTransportEventsDoNotClick() throws {
        let n = Int(10 * sr)
        // 纯音：任何台阶都会在二阶差分上变成尖峰。原声与修音后相位不同，A/B 与热替换都必须交叉淡化
        let tuned = R1Sig.sine(n, 330, 0.3)
        let original = R1Sig.sine(n, 330, 0.3, phase: .pi / 2)
        let bl = R1Sig.sine(n, 110, 0.2), br = R1Sig.sine(n, 110, 0.2, phase: 1)
        let backing = AudioData(channels: [bl, br], sampleRate: sr)
        let e = R1Play.engine(vocal: original, tuned: tuned, backing: backing, settings: R1Sig.transparentSettings())
        try e.play()
        let out = runTransportScript(e, frames: n, replacement: R1Sig.sine(n, 330, 0.3, phase: .pi))
        XCTAssertTrue(out.l.allSatisfy(\.isFinite) && out.r.allSatisfy(\.isFinite))
        // 稳态纯音的二阶差分约 0.3·(2π·330/44100)² + 0.2·(2π·110/44100)² ≈ 0.0007；256 样本的淡入淡出拐点约 0.002
        let dl = R1Play.maxSecondDiff(out.l), dr = R1Play.maxSecondDiff(out.r)
        print("R1 走带事件（纯音）：二阶差分最大 L \(dl.value) @\(dl.index)，R \(dr.value) @\(dr.index)")
        XCTAssertLessThan(max(dl.value, dr.value), 0.006, "走带操作产生了爆音/台阶")
        // 播放到末尾后输出回到静音（不是卡在某个值上）
        XCTAssertLessThan(abs(out.l.last!) + abs(out.r.last!), 1e-6)
    }

    func testTransportEventsWithFullEffectsStaySmooth() throws {
        let n = Int(10 * sr)
        let tuned = R1Sig.sine(n, 330, 0.12)
        let original = R1Sig.sine(n, 330, 0.12, phase: .pi / 2)
        let backing = AudioData(channels: [R1Sig.sine(n, 110, 0.08), R1Sig.sine(n, 110, 0.08, phase: 1)], sampleRate: sr)
        let s = preset("pop-smooth")
        // 参照：同样的信号不做任何操作，测稳态二阶差分（效果器让信号更复杂）
        let ref = R1Play.engine(vocal: original, tuned: tuned, backing: backing, settings: s, makeupDb: 4)
        try ref.play()
        let refOut = R1Play.pull(ref, frames: Int(6 * sr))
        let base = max(R1Play.maxSecondDiff(refOut.l, from: Int(sr)).value, R1Play.maxSecondDiff(refOut.r, from: Int(sr)).value)

        let e = R1Play.engine(vocal: original, tuned: tuned, backing: backing, settings: s, makeupDb: 4)
        try e.play()
        let out = runTransportScript(e, frames: n, replacement: R1Sig.sine(n, 330, 0.12, phase: .pi))
        XCTAssertTrue(out.l.allSatisfy(\.isFinite) && out.r.allSatisfy(\.isFinite))
        let dl = R1Play.maxSecondDiff(out.l), dr = R1Play.maxSecondDiff(out.r)
        let d = max(dl.value, dr.value)
        print("R1 走带事件（全部效果）：二阶差分最大 L \(dl.value) @块\(dl.index / 512)，R \(dr.value) @块\(dr.index / 512)，稳态参照 \(base)")
        XCTAssertLessThan(d, max(3 * base, 0.006), "全部效果开启时走带操作产生了爆音")
    }

    // MARK: 播放到末尾：尾巴自然响完

    func testPlayToEndLetsLongTailsRingOut() throws {
        let n = Int(6 * sr)
        let vocal = R1Sig.vocalLike(seconds: 6, lead: 0, amp: 0.2)
        var s = preset("ktv-hall")
        s.vocal.reverb.decaySeconds = 4
        s.vocal.delay.feedback = 0.85          // 用户能设的最大反馈：回声 4 秒后还听得见
        s.vocal.delay.duckingDb = 0
        let e = R1Play.engine(vocal: vocal, backing: nil, settings: s, makeupDb: 0)
        e.seek(toFrame: n - Int(2 * sr))
        try e.play()
        let out = R1Play.pull(e, frames: Int(40 * sr))
        XCTAssertTrue(out.l.allSatisfy(\.isFinite))
        // 最后一个非零样本之前 50 ms 内的电平：尾巴应该是自己衰减到听不见才停，而不是被切断
        var last = out.l.count - 1
        while last > 0 && out.l[last] == 0 && out.r[last] == 0 { last -= 1 }
        let w = Int(0.05 * sr)
        var pk: Float = 0
        for i in max(0, last - w)...last { pk = max(pk, abs(out.l[i]), abs(out.r[i])) }
        let stopAt = Double(last) / sr
        print("R1 播放到末尾：尾巴在第 \(String(format: "%.2f", stopAt)) 秒停止处理，停止前 50 ms 峰值 \(20 * log10(Double(max(pk, 1e-12)))) dBFS")
        XCTAssertLessThan(pk, 1e-4, "尾巴在还听得见的时候（\(pk)）被切断了")
        XCTAssertLessThan(stopAt, 39, "尾巴一直没停（应该最多 30 秒）")
    }

    // MARK: 没有伴奏

    func testProjectWithoutBacking() throws {
        let n = Int(4 * sr)
        let vocal = R1Sig.sine(n, 330, 0.3)
        let e = R1Play.engine(vocal: vocal, tuned: R1Sig.sine(n, 330, 0.3, phase: 1), backing: nil, settings: R1Sig.transparentSettings())
        try e.play()
        let out = R1Play.pull(e, frames: n + Int(sr)) { b, _ in
            if b == 50 { e.setBypass(original: true, gainDb: 0) }
            if b == 80 { e.setMonitor(vocalMuted: false, backingMuted: true) }
            if b == 100 { e.setBypass(original: false, gainDb: 0) }
        }
        XCTAssertTrue(out.l.allSatisfy(\.isFinite) && out.r.allSatisfy(\.isFinite))
        // 单声道人声在中间：左右相同
        var maxLR: Float = 0
        for i in 0..<out.l.count { maxLR = max(maxLR, abs(out.l[i] - out.r[i])) }
        XCTAssertLessThan(maxLR, 1e-5)
        XCTAssertLessThan(R1Play.maxSecondDiff(out.l).value, 0.006)
        let rms = sqrt(out.l[Int(sr)..<Int(2 * sr)].reduce(0) { $0 + Double($1 * $1) } / sr)
        XCTAssertGreaterThan(rms, 0.1, "没有伴奏时人声应该正常播放")
    }

    /// 修音缓冲在交叉淡化期间被替换：旧缓冲要等音频线程确认不再使用才释放（不能提前释放导致读到已释放的内存）
    func testRetiredBuffersAreKeptUntilAcknowledged() throws {
        let n = Int(3 * sr)
        let e = R1Play.engine(vocal: R1Sig.sine(n, 330, 0.3), backing: nil, settings: R1Sig.transparentSettings())
        try e.play()
        var outs: [Float] = []
        let out = R1Play.pull(e, frames: Int(2 * sr), block: 64) { b, _ in
            // 每块都替换一次（比 256 样本的交叉淡化还快）
            if b > 10 && b < 400 { e.replaceTuned(R1Sig.sine(n, 330, 0.3, phase: Double(b % 7))) }
        }
        outs = out.l
        XCTAssertTrue(outs.allSatisfy(\.isFinite))
        XCTAssertLessThan(outs.map(abs).max() ?? 0, 0.5, "读到了无效数据")
    }

    // MARK: 实时安全

    func testRenderCallbackDoesNotAllocate() throws {
        guard R1AllocCounter.hookSlot != nil else { throw XCTSkip("找不到 malloc_logger 钩子") }
        let n = Int(8 * sr)
        let vocal = R1Sig.vocalLike(seconds: 8)
        let backing = R1Sig.backingLike(seconds: 8)
        let e = R1Play.engine(vocal: vocal, backing: backing, settings: preset("pop-smooth"), makeupDb: 3)
        try e.play()
        let replacement = R1Sig.vocalLike(seconds: 8, amp: 0.1)
        // 预热（所有路径走一遍）
        _ = runTransportScript(e, frames: n, replacement: replacement)
        e.seek(toFrame: 0)
        try e.play()
        var total = R1AllocStats()
        var l = [Float](repeating: 0, count: 512), r = l
        let s0 = preset("pop-smooth")
        for b in 0..<600 {
            // “界面线程”的操作（不计入）
            switch b {
            case 50: e.seek(toFrame: 200_000)
            case 80: e.setBypass(original: true, gainDb: 1)
            case 120: e.setBypass(original: false, gainDb: 1)
            case 150: e.replaceTuned(replacement)
            case 200: e.setLoop(enabled: true, start: 5.0, end: 5.5)
            case 260: e.setMonitor(vocalMuted: true, backingMuted: false)
            case 280: e.setMonitor(vocalMuted: false, backingMuted: false)
            case 400: e.setLoop(enabled: false, start: 0, end: 0)
            case 450: e.pause()
            default: break
            }
            if b % 5 == 0 {
                var s = s0
                s.vocal.eq.bands = s.vocal.eq.bands.map { var x = $0; x.gainDb += Double(b % 3); return x }
                s.vocal.reverb.decaySeconds = 1 + Double(b % 10) / 10
                e.setSettings(s)
            }
            let res = l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    R1AllocCounter.measure { e.renderForTesting(frameCount: 512, left: lp.baseAddress!, right: rp.baseAddress!) }
                }
            }
            total = total + (res ?? R1AllocStats())
            _ = e.poll()    // 主线程定时器：释放旧缓冲（不计入）
        }
        r1AssertRealtimeSafe(total, "播放渲染回调")
    }

    /// 实时余量：512 帧块，全部效果开启，最坏一块的耗时（release 下远小于 11.6 ms）
    func testRenderCallbackWorstCaseTime() throws {
        let vocal = R1Sig.vocalLike(seconds: 30)
        let backing = R1Sig.backingLike(seconds: 30)
        let e = R1Play.engine(vocal: vocal, backing: backing, settings: preset("ktv-hall"), makeupDb: 3)
        try e.play()
        var l = [Float](repeating: 0, count: 512), r = l
        var times: [Double] = []
        for b in 0..<2000 {
            if b % 50 == 0 {
                var s = preset("ktv-hall")
                s.vocal.reverb.size = Double(b % 300) / 300
                e.setSettings(s)
            }
            if b == 700 { e.seek(toFrame: 100_000) }
            if b == 900 { e.setBypass(original: true, gainDb: 0) }
            if b == 1000 { e.setBypass(original: false, gainDb: 0) }
            let t0 = DispatchTime.now().uptimeNanoseconds
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    e.renderForTesting(frameCount: 512, left: lp.baseAddress!, right: rp.baseAddress!)
                }
            }
            times.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        }
        let sorted = times.dropFirst(5).sorted()
        let worst = sorted.last ?? 0
        let p99 = sorted[Int(Double(sorted.count) * 0.99)]
        let p999 = sorted[Int(Double(sorted.count) * 0.999)]
        let mean = sorted.reduce(0, +) / Double(sorted.count)
        let worstBlocks = times.indices.sorted { times[$0] > times[$1] }.prefix(3).map { "块\($0)=\(String(format: "%.2f", times[$0]))" }
        print("R1 播放回调 512 帧块（\(R1AllocCounter.isOptimized ? "release" : "debug")）：平均 \(String(format: "%.3f", mean)) ms，P99 \(String(format: "%.3f", p99)) ms，P99.9 \(String(format: "%.3f", p999)) ms，最坏 \(String(format: "%.3f", worst)) ms（\(worstBlocks.joined(separator: " "))；块时长 11.61 ms）")
        // 测试线程不是实时线程，机器忙的时候偶尔会被系统抢占，所以只断言 P99.9（最坏值只打印）
        if R1AllocCounter.isOptimized {
            XCTAssertLessThan(p999, 2, "release 下渲染回调耗时太长")
        }
    }
}
