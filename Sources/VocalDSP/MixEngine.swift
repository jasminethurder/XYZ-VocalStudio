import Foundation
import os

// 【A2 负责】完整混音引擎：人声通道 + 伴奏通道 + 母带。实时试听和离线导出都用它，保证听到的就是导出的。
//
// 线程模型：setSettings / setMakeupGainDb / setBypass / setMonitor 可在任意线程调用（内部用 OSAllocatedUnfairLock 存“待生效”值）；
// process 在音频线程调用，块开始时用 tryLock 取走待生效的设置（拿不到就沿用旧设置），整个 process 不分配内存、不阻塞。
//
// A/B 对比：bypass=true 时输出 = (人声原声×vocal.inputTrim + 伴奏×backing.inputTrim) × bypassGain，
// 仍经过限幅器；bypassGain 由调用方算好（让原声与处理后等响度）。
//
// 实现细节：
// - 设置带版本号留在锁里。音频线程在 tryLock 成功时、仍持有锁的情况下直接把新设置交给各处理器（只算系数、不分配），
//   自己不留设置的副本——所以 EQ 频段数组、频段名字符串的最后一次释放永远发生在调用 setSettings 的线程上
//   （以前先复制出锁再使用：界面线程恰好在这期间又 setSettings 时，旧数组会在音频线程上被释放）。
// - 换下来的频谱抽头也先存回锁里（retired），由下一次 setTaps 的调用线程释放。
// - A/B 切换、静音、bypassGain、makeup 都逐样本平滑（约 10–50 ms 交叉淡化），切换不爆音；
//   处理后的通道在 bypass 时也继续运行，切回来时混响尾巴是“活的”。
// - 所有平滑要么逐样本、要么按 16 样本小段，所以只要每次 process 的帧数是 16 的整数倍（最后一次除外），结果与块大小无关。
//   注意：轻声提升、颗粒的 16 样本小段从每次调用的开头算起，帧数不是 16 的倍数（如 471）时结果有约 −60 dB 的差别。
//   离线导出按 4096 帧、试听（PlaybackRenderContext）固定按 256 帧调用，两边逐样本一致（R1_PlaybackTests 验证）。
// - reset() 只是做个标记，在下一次 process 开始时（音频线程上）执行，避免与正在运行的音频线程冲突。

public final class MixEngine: @unchecked Sendable {
    public let sampleRate: Double
    public let maxBlockSize: Int

    private struct Pending: Sendable {
        var settings = MixSettings()
        var settingsVersion = 0
        var makeupDb: Double?
        var bypassOn: Bool?
        var bypassGainDb = 0.0
        var monitorVocalMuted: Bool?
        var monitorBackingMuted = false
        var vocalTap: SpectrumAnalyzer?
        var outputTap: SpectrumAnalyzer?
        var tapsVersion = 0
        var resetRequested = false
        // 音频线程换下来的旧抽头，等 setTaps 的调用线程来释放
        var retiredVocalTap: SpectrumAnalyzer?
        var retiredOutputTap: SpectrumAnalyzer?
    }

    private let pending = OSAllocatedUnfairLock(initialState: Pending())
    private let meterStore = OSAllocatedUnfairLock(initialState: MixMeters())

    // 音频线程独占的状态
    private let chain: VocalChainProcessor
    private let backing: BackingProcessor
    private let master: MasterProcessor
    private let loudness: RealtimeLoudness
    private var vocalTap: SpectrumAnalyzer?
    private var outputTap: SpectrumAnalyzer?
    private var appliedSettingsVersion = 0
    private var appliedTapsVersion = 0
    private var hasProcessed = false
    private var lastHadBacking = false

    private var bypassMix: A2Smooth        // 0 = 处理后，1 = 原声
    private var bypassGain: A2Smooth
    private var vocalMute: A2Smooth        // 1 = 听得到，0 = 静音
    private var backingMute: A2Smooth
    private var trimVocal: A2Smooth
    private var trimBacking: A2Smooth

    private let vIn: UnsafeMutablePointer<Float>
    private let bL: UnsafeMutablePointer<Float>
    private let bR: UnsafeMutablePointer<Float>
    private let rawL: UnsafeMutablePointer<Float>
    private let rawR: UnsafeMutablePointer<Float>
    private let mixL: UnsafeMutablePointer<Float>
    private let mixR: UnsafeMutablePointer<Float>
    private let zeros: UnsafeMutablePointer<Float>

    private var meterState = MixMeters()
    private var outPeakL: Float = -120
    private var outPeakR: Float = -120
    private let peakFall: Float

    public init(sampleRate: Double, maxBlockSize: Int = 4096) {
        let fs = (sampleRate.isFinite && sampleRate > 1000) ? sampleRate : 44100
        self.sampleRate = fs
        let mb = max(16, maxBlockSize)
        self.maxBlockSize = mb
        chain = VocalChainProcessor(sampleRate: fs, maxBlockSize: mb)
        backing = BackingProcessor(sampleRate: fs, maxBlockSize: mb)
        master = MasterProcessor(sampleRate: fs, maxBlockSize: mb)
        loudness = RealtimeLoudness(sampleRate: fs)
        func buffer() -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: mb)
            p.initialize(repeating: 0, count: mb)
            return p
        }
        vIn = buffer(); bL = buffer(); bR = buffer(); rawL = buffer(); rawR = buffer()
        mixL = buffer(); mixR = buffer(); zeros = buffer()
        let k30 = A2Smooth.coefficient(seconds: 0.03, sampleRate: fs)
        let k10 = A2Smooth.coefficient(seconds: 0.01, sampleRate: fs)
        bypassMix = A2Smooth(0, coeff: k30)
        bypassGain = A2Smooth(1, coeff: k30)
        vocalMute = A2Smooth(1, coeff: k10)
        backingMute = A2Smooth(1, coeff: k10)
        trimVocal = A2Smooth(1, coeff: A2Smooth.coefficient(seconds: 0.02, sampleRate: fs))
        trimBacking = A2Smooth(1, coeff: A2Smooth.coefficient(seconds: 0.02, sampleRate: fs))
        peakFall = Float(20.0 / fs)
    }

    deinit {
        vIn.deallocate(); bL.deallocate(); bR.deallocate(); rawL.deallocate(); rawR.deallocate()
        mixL.deallocate(); mixR.deallocate(); zeros.deallocate()
    }

    // MARK: 任意线程调用

    public func setSettings(_ s: MixSettings) {
        // 旧设置拿到锁外面再释放（缩短持锁时间，音频线程的 tryLock 更容易成功）
        let old = pending.withLock { p -> MixSettings in
            let o = p.settings
            p.settings = s
            p.settingsVersion &+= 1
            return o
        }
        _ = old
    }

    public func setMakeupGainDb(_ db: Double) {
        pending.withLock { $0.makeupDb = db }
    }

    public func setBypass(_ on: Bool, gainDb: Double) {
        pending.withLock { p in
            p.bypassOn = on
            p.bypassGainDb = gainDb
        }
    }

    /// 试听时的静音（不存进工程）
    public func setMonitor(vocalMuted: Bool, backingMuted: Bool) {
        pending.withLock { p in
            p.monitorVocalMuted = vocalMuted
            p.monitorBackingMuted = backingMuted
        }
    }

    /// 清空所有声音状态（混响尾巴、包络等）。在下一次 process 开始时生效。
    public func reset() {
        pending.withLock { $0.resetRequested = true }
    }

    /// 频谱分析抽头（在开始播放前设置）：vocal = 人声通道干声（EQ/颗粒之后、音量之前）；output = 最终输出（L+R 平均）
    public func setTaps(vocal: SpectrumAnalyzer?, output: SpectrumAnalyzer?) {
        // 顺便取走音频线程换下来的旧抽头，在这里（调用线程）释放
        let old = pending.withLockUnchecked { p -> [SpectrumAnalyzer?] in
            let o = [p.retiredVocalTap, p.retiredOutputTap, p.vocalTap, p.outputTap]
            p.retiredVocalTap = nil
            p.retiredOutputTap = nil
            p.vocalTap = vocal
            p.outputTap = output
            p.tapsVersion &+= 1
            return o
        }
        _ = old
    }

    /// 引擎总延迟（样本数），离线渲染时要裁掉开头这么多样本并多冲刷这么多尾巴
    public var latencyFrames: Int { master.latencyFrames }

    /// 最新表头快照（界面线程调用）
    public func meters() -> MixMeters {
        meterStore.withLock { $0 }
    }

    // MARK: 音频线程

    /// 块开始时应用待生效的设置（tryLock，拿不到就沿用旧设置）。
    /// 整个应用过程都在锁内完成：设置值始终由锁里的 Pending 持有，音频线程不保存任何带引用计数的副本，
    /// 因此不会在音频线程上释放数组/字符串/对象。各处理器的 update 只算系数，耗时几微秒。
    private func applyPending() {
        _ = pending.withLockIfAvailableUnchecked { (p: inout Pending) -> Bool in
            if p.resetRequested {
                p.resetRequested = false
                performReset()
            }
            let first = !hasProcessed
            if p.settingsVersion != appliedSettingsVersion {
                appliedSettingsVersion = p.settingsVersion
                chain.update(p.settings.vocal)
                backing.update(p.settings.backing)
                master.update(p.settings.master)
                trimVocal.target = dbToGain(a2Clamp(p.settings.vocal.inputTrimDb, -60, 40, 0))
                trimBacking.target = dbToGain(a2Clamp(p.settings.backing.inputTrimDb, -60, 40, 0))
                if first { trimVocal.snap(); trimBacking.snap() }
            }
            if let db = p.makeupDb {
                p.makeupDb = nil
                master.setMakeupGainDb(db)
            }
            if let on = p.bypassOn {
                p.bypassOn = nil
                bypassMix.target = on ? 1 : 0
                bypassGain.target = dbToGain(a2Clamp(p.bypassGainDb, -60, 40, 0))
                if first { bypassMix.snap(); bypassGain.snap() }
            }
            if let vm = p.monitorVocalMuted {
                p.monitorVocalMuted = nil
                vocalMute.target = vm ? 0 : 1
                backingMute.target = p.monitorBackingMuted ? 0 : 1
                if first { vocalMute.snap(); backingMute.snap() }
            }
            if p.tapsVersion != appliedTapsVersion {
                appliedTapsVersion = p.tapsVersion
                // 旧抽头交给锁保管（setTaps 时 retired 总是被清空，这里不会覆盖掉还没释放的对象）
                p.retiredVocalTap = vocalTap
                p.retiredOutputTap = outputTap
                vocalTap = p.vocalTap
                outputTap = p.outputTap
                chain.setSpectrumTap(p.vocalTap)
            }
            return true
        }
    }

    private func performReset() {
        chain.reset()
        backing.reset()
        master.reset()
        loudness.reset()
        bypassMix.snap(); bypassGain.snap(); vocalMute.snap(); backingMute.snap()
        trimVocal.snap(); trimBacking.snap()
        outPeakL = -120; outPeakR = -120
        meterState = MixMeters()
        hasProcessed = false
    }

    /// 实时安全。frameCount 可以大于 maxBlockSize（内部分块）。
    /// vocal: 单声道人声（已修音）；backingL/R 为 nil 表示没有伴奏。
    public func process(vocal: UnsafePointer<Float>, backingL: UnsafePointer<Float>?, backingR: UnsafePointer<Float>?,
                        outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>, frameCount: Int) {
        applyPending()
        guard frameCount > 0 else { return }
        var done = 0
        while done < frameCount {
            let n = min(maxBlockSize, frameCount - done)
            let bl = backingL.map { $0 + done }
            let br = (backingR ?? backingL).map { $0 + done }
            processBlock(vocal + done, bl, br, outL + done, outR + done, n)
            done += n
        }
        publishMeters()
    }

    private func processBlock(_ vocal: UnsafePointer<Float>, _ backingL: UnsafePointer<Float>?, _ backingR: UnsafePointer<Float>?,
                              _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>, _ n: Int) {
        hasProcessed = true
        // 先把输入复制到内部缓冲（输入输出指针即使重叠也安全）
        vIn.update(from: vocal, count: n)
        let hasBacking = backingL != nil
        if let l = backingL, let r = backingR {
            bL.update(from: l, count: n)
            bR.update(from: r, count: n)
        }
        let bypassActive = bypassMix.value != 0 || bypassMix.target != 0
        if bypassActive {
            // 原声路径需要未处理的伴奏
            if hasBacking {
                rawL.update(from: bL, count: n)
                rawR.update(from: bR, count: n)
            } else {
                rawL.update(repeating: 0, count: n)
                rawR.update(repeating: 0, count: n)
            }
        }

        // 处理后的路径
        chain.process(input: vIn, outL: mixL, outR: mixR, frameCount: n)
        if hasBacking {
            backing.process(left: bL, right: bR, activity: chain.activity, frameCount: n)
        }
        let pl = mixL, pr = mixR, vin = vIn
        let bl = hasBacking ? bL : zeros, br = hasBacking ? bR : zeros
        var mv = vocalMute, mb = backingMute
        for i in 0..<n {
            let gv = Float(mv.next()), gb = Float(mb.next())
            pl[i] = pl[i] * gv + bl[i] * gb
            pr[i] = pr[i] * gv + br[i] * gb
        }
        master.applyMakeup(left: pl, right: pr, frameCount: n)

        // A/B：与原声交叉淡化
        if bypassActive {
            mv = vocalMute; mb = backingMute
            var x = bypassMix, bg = bypassGain, tv = trimVocal, tb = trimBacking
            let rl = rawL, rr = rawR
            for i in 0..<n {
                let gv = Float(mv.next()), gb = Float(mb.next())
                let v = vin[i] * Float(tv.next()) * gv
                let tbk = Float(tb.next()) * gb
                let g = Float(bg.next())
                let a = Float(x.next())
                let ol = (v + rl[i] * tbk) * g
                let or = (v + rr[i] * tbk) * g
                pl[i] += (ol - pl[i]) * a
                pr[i] += (or - pr[i]) * a
            }
            bypassMix = x; bypassGain = bg; trimVocal = tv; trimBacking = tb
        } else {
            // 不在 A/B 时，原声路径的平滑器直接到位（保证与块大小无关）
            bypassGain.snap(); trimVocal.snap(); trimBacking.snap()
        }
        vocalMute = mv; backingMute = mb

        // 限幅 + 安全软削波
        master.applyLimiter(left: pl, right: pr, frameCount: n)

        outL.update(from: pl, count: n)
        outR.update(from: pr, count: n)

        // 输出抽头与表头
        if let tap = outputTap {
            let m = rawL   // 借用临时缓冲
            for i in 0..<n { m[i] = (pl[i] + pr[i]) * 0.5 }
            tap.push(UnsafePointer(m), count: n)
        }
        loudness.process(left: UnsafePointer(pl), right: UnsafePointer(pr), frameCount: n)
        var pkL: Float = 0, pkR: Float = 0
        for i in 0..<n {
            pkL = max(pkL, abs(pl[i]))
            pkR = max(pkR, abs(pr[i]))
        }
        let fall = peakFall * Float(n)
        outPeakL = max(pkL > 1e-6 ? 20 * log10f(pkL) : -120, max(-120, outPeakL - fall))
        outPeakR = max(pkR > 1e-6 ? 20 * log10f(pkR) : -120, max(-120, outPeakR - fall))
        lastHadBacking = hasBacking
    }

    private func publishMeters() {
        var m = meterState
        chain.readMeters(into: &m)
        if lastHadBacking { backing.readMeters(into: &m) } else { m.backingPeakDb = -120 }
        master.readMeters(into: &m)
        m.outputPeakLDb = outPeakL
        m.outputPeakRDb = outPeakR
        m.momentaryLUFS = loudness.momentaryLUFS
        m.shortTermLUFS = loudness.shortTermLUFS
        meterState = m
        let snapshot = m
        _ = meterStore.withLockIfAvailable { $0 = snapshot }
    }
}
