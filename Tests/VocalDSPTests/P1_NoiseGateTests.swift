import XCTest
import VocalDSP

// 【P1】底噪压低（NoiseGate，向下扩展器）的单元测试：静态曲线、保持/释放/打开时间、回差、块大小无关、
// 参数快速变化无杂声、关闭时逐样本不变、音频线程零分配、表头。

final class P1_NoiseGateTests: XCTestCase {
    let fs = 44100.0

    // MARK: - 工具

    /// 按块处理（每块之前可以改参数）
    private func run(_ gate: NoiseGate, _ x: [Float], block: Int = 256, before: ((Int) -> Void)? = nil) -> [Float] {
        var y = x
        y.withUnsafeMutableBufferPointer { p in
            var off = 0
            while off < p.count {
                let n = min(block, p.count - off)
                before?(off)
                gate.process(p.baseAddress! + off, frameCount: n)
                off += n
            }
        }
        return y
    }

    private func gate(_ s: NoiseGateSettings) -> NoiseGate {
        let g = NoiseGate(sampleRate: fs)
        g.update(s)
        return g
    }

    private func rmsDb(_ x: ArraySlice<Float>) -> Double {
        var e = 0.0
        for v in x { e += Double(v) * Double(v) }
        return 10 * log10(max(e / Double(max(1, x.count)), 1e-30))
    }

    /// 稳定的正弦，RMS 为 levelDb（dBFS）
    private func tone(levelDb: Double, seconds: Double, freq: Double = 1000) -> [Float] {
        let a = pow(10, levelDb / 20) * 2.0.squareRoot()
        return (0..<Int(seconds * fs)).map { Float(a * sin(2 * .pi * freq * Double($0) / fs)) }
    }

    /// 每个样本的衰减（dB）：直流输入时 输出/输入 就是增益
    private func grDb(_ y: [Float], _ x: [Float], _ i: Int) -> Double {
        -20 * log10(Double(y[i]) / Double(x[i]))
    }

    // MARK: - 静态曲线

    /// 低于阈值 x dB → 衰减 min((ratio − 1)·x, range)；高于阈值一点都不动
    func testStaticCurve() {
        for (ratio, range) in [(2.0, 10.0), (3.0, 18.0), (4.0, 24.0)] {
            for below in [-6.0, -1.0, 2.0, 4.0, 6.0, 9.0, 15.0, 30.0] {
                let thr = -50.0
                let x = tone(levelDb: thr - below, seconds: 1.5)
                let g = gate(NoiseGateSettings(enabled: true, thresholdDb: thr, ratio: ratio, rangeDb: range,
                                               attackMs: 2, holdMs: 50, releaseMs: 100))
                let y = run(g, x)
                let tail = x.count - Int(0.5 * fs)..<x.count
                let measured = rmsDb(x[tail]) - rmsDb(y[tail])
                let expected = below <= 0 ? 0 : min((ratio - 1) * below, range)
                XCTAssertEqual(measured, expected, accuracy: 0.3, "比例 \(ratio)、最多 \(range) dB，低于阈值 \(below) dB")
                if below < 0 {
                    // 从静音（关着）开始，检测器要几毫秒才升上来；打开以后必须逐样本不变
                    let after = Int(0.1 * fs)
                    XCTAssertTrue(Array(y[after...]) == Array(x[after...]), "高于阈值时输出必须逐样本不变（比例 \(ratio)，高出 \(-below) dB）")
                }
            }
        }
    }

    // MARK: - 时间特性

    /// 电平掉下去：先保持 holdMs（一点不压），再按 releaseMs 压下去；重新唱起来时按 attackMs 很快打开
    func testHoldReleaseAndAttackTimes() {
        let thr = -50.0, range = 12.0, hold = 100.0, release = 200.0, attack = 2.0
        let loud: Float = 0.1                                  // −20 dBFS
        let quiet = Float(pow(10, (thr - 20) / 20))            // 阈值以下 20 dB → 目标衰减 = range
        let n1 = Int(0.5 * fs), n2 = Int(1.5 * fs), n3 = Int(0.3 * fs)
        let x = [Float](repeating: loud, count: n1) + [Float](repeating: quiet, count: n2) + [Float](repeating: loud, count: n3)
        let g = gate(NoiseGateSettings(enabled: true, thresholdDb: thr, ratio: 2, rangeDb: range,
                                       attackMs: attack, holdMs: hold, releaseMs: release))
        let y = run(g, x, block: 64)
        // 检测包络（5 ms RMS）从 −20 dBFS 掉到“阈值 − 回差”（−53 dBFS）大约要 5 ms × ln(10^3.3) ≈ 38 ms，之后再保持 100 ms
        let firstReduced = (n1..<(n1 + n2)).first { y[$0] != x[$0] } ?? -1
        let start = Double(firstReduced - n1) / fs * 1000
        print("[P1] 底噪压低：电平掉下去后 \(String(format: "%.1f", start)) ms 开始压（保持 \(hold) ms）")
        XCTAssertGreaterThanOrEqual(start, hold, "保持时间内不能压")
        XCTAssertLessThanOrEqual(start, hold + 60, "保持结束后要开始压")
        // 释放：开始压之后 release 毫秒时衰减 ≈ range·(1 − 1/e)，5 倍 release 时接近 range
        let atRel = grDb(y, x, firstReduced + Int(release / 1000 * fs))
        XCTAssertEqual(atRel, range * (1 - exp(-1)), accuracy: 0.4, "释放时间常数")
        let late = grDb(y, x, n1 + n2 - 1)
        XCTAssertEqual(late, range, accuracy: 0.15, "最后压到 range")
        // 打开：重新变响后 attack 毫秒内衰减降到 1/e 左右，5 倍 attack 内基本打开
        let open1 = grDb(y, x, n1 + n2 + Int(attack / 1000 * fs))
        XCTAssertEqual(open1, range * exp(-1), accuracy: 0.8, "打开时间常数")
        let open5 = grDb(y, x, n1 + n2 + Int(5 * attack / 1000 * fs))
        XCTAssertLessThan(open5, 0.15, "5 倍 attack 后基本打开")
        XCTAssertTrue(Array(y[(n1 + n2 + Int(0.05 * fs))...]) == Array(x[(n1 + n2 + Int(0.05 * fs))...]), "完全打开后逐样本不变")
    }

    /// 回差：打开以后，电平在阈值以下 3 dB 以内来回时不压（不会一开一关）；从静音开始（关着）时按阈值算
    func testHysteresisPreventsChatter() {
        let thr = -50.0
        let s = NoiseGateSettings(enabled: true, thresholdDb: thr, ratio: 3, rangeDb: 18, attackMs: 2, holdMs: 30, releaseMs: 100)
        // 先响一下把它打开，然后在阈值以下 1.5 dB 停留 1 秒
        let x = tone(levelDb: -30, seconds: 0.3) + tone(levelDb: thr - 1.5, seconds: 1.0)
        let y = run(gate(s), x)
        let tail = x.count - Int(0.5 * fs)..<x.count
        XCTAssertEqual(rmsDb(x[tail]) - rmsDb(y[tail]), 0, accuracy: 0.01, "在回差范围内保持打开")
        // 同样的电平，从关着的状态开始：按静态曲线压 (3 − 1) × 1.5 = 3 dB
        let x2 = tone(levelDb: thr - 1.5, seconds: 1.0)
        let y2 = run(gate(s), x2)
        let t2 = x2.count - Int(0.5 * fs)..<x2.count
        XCTAssertEqual(rmsDb(x2[t2]) - rmsDb(y2[t2]), 3, accuracy: 0.3)
        // 阈值附近抖动（±2 dB、每 30 ms 变一次）：打开后增益不来回跳
        var x3 = tone(levelDb: -30, seconds: 0.2)
        for k in 0..<40 { x3 += tone(levelDb: thr + (k % 2 == 0 ? 1 : -2), seconds: 0.03) }
        let y3 = run(gate(s), x3)
        var changed = 0
        for i in Int(0.2 * fs)..<x3.count where y3[i] != x3[i] { changed += 1 }
        XCTAssertEqual(changed, 0, "电平在阈值上下 2 dB 内抖动时不应该压")
    }

    // MARK: - 块大小无关

    func testBlockSizeIndependent() {
        // 有起伏、有停顿、有底噪的信号
        var x = [Float](repeating: 0, count: Int(3 * fs))
        var seed: UInt64 = 7
        for i in x.indices {
            let t = Double(i) / fs
            let ph = t.truncatingRemainder(dividingBy: 0.8)
            let env = ph < 0.5 ? sin(.pi * ph / 0.5) * 0.2 : 0
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let noise = (Double(seed >> 11) / Double(1 << 53) - 0.5) * 0.004     // 约 −60 dBFS 的残留
            x[i] = Float(env * sin(2 * .pi * 220 * t) + noise)
        }
        let s = NoiseGateSettings(enabled: true, thresholdDb: -50, ratio: 3, rangeDb: 20, attackMs: 2, holdMs: 80, releaseMs: 150)
        let ref = run(gate(s), x, block: 4096)
        XCTAssertFalse(ref == x, "确实压了")
        for b in [1, 7, 64, 256, 1000] {
            XCTAssertTrue(run(gate(s), x, block: b) == ref, "块大小 \(b) 与 4096 结果不同")
        }
        // 中途改参数（在 4096 的整数倍位置）也一样
        let s2 = NoiseGateSettings(enabled: true, thresholdDb: -40, ratio: 2, rangeDb: 10, attackMs: 5, holdMs: 20, releaseMs: 300)
        func withChange(_ block: Int) -> [Float] {
            let g = gate(s)
            return run(g, x, block: block) { off in if off == 4096 * 10 { g.update(s2) } }
        }
        let r2 = withChange(4096)
        for b in [64, 256, 512] { XCTAssertTrue(withChange(b) == r2, "改参数时块大小 \(b)") }
    }

    // MARK: - 参数快速变化

    func testParameterJumpsAreSmooth() {
        // −20 dBFS 的 200 Hz 正弦 + 6 kHz 一点点；阈值在 −10 和 −75 之间来回跳，最多压 24 dB、最快 0.5 ms 打开
        var x = tone(levelDb: -20, seconds: 4, freq: 200)
        let hi = tone(levelDb: -45, seconds: 4, freq: 6000)
        for i in x.indices { x[i] += hi[i] }
        let settings: [NoiseGateSettings] = [
            NoiseGateSettings(enabled: true, thresholdDb: -10, ratio: 4, rangeDb: 24, attackMs: 0.5, holdMs: 0, releaseMs: 20),
            NoiseGateSettings(enabled: true, thresholdDb: -75, ratio: 1, rangeDb: 0, attackMs: 20, holdMs: 300, releaseMs: 1000),
            NoiseGateSettings(enabled: false),
            NoiseGateSettings(enabled: true, thresholdDb: -10, ratio: 2, rangeDb: 24, attackMs: 0.5, holdMs: 0, releaseMs: 20),
            NoiseGateSettings(enabled: true, thresholdDb: -30, ratio: 4, rangeDb: 12, attackMs: 0.5, holdMs: 10, releaseMs: 20),
            NoiseGateSettings(enabled: true, thresholdDb: -75, ratio: 4, rangeDb: 24, attackMs: 0.5, holdMs: 0, releaseMs: 20),
            NoiseGateSettings(enabled: true, thresholdDb: -5, ratio: 4, rangeDb: 24, attackMs: 0.5, holdMs: 0, releaseMs: 20),
            NoiseGateSettings(enabled: false),
        ]
        let g = NoiseGate(sampleRate: fs)
        let half = Int(0.5 * fs)
        let y = run(g, x, block: 256) { off in g.update(settings[min(settings.count - 1, off / half)]) }
        XCTAssertTrue(y.allSatisfy(\.isFinite))
        XCTAssertFalse(y == x)
        let resid = hfPeak(y, from: 2000), refResid = hfPeak(x, from: 2000)
        print("[P1] 底噪压低参数跳变：12 kHz 以上残余 \(String(format: "%.1f", 20 * log10(Double(max(resid, 1e-9))))) dBFS（原信号 \(String(format: "%.1f", 20 * log10(Double(max(refResid, 1e-9))))) dBFS）")
        XCTAssertLessThan(20 * log10(Double(resid)), -40, "参数快速变化时出现了杂声")
    }

    /// 4 阶巴特沃斯 12 kHz 高通后的峰值
    private func hfPeak(_ x: [Float], from: Int) -> Float {
        let f1 = BiquadFilter(.highPass(frequency: 12000, q: 0.5411961, sampleRate: fs))
        let f2 = BiquadFilter(.highPass(frequency: 12000, q: 1.3065630, sampleRate: fs))
        var y = x
        y.withUnsafeMutableBufferPointer { p in
            f1.process(p.baseAddress!, frameCount: p.count)
            f2.process(p.baseAddress!, frameCount: p.count)
        }
        return y[from...].reduce(0) { max($0, abs($1)) }
    }

    // MARK: - 关闭时逐样本不变

    func testDisabledIsBitExact() {
        let x = tone(levelDb: -60, seconds: 1) + tone(levelDb: -20, seconds: 0.5) + [Float](repeating: 0, count: 4410)
        // 从来没开过
        XCTAssertTrue(run(gate(NoiseGateSettings(enabled: false, thresholdDb: -30, ratio: 4, rangeDb: 24)), x) == x)
        // 开着压下去，然后关掉：平滑回到 0 dB 之后完全旁路
        let g = gate(NoiseGateSettings(enabled: true, thresholdDb: -40, ratio: 4, rangeDb: 24, attackMs: 2, holdMs: 0, releaseMs: 20))
        let quiet = tone(levelDb: -60, seconds: 1)
        let y1 = run(g, quiet)
        XCTAssertGreaterThan(rmsDb(quiet[...]) - rmsDb(y1[...]), 15)
        g.update(NoiseGateSettings(enabled: false, thresholdDb: -40, ratio: 4, rangeDb: 24, attackMs: 2, holdMs: 0, releaseMs: 20))
        let y2 = run(g, quiet)
        XCTAssertFalse(Array(y2[0..<64]) == Array(quiet[0..<64]), "关掉时是平滑回去的，不是一下跳回")
        XCTAssertTrue(Array(y2[Int(0.1 * fs)...]) == Array(quiet[Int(0.1 * fs)...]), "回到 0 dB 后逐样本不变")
        XCTAssertEqual(g.gainReductionDb, 0)
        // 跳变不能太猛：关闭过程中相邻样本的增益变化很小
        var maxStep = 0.0
        for i in 1..<Int(0.05 * fs) where abs(quiet[i]) > 1e-4 && abs(quiet[i - 1]) > 1e-4 {
            let g0 = Double(y2[i - 1] / quiet[i - 1]), g1 = Double(y2[i] / quiet[i])
            maxStep = max(maxStep, abs(g1 - g0))
        }
        XCTAssertLessThan(maxStep, 0.05)
    }

    /// 人声通道：底噪压低关闭（默认）时与“开着但 range = 0”逐样本相同，说明关着时它不碰信号，链路其余部分不受影响
    func testChainUnchangedWhenGateDisabled() {
        let n = Int(2 * fs)
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / fs
            let env = t.truncatingRemainder(dividingBy: 1.0) < 0.6 ? 0.2 : 0.0005
            x[i] = Float(env * sin(2 * .pi * 233 * t))
        }
        func render(_ s: VocalChainSettings, block: Int) -> [Float] {
            let c = VocalChainProcessor(sampleRate: fs, maxBlockSize: 4096)
            c.update(s)
            var l = [Float](repeating: 0, count: n), r = l
            x.withUnsafeBufferPointer { xp in
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        var off = 0
                        while off < n {
                            let m = min(block, n - off)
                            c.process(input: xp.baseAddress! + off, outL: lp.baseAddress! + off, outR: rp.baseAddress! + off, frameCount: m)
                            off += m
                        }
                    }
                }
            }
            return l + r
        }
        var off = VocalChainSettings()
        off.leveler.enabled = true
        off.reverb.enabled = true
        XCTAssertFalse(off.noiseGate.enabled, "默认关闭")
        var zero = off
        zero.noiseGate = NoiseGateSettings(enabled: true, thresholdDb: -30, ratio: 4, rangeDb: 0)
        XCTAssertTrue(render(off, block: 256) == render(zero, block: 256), "关闭 = 开着但最多压 0 dB，逐样本相同")
        var on = off
        on.noiseGate = NoiseGateSettings(enabled: true, thresholdDb: -40, ratio: 3, rangeDb: 20)
        let a = render(on, block: 256)
        XCTAssertFalse(a == render(off, block: 256), "开了以后停顿处被压低")
        // 人声通道里也与块大小无关（链路里轻声提升按 16 样本、参数按 32 样本一步，所以块大小取 32 的倍数，同 A2）
        for bs in [64, 512, 4096] {
            XCTAssertTrue(render(on, block: bs) == a, "人声通道里块大小 \(bs) 与 256 结果不同")
        }
    }

    // MARK: - 零分配、非有限值、表头

    func testNoAllocationOnAudioThread() throws {
        if R1AllocCounter.hookSlot == nil { throw XCTSkip("找不到 malloc_logger 钩子，无法统计分配") }
        let g = NoiseGate(sampleRate: fs)
        var buf = tone(levelDb: -55, seconds: 0.2) + tone(levelDb: -20, seconds: 0.2)
        let settings = [NoiseGateSettings(enabled: true, thresholdDb: -50, ratio: 3, rangeDb: 20),
                        NoiseGateSettings(enabled: true, thresholdDb: -30, ratio: 2, rangeDb: 10, attackMs: 0.5, holdMs: 0, releaseMs: 20),
                        NoiseGateSettings(enabled: false)]
        g.update(settings[0])
        // 预热
        buf.withUnsafeMutableBufferPointer { g.process($0.baseAddress!, frameCount: 512) }
        var total = R1AllocStats()
        buf.withUnsafeMutableBufferPointer { p in
            var off = 0, k = 0
            while off + 256 <= p.count {
                g.update(settings[k % settings.count])   // 界面线程的事，不计
                let r = R1AllocCounter.measure { g.process(p.baseAddress! + off, frameCount: 256) }
                total = total + (r ?? R1AllocStats())
                off += 256; k += 1
            }
        }
        r1AssertRealtimeSafe(total, "底噪压低 process")

        // 整个引擎（全部效果 + 底噪压低）
        let e = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        var s = R1_RealtimeSafetyTests.allOnSettings()
        s.vocal.noiseGate = NoiseGateSettings(enabled: true, thresholdDb: -45, ratio: 3, rangeDb: 20)
        e.setSettings(s)
        e.setMakeupGainDb(2)
        let n = 512 * 40
        let v = tone(levelDb: -25, seconds: Double(n) / fs) .enumerated().map { i, x in (i / 4410) % 2 == 0 ? x : x * 0.001 }
        var l = [Float](repeating: 0, count: n), r = l
        var est = R1AllocStats()
        v.withUnsafeBufferPointer { vp in
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    for b in 0..<40 {
                        let off = b * 512
                        if b == 20 {
                            var s2 = s
                            s2.vocal.noiseGate.thresholdDb = -35
                            e.setSettings(s2)
                        }
                        let res = R1AllocCounter.measure {
                            e.process(vocal: vp.baseAddress! + off, backingL: nil, backingR: nil,
                                      outL: lp.baseAddress! + off, outR: rp.baseAddress! + off, frameCount: 512)
                        }
                        if b >= 2 { est = est + (res ?? R1AllocStats()) }
                    }
                }
            }
        }
        r1AssertRealtimeSafe(est, "MixEngine（开底噪压低）")
    }

    func testNonFiniteInputAndMeter() {
        let g = gate(NoiseGateSettings(enabled: true, thresholdDb: -50, ratio: 3, rangeDb: 20, attackMs: 2, holdMs: 20, releaseMs: 50))
        var x = tone(levelDb: -70, seconds: 0.5)
        _ = run(g, x)
        XCTAssertGreaterThan(g.gainReductionDb, 15, "表头显示正在压")
        x[100] = .nan
        x[200] = .infinity
        let y = run(g, x)
        for i in y.indices where i != 100 && i != 200 { XCTAssertTrue(y[i].isFinite, "第 \(i) 个样本") }
        let after = run(g, tone(levelDb: -20, seconds: 0.2))
        XCTAssertTrue(after.allSatisfy(\.isFinite))
        XCTAssertEqual(g.gainReductionDb, 0, accuracy: 20, "非有限值之后仍然正常工作")
        let open = run(g, tone(levelDb: -20, seconds: 0.2))
        XCTAssertEqual(g.gainReductionDb, 0, "唱起来时不压")
        XCTAssertTrue(open.allSatisfy(\.isFinite))

        // 人声通道的表头：停顿处显示衰减量
        let e = MixEngine(sampleRate: fs, maxBlockSize: 512)
        var s = MixSettings()
        s.vocal.noiseGate = NoiseGateSettings(enabled: true, thresholdDb: -45, ratio: 3, rangeDb: 18)
        s.master.normalize = false
        e.setSettings(s)
        let q = tone(levelDb: -70, seconds: 0.5)
        var l = [Float](repeating: 0, count: q.count), r = l
        q.withUnsafeBufferPointer { vp in
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    var off = 0
                    while off < q.count {
                        let m = min(512, q.count - off)
                        e.process(vocal: vp.baseAddress! + off, backingL: nil, backingR: nil,
                                  outL: lp.baseAddress! + off, outR: rp.baseAddress! + off, frameCount: m)
                        off += m
                    }
                }
            }
        }
        XCTAssertGreaterThan(e.meters().noiseGateGRDb, 10, "MixMeters.noiseGateGRDb 要填上")
    }
}
