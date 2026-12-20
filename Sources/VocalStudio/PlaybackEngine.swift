import Foundation
import AVFoundation
import os
import VocalCore
import VocalDSP

// 【D 负责】实时播放：AVAudioEngine + AVAudioSourceNode（立体声、工程采样率），渲染回调里从播放位置取
// 人声（修音后或原声，取决于 A/B）和伴奏，交给 MixEngine 处理。音频缓冲用不可变的引用对象整体替换（tryLock 取用），
// 旧缓冲只在主线程释放。播放位置用原子变量，主线程以 30 Hz 读取更新 TransportState。
//
// 线程约定：
// - PlaybackEngine 的所有方法都在主线程调用。
// - 音频线程只通过 OSAllocatedUnfairLock.withLockIfAvailableUnchecked（tryLock）读写共享状态，拿不到锁就沿用上一块的值，
//   绝不阻塞；音频线程上只碰裸指针和纯值，不做引用计数、不分配内存。
// - 样本内存（SampleStore）由主线程持有；替换后旧的要等音频线程确认已经换到新版本（ackVersion）才释放。

/// 一段连续的浮点样本，内存由本对象拥有。可以在后台线程创建；只在主线程释放。
final class SampleStore: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<Float>
    let count: Int

    init(_ samples: [Float]) {
        count = samples.count
        pointer = .allocate(capacity: max(1, samples.count))
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress, src.count > 0 { pointer.update(from: base, count: src.count) }
        }
    }

    deinit { pointer.deallocate() }
}

/// 音频线程看到的一组缓冲（纯值：裸指针 + 长度 + 版本号）
struct PlaybackTrackSet: @unchecked Sendable {
    var version = 0
    var frames = 0
    var original: UnsafePointer<Float>?
    var originalCount = 0
    var tuned: UnsafePointer<Float>?
    var tunedCount = 0
    var backingL: UnsafePointer<Float>?
    var backingLCount = 0
    var backingR: UnsafePointer<Float>?
    var backingRCount = 0
}

/// 主线程 → 音频线程
struct PlaybackControls: @unchecked Sendable {
    var playing = false
    var seekSeq = 0
    var seekTarget = 0
    var loopEnabled = false
    var loopStart = 0
    var loopEnd = 0
    var useOriginal = false
    var tracks = PlaybackTrackSet()
}

/// 音频线程 → 主线程
struct PlaybackStatus: Sendable {
    var position = 0
    var ackSeekSeq = 0
    var ackVersion = 0
    var finishedSeq = 0
    var idle = true
}

struct PlaybackShared: @unchecked Sendable {
    var controls = PlaybackControls()
    var status = PlaybackStatus()
}

/// 音频线程上的渲染状态。字段只在渲染回调里读写（引擎停止时主线程可以初始化）。
///
/// 【R1】声卡每次要的帧数不固定（工程 44.1 kHz、声卡 48 kHz 时系统会按 470/471 帧这样要），而 MixEngine 里
/// 轻声提升、颗粒按“从每次调用开头算起的 16 样本小段”工作，帧数不是 16 的倍数时结果会有约 −50~−60 dB 的差别。
/// 所以这里先按固定的 grid（256）帧调用 MixEngine 渲染到一个小缓冲，再按声卡要的帧数拷出去：
/// 不管声卡缓冲多大，试听都与离线导出（4096 一块）逐样本一致。代价是控制操作最多晚 256 帧（6 ms）生效。
final class PlaybackRenderContext: @unchecked Sendable {
    static let chunk = 1024
    static let grid = 256
    static let fadeFrames = 256

    private let shared: OSAllocatedUnfairLock<PlaybackShared>
    private let mix: MixEngine
    private let tailFrames: Int
    private let maxTailFrames: Int
    private let step: Float = 1 / Float(PlaybackRenderContext.fadeFrames)

    private var c = PlaybackControls()
    var pos = 0
    private var gain: Float = 0          // 输入淡入淡出（播放/暂停/跳转/循环时防爆音）
    private var abMix: Float = 0         // 0 = 修音后，1 = 原声（切换时交叉淡化）
    private var pendingJump = -1
    var lastSeekSeq = 0
    private var prevPlaying = false
    private var endLatched = false
    private var finishedSeq = 0
    private var tailRemaining = 0        // 停止后继续处理一会儿，让混响/延迟自然收尾
    private var tailElapsed = 0          // 停止后已经处理了多少帧尾巴
    private var prevTuned: UnsafePointer<Float>?   // 交叉淡化用的旧修音缓冲
    private var prevTunedCount = 0
    private var prevTunedVersion = 0
    private var xfadeRemaining = 0

    private let vBuf: UnsafeMutablePointer<Float>
    private let lBuf: UnsafeMutablePointer<Float>
    private let rBuf: UnsafeMutablePointer<Float>
    private let outBufL: UnsafeMutablePointer<Float>     // 已渲染、还没交给声卡的输出（grid 帧）
    private let outBufR: UnsafeMutablePointer<Float>
    private var outRead = PlaybackRenderContext.grid      // = grid 表示缓冲已空

    init(shared: OSAllocatedUnfairLock<PlaybackShared>, mix: MixEngine, sampleRate: Double, controls: PlaybackControls, position: Int) {
        self.shared = shared
        self.mix = mix
        self.tailFrames = Int(sampleRate * 4)
        self.maxTailFrames = Int(sampleRate * 30)
        self.c = controls
        self.pos = position
        self.lastSeekSeq = controls.seekSeq
        self.abMix = controls.useOriginal ? 1 : 0
        vBuf = .allocate(capacity: Self.chunk)
        lBuf = .allocate(capacity: Self.chunk)
        rBuf = .allocate(capacity: Self.chunk)
        outBufL = .allocate(capacity: Self.grid)
        outBufR = .allocate(capacity: Self.grid)
        outBufL.initialize(repeating: 0, count: Self.grid)
        outBufR.initialize(repeating: 0, count: Self.grid)
        vBuf.initialize(repeating: 0, count: Self.chunk)
        lBuf.initialize(repeating: 0, count: Self.chunk)
        rBuf.initialize(repeating: 0, count: Self.chunk)
    }

    deinit {
        vBuf.deallocate()
        lBuf.deallocate()
        rBuf.deallocate()
        outBufL.deallocate()
        outBufR.deallocate()
    }

    /// 实时回调（音频线程）
    func render(frameCount: Int, abl: UnsafeMutablePointer<AudioBufferList>) {
        let list = UnsafeMutableAudioBufferListPointer(abl)
        guard list.count >= 1, let outL = list[0].mData?.assumingMemoryBound(to: Float.self) else { return }
        let outR: UnsafeMutablePointer<Float>? = list.count >= 2 ? list[1].mData?.assumingMemoryBound(to: Float.self) : nil

        if let snap = shared.withLockIfAvailableUnchecked({ $0.controls }) { adopt(snap) }

        var done = 0
        while done < frameCount {
            if outRead >= Self.grid {
                renderGrid()
                outRead = 0
            }
            let m = min(Self.grid - outRead, frameCount - done)
            (outL + done).update(from: outBufL + outRead, count: m)
            if let outR { (outR + done).update(from: outBufR + outRead, count: m) }
            outRead += m
            done += m
        }

        // 修音缓冲交叉淡化期间还在读旧缓冲：只确认旧版本，主线程就不会释放它
        let ack = xfadeRemaining > 0 ? prevTunedVersion : c.tracks.version
        let st = PlaybackStatus(position: pos, ackSeekSeq: lastSeekSeq, ackVersion: ack,
                                finishedSeq: finishedSeq, idle: isIdle)
        _ = shared.withLockIfAvailableUnchecked { $0.status = st }
    }

    /// 按固定的 grid 帧渲染一块到 outBufL/outBufR
    private func renderGrid() {
        let m = Self.grid
        if fill(m) {
            let hasBacking = c.tracks.backingL != nil
            mix.process(vocal: vBuf, backingL: hasBacking ? UnsafePointer(lBuf) : nil, backingR: hasBacking ? UnsafePointer(rBuf) : nil,
                        outL: outBufL, outR: outBufR, frameCount: m)
            if inTail { extendTailIfAudible(outBufL, outBufR, m) }
        } else {
            outBufL.update(repeating: 0, count: m)
            outBufR.update(repeating: 0, count: m)
        }
    }

    /// 换上新的控制快照。修音后的人声换了缓冲时，从旧缓冲交叉淡化过去（播放中重算修音不爆音）
    private func adopt(_ snap: PlaybackControls) {
        let old = c.tracks
        let new = snap.tracks
        if new.version != old.version, old.tuned != nil, new.tuned != old.tuned, new.original == old.original {
            // 上一次淡化还没完时也一样：从“正要淡入的那个”重新开始，更旧的那个不再需要
            prevTuned = old.tuned
            prevTunedCount = old.tunedCount
            prevTunedVersion = old.version
            xfadeRemaining = Self.fadeFrames
        } else if new.original != old.original {
            // 整个工程换了（不应在运行中发生），不做淡化
            xfadeRemaining = 0
            prevTuned = nil
        }
        c = snap
    }

    /// 引擎停着的时候由主线程调用：直接对齐到最新控制状态（重启引擎前用，避免拿着已释放的旧指针）
    func resync(_ controls: PlaybackControls) {
        c = controls
        xfadeRemaining = 0
        prevTuned = nil
        prevTunedCount = 0
    }

    /// 停止后的尾巴：混响/延迟（尤其是反馈很大的延迟）4 秒后还听得见时继续处理，直到真的安静（最多 30 秒），
    /// 避免尾巴在还响着的时候被突然切成 0（咔哒一声）
    private func extendTailIfAudible(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ m: Int) {
        tailElapsed += m
        guard tailRemaining <= 0, tailElapsed < maxTailFrames else { return }
        var pk: Float = 0
        for i in 0..<m { pk = max(pk, max(abs(l[i]), abs(r[i]))) }
        if pk > 3e-5 { tailRemaining = m }      // 高于约 −90 dBFS：再处理一块
    }

    private var inTail = false
    private var audible: Bool { c.playing && !endLatched }
    private var isIdle: Bool { !audible && gain == 0 && pendingJump < 0 && tailRemaining <= 0 }

    /// 准备 m 帧输入（人声/伴奏），返回是否需要经过 MixEngine 处理
    private func fill(_ m: Int) -> Bool {
        let t = c.tracks
        let playing = c.playing
        if playing && !prevPlaying { endLatched = false }
        prevPlaying = playing

        if c.seekSeq != lastSeekSeq {
            lastSeekSeq = c.seekSeq
            endLatched = false
            let target = max(0, min(c.seekTarget, t.frames))
            if gain > 0 { pendingJump = target } else { pos = target; pendingJump = -1 }
        }

        if !audible && gain == 0 && pendingJump < 0 {
            // 停止状态：不需要交叉淡化；效果器尾巴处理完之前继续喂静音
            xfadeRemaining = 0
            prevTuned = nil
            guard tailRemaining > 0 else { inTail = false; return false }
            if !inTail { inTail = true; tailElapsed = 0 }
            vBuf.update(repeating: 0, count: m)
            lBuf.update(repeating: 0, count: m)
            rBuf.update(repeating: 0, count: m)
            tailRemaining -= m
            return true
        }
        inTail = false

        let fade = Self.fadeFrames
        let hasLoop = c.loopEnabled && c.loopEnd - c.loopStart > 4 * fade
        let abTarget: Float = c.useOriginal ? 1 : 0
        let frames = t.frames
        let endFadeStart = frames - MixRenderer.edgeFadeFrames
        let s = step

        for i in 0..<m {
            let target: Float = (playing && !endLatched && pendingJump < 0) ? 1 : 0
            if gain < target { gain = min(target, gain + s) } else if gain > target { gain = max(target, gain - s) }
            if gain == 0 && pendingJump >= 0 {
                pos = pendingJump
                pendingJump = -1
            }
            if abMix < abTarget { abMix = min(abTarget, abMix + s) } else if abMix > abTarget { abMix = max(abTarget, abMix - s) }

            var v: Float = 0, bl: Float = 0, br: Float = 0
            if gain > 0 {
                if pos < frames {
                    var tv: Float = (t.tuned != nil && pos < t.tunedCount) ? t.tuned![pos] : 0
                    if xfadeRemaining > 0 {
                        let u = Float(xfadeRemaining) * s       // 1 → 0
                        let a = u * u * (3 - 2 * u)             // 旧缓冲的权重（smoothstep：两端斜率为 0，没有拐点）
                        let pv: Float = (prevTuned != nil && pos < prevTunedCount) ? prevTuned![pos] : 0
                        tv = tv + (pv - tv) * a
                    }
                    let ov: Float = (t.original != nil && pos < t.originalCount) ? t.original![pos] : 0
                    // 结尾最后 256 个样本淡出（与导出相同，录音最后一个样本还有声音时不会“咔”一声；
                    // 开头的淡入由上面的 gain 从 0 开始爬升完成，与导出的淡入完全相同）
                    let g = pos >= endFadeStart ? gain * MixRenderer.edgeFadeGain(position: pos, total: frames) : gain
                    v = (tv + (ov - tv) * abMix) * g
                    if let p = t.backingL, pos < t.backingLCount { bl = p[pos] * g }
                    if let p = t.backingR, pos < t.backingRCount { br = p[pos] * g }
                    pos += 1
                }
                tailRemaining = tailFrames
            }
            if hasLoop && playing && pendingJump < 0 && pos >= c.loopEnd - fade && pos < c.loopEnd {
                pendingJump = c.loopStart
            }
            if playing && !endLatched && pos >= frames && pendingJump < 0 {
                endLatched = true
                finishedSeq &+= 1
            }
            if xfadeRemaining > 0 {
                xfadeRemaining -= 1
                if xfadeRemaining == 0 { prevTuned = nil }
            }
            vBuf[i] = v
            lBuf[i] = bl
            rBuf[i] = br
        }
        return true
    }
}

final class PlaybackEngine {
    /// 人声通道干声频谱（EQ 曲线背景用）、总输出频谱
    let vocalSpectrum = SpectrumAnalyzer(fftSize: 8192)
    let outputSpectrum = SpectrumAnalyzer(fftSize: 8192)

    private let shared = OSAllocatedUnfairLock(uncheckedState: PlaybackShared())
    private var controls = PlaybackControls()
    private(set) var sampleRate: Double = 44100
    private(set) var frameCount = 0

    private var mix: MixEngine?
    private var context: PlaybackRenderContext?
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var configObserver: NSObjectProtocol?
    private var housekeepingTimer: Timer?
    private var idleSince: Date?

    // 当前缓冲和等待释放的旧缓冲
    private var originalStore: SampleStore?
    private var tunedStore: SampleStore?
    private var backingLStore: SampleStore?
    private var backingRStore: SampleStore?
    private var retired: [(version: Int, stores: [SampleStore])] = []
    private var version = 0
    private var lastFinishedSeq = 0

    // 重建 MixEngine 时要恢复的设置
    private var lastSettings: MixSettings?
    private var lastMakeupDb: Double = 0
    private var lastBypass: (on: Bool, gainDb: Double) = (false, 0)
    private var lastMonitor: (vocal: Bool, backing: Bool) = (false, false)

    /// 测试用：打开后 play() 不启动 AVAudioEngine（不碰声卡），只建渲染上下文；
    /// 由测试调用 renderForTesting 像声卡一样拉取音频（与实时回调是同一段代码）
    var offlineForTesting = false
    private var testBufferList: UnsafeMutableAudioBufferListPointer?

    /// 测试用：拉取 frameCount 帧立体声输出（offlineForTesting 时有效；没有在播放的上下文时输出静音）
    func renderForTesting(frameCount: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        guard let context else {
            left.update(repeating: 0, count: frameCount)
            right.update(repeating: 0, count: frameCount)
            return
        }
        let list = testBufferList ?? AudioBufferList.allocate(maximumBuffers: 2)
        testBufferList = list
        let bytes = UInt32(frameCount * MemoryLayout<Float>.size)
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: UnsafeMutableRawPointer(left))
        list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: UnsafeMutableRawPointer(right))
        context.render(frameCount: frameCount, abl: list.unsafeMutablePointer)
    }

    /// 引擎输出音量（0...1），自检时设 0 静音播放
    var outputVolume: Float = 1 {
        didSet { engine?.mainMixerNode.outputVolume = outputVolume }
    }

    init() {}

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        housekeepingTimer?.invalidate()
        engine?.stop()
        testBufferList.map { free($0.unsafeMutablePointer) }
    }

    var isLoaded: Bool { frameCount > 0 && mix != nil }
    var duration: Double { sampleRate > 0 ? Double(frameCount) / sampleRate : 0 }
    var isPlaying: Bool { controls.playing }
    var isEngineRunning: Bool { engine?.isRunning ?? false }

    // MARK: 载入

    /// 载入一个工程的音频（original/tuned 单声道，等长；backing 立体声，可为 nil）
    func load(original: [Float], tuned: [Float], backing: AudioData?, sampleRate: Double) {
        load(original: SampleStore(original),
             tuned: SampleStore(tuned.isEmpty ? original : tuned),
             backingL: backing.flatMap { $0.channels.first }.map(SampleStore.init),
             backingR: backing.flatMap { $0.channels.count > 1 ? $0.channels[1] : $0.channels.first }.map(SampleStore.init),
             sampleRate: sampleRate)
    }

    func load(original: SampleStore, tuned: SampleStore, backingL: SampleStore?, backingR: SampleStore?, sampleRate: Double) {
        tearDownEngine()
        if mix == nil || abs((mix?.sampleRate ?? 0) - sampleRate) > 0.5 {
            let m = MixEngine(sampleRate: sampleRate, maxBlockSize: PlaybackRenderContext.chunk)
            m.setTaps(vocal: vocalSpectrum, output: outputSpectrum)
            if let s = lastSettings { m.setSettings(s) }
            m.setMakeupGainDb(lastMakeupDb)
            m.setBypass(lastBypass.on, gainDb: lastBypass.gainDb)
            m.setMonitor(vocalMuted: lastMonitor.vocal, backingMuted: lastMonitor.backing)
            mix = m
        } else {
            mix?.reset()
        }
        self.sampleRate = sampleRate
        originalStore = original
        tunedStore = tuned
        backingLStore = backingL
        backingRStore = backingR
        frameCount = max(original.count, tuned.count)
        retired.removeAll()
        vocalSpectrum.clear()
        outputSpectrum.clear()
        controls.playing = false
        controls.loopEnabled = false
        controls.seekSeq += 1
        controls.seekTarget = 0
        publishTracks()
        shared.withLockUnchecked { $0.status = PlaybackStatus(position: 0, ackSeekSeq: self.controls.seekSeq, ackVersion: self.version, finishedSeq: 0, idle: true) }
        lastFinishedSeq = 0
    }

    /// 替换修音后的人声（主线程调用；store 可以在后台建好）
    func replaceTuned(_ store: SampleStore) {
        guard isLoaded else { return }
        retireCurrent()
        tunedStore = store
        frameCount = max(originalStore?.count ?? 0, store.count)
        publishTracks()
        purgeRetired()
    }

    func replaceTuned(_ samples: [Float]) { replaceTuned(SampleStore(samples)) }

    /// 卸载（关闭工程）
    func unload() {
        tearDownEngine()
        originalStore = nil
        tunedStore = nil
        backingLStore = nil
        backingRStore = nil
        retired.removeAll()
        frameCount = 0
        controls = PlaybackControls()
        shared.withLockUnchecked { $0 = PlaybackShared() }
        vocalSpectrum.clear()
        outputSpectrum.clear()
    }

    private func retireCurrent() {
        let stores = [originalStore, tunedStore, backingLStore, backingRStore].compactMap { $0 }
        retired.append((version, stores))
    }

    private func publishTracks() {
        version += 1
        var t = PlaybackTrackSet()
        t.version = version
        t.frames = frameCount
        if let s = originalStore { t.original = UnsafePointer(s.pointer); t.originalCount = s.count }
        if let s = tunedStore { t.tuned = UnsafePointer(s.pointer); t.tunedCount = s.count }
        if let s = backingLStore { t.backingL = UnsafePointer(s.pointer); t.backingLCount = s.count }
        if let s = backingRStore { t.backingR = UnsafePointer(s.pointer); t.backingRCount = s.count }
        controls.tracks = t
        push()
    }

    /// 释放音频线程已经不再使用的旧缓冲
    private func purgeRetired() {
        guard !retired.isEmpty else { return }
        if !(engine?.isRunning ?? false) && !(offlineForTesting && context != nil) {
            retired.removeAll()
            return
        }
        let ack = shared.withLockUnchecked { $0.status.ackVersion }
        retired.removeAll { $0.version < ack }
    }

    private func push() {
        let c = controls
        shared.withLockUnchecked { $0.controls = c }
    }

    // MARK: 混音设置（转发给 MixEngine，线程安全）

    func setSettings(_ s: MixSettings) {
        lastSettings = s
        mix?.setSettings(s)
    }

    func setMakeupGainDb(_ db: Double) {
        lastMakeupDb = db
        mix?.setMakeupGainDb(db)
    }

    /// A/B：original = true 时播放原声人声，MixEngine 旁通全部效果，乘以等响度增益
    func setBypass(original: Bool, gainDb: Double) {
        lastBypass = (original, gainDb)
        mix?.setBypass(original, gainDb: gainDb)
        if controls.useOriginal != original {
            controls.useOriginal = original
            push()
        }
    }

    func setMonitor(vocalMuted: Bool, backingMuted: Bool) {
        lastMonitor = (vocalMuted, backingMuted)
        mix?.setMonitor(vocalMuted: vocalMuted, backingMuted: backingMuted)
    }

    var latencyFrames: Int { mix?.latencyFrames ?? 0 }

    // MARK: 走带

    /// 开始播放（第一次调用时才创建并启动 AVAudioEngine）
    func play() throws {
        guard isLoaded else { return }
        try startEngineIfNeeded()
        idleSince = nil
        controls.playing = true
        push()
    }

    func pause() {
        guard controls.playing else { return }
        controls.playing = false
        push()
    }

    func seek(toFrame frame: Int) {
        controls.seekSeq += 1
        controls.seekTarget = max(0, min(frame, frameCount))
        push()
    }

    func seek(toTime t: Double) { seek(toFrame: Self.clampedFrame(t * sampleRate, frameCount: frameCount)) }

    func setLoop(enabled: Bool, start: Double, end: Double) {
        let s = Self.clampedFrame(start * sampleRate, frameCount: frameCount, rounding: .down)
        let e = Self.clampedFrame(end * sampleRate, frameCount: frameCount, rounding: .down)
        guard controls.loopEnabled != enabled || controls.loopStart != s || controls.loopEnd != e else { return }
        controls.loopEnabled = enabled && e > s
        controls.loopStart = s
        controls.loopEnd = e
        push()
    }

    /// 秒 × 采样率 → 样本位置：先在 Double 里夹到 [0, frameCount] 再转 Int（NaN/∞/超大值直接转 Int 会崩溃；NaN 按 0）
    static func clampedFrame(_ x: Double, frameCount: Int,
                             rounding: FloatingPointRoundingRule = .toNearestOrAwayFromZero) -> Int {
        guard x.isFinite else { return x == .infinity ? max(0, frameCount) : 0 }
        let r = min(max(x.rounded(rounding), 0), Double(max(0, frameCount)))
        return Int(r)
    }

    /// 当前播放位置（样本）
    var currentFrame: Int {
        let st = shared.withLockUnchecked { $0.status }
        if context != nil && st.ackSeekSeq == controls.seekSeq { return st.position }
        return controls.seekTarget
    }

    var currentTime: Double { sampleRate > 0 ? Double(currentFrame) / sampleRate : 0 }

    /// 主线程定时调用：返回当前时间，以及从上次调用以来是否播放到了末尾
    func poll() -> (time: Double, reachedEnd: Bool) {
        let st = shared.withLockUnchecked { $0.status }
        let reached = st.finishedSeq != lastFinishedSeq
        lastFinishedSeq = st.finishedSeq
        purgeRetired()
        return (currentTime, reached)
    }

    // MARK: 自检用：截取引擎输出（源节点输出，未经主音量）

    private let captureLock = OSAllocatedUnfairLock(uncheckedState: [Float]())
    private var capturing = false

    func startCapture() {
        guard let sourceNode, !capturing else { return }
        capturing = true
        let lock = captureLock
        lock.withLockUnchecked { $0.removeAll() }
        sourceNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in
            guard let ch = buffer.floatChannelData?[0] else { return }
            let samples = Array(UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength)))
            lock.withLockUnchecked { $0.append(contentsOf: samples) }
        }
    }

    func stopCapture() -> [Float] {
        guard capturing else { return [] }
        capturing = false
        sourceNode?.removeTap(onBus: 0)
        return captureLock.withLockUnchecked { buf in
            let out = buf
            buf.removeAll()
            return out
        }
    }

    func meters() -> MixMeters {
        guard let mix, engine?.isRunning == true else { return MixMeters() }
        let idle = shared.withLockUnchecked { $0.status.idle }
        return idle ? MixMeters() : mix.meters()
    }

    // MARK: 引擎

    private func startEngineIfNeeded() throws {
        guard let mix else { return }
        if offlineForTesting {
            if context == nil {
                let ctx = PlaybackRenderContext(shared: shared, mix: mix, sampleRate: sampleRate, controls: controls, position: currentFrame)
                shared.withLockUnchecked { s in
                    s.status.ackSeekSeq = self.controls.seekSeq
                    s.status.position = ctx.pos
                }
                context = ctx
            }
            return
        }
        if engine == nil {
            let ctx = PlaybackRenderContext(shared: shared, mix: mix, sampleRate: sampleRate, controls: controls, position: currentFrame)
            shared.withLockUnchecked { s in
                s.status.ackSeekSeq = self.controls.seekSeq
                s.status.position = ctx.pos
            }
            guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
                throw PlaybackError.format
            }
            let node = AVAudioSourceNode(format: format) { _, _, frames, abl -> OSStatus in
                ctx.render(frameCount: Int(frames), abl: abl)
                return noErr
            }
            let e = AVAudioEngine()
            e.attach(node)
            e.connect(node, to: e.mainMixerNode, format: format)
            e.mainMixerNode.outputVolume = outputVolume
            configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleConfigurationChange() }
            }
            engine = e
            sourceNode = node
            context = ctx
        }
        guard let engine else { return }
        if !engine.isRunning {
            context?.resync(controls)
            engine.prepare()
            do {
                try engine.start()
            } catch {
                throw PlaybackError.startFailed(error.localizedDescription)
            }
        }
        startHousekeeping()
    }

    private func handleConfigurationChange() {
        // 输出设备变化（插拔耳机等）：引擎已被系统停止，重新连接并按需重启
        guard let engine, let sourceNode, let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else { return }
        engine.stop()
        engine.disconnectNodeOutput(sourceNode)
        engine.connect(sourceNode, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
        engine.mainMixerNode.outputVolume = outputVolume
        if controls.playing {
            context?.resync(controls)
            engine.prepare()
            try? engine.start()
        }
    }

    private func tearDownEngine() {
        if capturing { _ = stopCapture() }
        housekeepingTimer?.invalidate()
        housekeepingTimer = nil
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        if let engine {
            engine.stop()
            if let sourceNode { engine.detach(sourceNode) }
        }
        engine = nil
        sourceNode = nil
        context = nil
        idleSince = nil
        controls.playing = false
        push()
    }

    private func startHousekeeping() {
        guard housekeepingTimer == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.housekeeping() }
        }
        RunLoop.main.add(t, forMode: .common)
        housekeepingTimer = t
    }

    /// 定期释放旧缓冲；长时间不播放就暂停音频硬件（下次播放再启动）
    private func housekeeping() {
        purgeRetired()
        guard let engine, engine.isRunning else { return }
        let idle = shared.withLockUnchecked { $0.status.idle }
        if idle && !controls.playing {
            if idleSince == nil { idleSince = Date() }
            if let s = idleSince, Date().timeIntervalSince(s) > 20 {
                engine.pause()
                idleSince = nil
                vocalSpectrum.clear()
                outputSpectrum.clear()
                housekeepingTimer?.invalidate()
                housekeepingTimer = nil
                retired.removeAll()
            }
        } else {
            idleSince = nil
        }
    }
}

enum PlaybackError: LocalizedError {
    case format
    case startFailed(String)
    var errorDescription: String? {
        switch self {
        case .format: return "无法创建播放格式。"
        case .startFailed(let s): return "无法开始播放：没有可用的声音输出设备，或设备被占用。（\(s)）"
        }
    }
}
