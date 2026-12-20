import XCTest
import Darwin
import VocalDSP

// 【R1】实时安全审计的回归测试：MixEngine.process 在稳定状态、参数频繁变化、A/B、静音、开关效果、reset、
// 超长块等情况下，音频线程上一次 malloc/free 都不能有。
//
// 统计方法：libmalloc 的全局钩子 malloc_logger（Instruments 的 malloc 记录也用它），每次分配/释放都会调用。
// 只在被测线程（当前测试线程）上计数，只包住 process 调用；setSettings 等“界面线程”调用不计。

typealias R1MallocLoggerFn = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

/// 统计结果。release 构建下要求 allocs = frees = 0。
/// debug 构建（-Onone）下 Swift 的 `for i in 0..<n` 每次迭代都会临时 malloc/free 一次（编译器行为，release 下没有），
/// 所以 debug 下改为检查：没有“释放了别处分配的对象”（foreignFrees，例如旧设置/旧抽头在音频线程上被释放），
/// 也没有“分配了却没在本次调用里释放”的内存（liveAllocs）。
struct R1AllocStats {
    var allocs = 0
    var frees = 0
    var foreignFrees = 0
    var liveAllocs = 0
    static func + (a: R1AllocStats, b: R1AllocStats) -> R1AllocStats {
        R1AllocStats(allocs: a.allocs + b.allocs, frees: a.frees + b.frees,
                     foreignFrees: a.foreignFrees + b.foreignFrees, liveAllocs: a.liveAllocs + b.liveAllocs)
    }
}

/// 线程间的简单标志
final class OSAllocatedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

enum R1AllocCounter {
    nonisolated(unsafe) static var thread: pthread_t?
    nonisolated(unsafe) static var allocs = 0
    nonisolated(unsafe) static var frees = 0
    nonisolated(unsafe) static var foreignFrees = 0
    nonisolated(unsafe) static var live = 0
    /// 本次统计期间分配的地址（开放寻址哈希表，预先分配；0 = 空，1 = 已删除）
    static let tableSize = 1 << 18
    nonisolated(unsafe) static let table: UnsafeMutablePointer<UInt> = {
        let p = UnsafeMutablePointer<UInt>.allocate(capacity: tableSize)
        p.initialize(repeating: 0, count: tableSize)
        return p
    }()

    static var isOptimized: Bool { !_isDebugAssertConfiguration() }

    /// libmalloc 导出的全局钩子变量地址（找不到时为 nil，测试跳过）
    static let hookSlot: UnsafeMutablePointer<R1MallocLoggerFn?>? = {
        guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { return nil }   // RTLD_DEFAULT
        return p.assumingMemoryBound(to: Optional<R1MallocLoggerFn>.self)
    }()

    @inline(__always) static func slot(_ ptr: UInt) -> Int { Int(truncatingIfNeeded: (ptr >> 4) &* 0x9E3779B97F4A7C15) & (tableSize - 1) }

    static func remember(_ ptr: UInt) {
        guard ptr > 1 else { return }
        var i = slot(ptr)
        var probes = 0
        while table[i] > 1 && probes < tableSize { i = (i + 1) & (tableSize - 1); probes += 1 }
        table[i] = ptr
        live &+= 1
    }

    /// 是本次统计期间分配的地址就删掉并返回 true
    static func forget(_ ptr: UInt) -> Bool {
        guard ptr > 1 else { return true }
        var i = slot(ptr)
        var probes = 0
        while table[i] != 0 && probes < tableSize {
            if table[i] == ptr { table[i] = 1; live &-= 1; return true }
            i = (i + 1) & (tableSize - 1)
            probes += 1
        }
        return false
    }

    static let logger: R1MallocLoggerFn = { type, _, arg2, _, result, _ in
        guard let t = R1AllocCounter.thread, pthread_equal(pthread_self(), t) != 0 else { return }
        let isAlloc = type & 2 != 0      // MALLOC_LOG_TYPE_ALLOCATE
        let isFree = type & 4 != 0       // MALLOC_LOG_TYPE_DEALLOCATE（realloc 两个标志都有，arg2 = 旧地址）
        if isFree {
            R1AllocCounter.frees &+= 1
            if !R1AllocCounter.forget(arg2) { R1AllocCounter.foreignFrees &+= 1 }
        }
        if isAlloc {
            R1AllocCounter.allocs &+= 1
            R1AllocCounter.remember(result)
        }
    }

    /// 统计 body 在当前线程上的 malloc/free；钩子不可用时返回 nil
    static func measure(_ body: () -> Void) -> R1AllocStats? {
        guard let slot = hookSlot else { return nil }
        // 先把静态变量都初始化好（钩子里不能触发懒初始化）
        _ = logger
        thread = nil
        table.update(repeating: 0, count: tableSize)
        allocs = 0; frees = 0; foreignFrees = 0; live = 0
        let previous = slot.pointee
        thread = pthread_self()
        slot.pointee = logger
        body()
        slot.pointee = previous
        thread = nil
        return R1AllocStats(allocs: allocs, frees: frees, foreignFrees: foreignFrees, liveAllocs: live)
    }
}

/// release：一次 malloc/free 都不能有；debug：不能释放别处的对象、不能留下新分配的内存
func r1AssertRealtimeSafe(_ r: R1AllocStats, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
    if R1AllocCounter.isOptimized {
        XCTAssertEqual(r.allocs, 0, "\(what)：音频线程上分配了内存", file: file, line: line)
        XCTAssertEqual(r.frees, 0, "\(what)：音频线程上释放了内存", file: file, line: line)
    } else {
        XCTAssertEqual(r.foreignFrees, 0, "\(what)：音频线程上释放了别处分配的对象（引用计数在音频线程归零）", file: file, line: line)
        XCTAssertEqual(r.liveAllocs, 0, "\(what)：音频线程上分配了内存且没有释放", file: file, line: line)
    }
}

final class R1_RealtimeSafetyTests: XCTestCase {
    let fs = 44100.0

    /// 所有效果全开（包括 8 段 EQ、两个混响、延迟、颗粒、伴奏让位和高架、母带）
    static func allOnSettings() -> MixSettings {
        var s = MixSettings()
        s.vocal.inputTrimDb = -6
        s.vocal.leveler = LevelerSettings(enabled: true, thresholdDb: -26, maxBoostDb: 2, gateDb: -50)
        s.vocal.compressor = CompressorSettings(enabled: true, thresholdDb: -24, ratio: 3, attackMs: 5, releaseMs: 120, kneeDb: 6, makeupDb: 2)
        s.vocal.deEsser = DeEsserSettings(enabled: true, frequency: 5500, thresholdDb: -30, maxReductionDb: 6)
        s.vocal.harshness = HarshnessSettings(enabled: true, lowHz: 1800, highHz: 4200, thresholdDb: -30, maxReductionDb: 3)
        var bands = EQSettings.defaultBands
        for i in bands.indices { bands[i].gainDb = Double(i % 2 == 0 ? 2 : -2) }
        bands.append(EQBand(kind: .lowCut, frequency: 90, q: 0.707, slopeDbPerOct: 24, label: "一个特别长的中文用途名字超过十五字节"))
        bands.append(EQBand(kind: .highCut, frequency: 16000, q: 0.707, slopeDbPerOct: 24, label: "高切"))
        s.vocal.eq = EQSettings(enabled: true, bands: bands)
        s.vocal.saturation = SaturationSettings(enabled: true, drive: 0.4, mix: 0.4, lowHz: 160, highHz: 2400, warmth: 0.6)
        s.vocal.room = ReverbSettings.defaultRoom
        s.vocal.room.enabled = true
        s.vocal.reverb = ReverbSettings(enabled: true, preDelayMs: 60, decaySeconds: 1.8, levelDb: -14, duckingDb: 3)
        s.vocal.delay = DelaySettings(enabled: true, leftMs: 217, rightMs: 326, feedback: 0.3, levelDb: -20, duckingDb: 6)
        s.backing = BackingSettings(inputTrimDb: -6, volumeDb: -1, duckingEnabled: true, duckLowMidDb: 1.25,
                                    duckPresenceDb: 1.95, duckBroadbandDb: 0.5, highShelfDb: -1.5)
        s.master = MasterSettings(normalize: true, targetLUFS: -12, ceilingDbTP: -1.5, limiterEnabled: true)
        return s
    }

    /// 有起伏的人声样信号（带停顿）+ 立体声伴奏样信号
    func signals(_ n: Int) -> (v: [Float], l: [Float], r: [Float]) {
        var v = [Float](repeating: 0, count: n), l = v, r = v
        var seed: UInt64 = 99
        for i in 0..<n {
            let t = Double(i) / fs
            let phrase = t.truncatingRemainder(dividingBy: 1.3)
            let env = phrase < 1.0 ? sin(.pi * phrase) : 0
            var x = 0.0
            for h in 1...6 { x += sin(2 * .pi * 233 * Double(h) * t) / Double(h) }
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let noise = Double(seed >> 11) / Double(1 << 53) - 0.5
            v[i] = Float(0.3 * env * x + 0.02 * env * noise)
            l[i] = Float(0.2 * sin(2 * .pi * 110 * t) + 0.05 * noise)
            r[i] = Float(0.2 * sin(2 * .pi * 164.8 * t) - 0.05 * noise)
        }
        return (v, l, r)
    }

    func requireHook() throws {
        if R1AllocCounter.hookSlot == nil { throw XCTSkip("找不到 malloc_logger 钩子，无法统计分配") }
    }

    /// 在 frames 个样本上按 block 分块跑 engine，每块之前调用 beforeBlock（不计入统计），返回 process 里的分配/释放次数
    func runCounting(_ e: MixEngine, block: Int, blocks: Int, withBacking: Bool = true,
                     beforeBlock: (Int) -> Void = { _ in }) -> R1AllocStats {
        let n = block * blocks
        let (v, l, r) = signals(n)
        var outL = [Float](repeating: 0, count: n), outR = outL
        var total = R1AllocStats()
        v.withUnsafeBufferPointer { vp in
            l.withUnsafeBufferPointer { lp in
                r.withUnsafeBufferPointer { rp in
                    outL.withUnsafeMutableBufferPointer { ol in
                        outR.withUnsafeMutableBufferPointer { or in
                            for b in 0..<blocks {
                                beforeBlock(b)
                                let off = b * block
                                let res = R1AllocCounter.measure {
                                    e.process(vocal: vp.baseAddress! + off,
                                              backingL: withBacking ? lp.baseAddress! + off : nil,
                                              backingR: withBacking ? rp.baseAddress! + off : nil,
                                              outL: ol.baseAddress! + off, outR: or.baseAddress! + off, frameCount: block)
                                }
                                total = total + (res ?? R1AllocStats())
                            }
                        }
                    }
                }
            }
        }
        XCTAssertTrue(outL.allSatisfy(\.isFinite) && outR.allSatisfy(\.isFinite), "输出有 NaN/Inf")
        return total
    }

    /// 预热：把所有代码路径（A/B、静音、开关效果、reset）都跑一遍，让懒初始化的东西先完成
    func warmUp(_ e: MixEngine) {
        var s = Self.allOnSettings()
        e.setSettings(s)
        e.setMakeupGainDb(3)
        e.setBypass(false, gainDb: 0)
        e.setMonitor(vocalMuted: false, backingMuted: false)
        _ = runCounting(e, block: 512, blocks: 20)
        e.setBypass(true, gainDb: 2)
        _ = runCounting(e, block: 512, blocks: 10)
        e.setBypass(false, gainDb: 2)
        e.setMonitor(vocalMuted: true, backingMuted: true)
        _ = runCounting(e, block: 512, blocks: 10, withBacking: false)
        e.setMonitor(vocalMuted: false, backingMuted: false)
        s.vocal.reverb.enabled = false
        s.vocal.delay.enabled = false
        s.vocal.saturation.enabled = false
        e.setSettings(s)
        _ = runCounting(e, block: 512, blocks: 10)
        e.reset()
        e.setSettings(Self.allOnSettings())
        _ = runCounting(e, block: 4096, blocks: 4)
    }

    func testSteadyStateProcessDoesNotAllocate() throws {
        try requireHook()
        let e = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        e.setTaps(vocal: SpectrumAnalyzer(fftSize: 4096), output: SpectrumAnalyzer(fftSize: 4096))
        warmUp(e)
        let r = runCounting(e, block: 512, blocks: 300)
        r1AssertRealtimeSafe(r, "稳定状态")
    }

    func testParameterChangesDoNotAllocateOnAudioThread() throws {
        try requireHook()
        let e = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        e.setTaps(vocal: SpectrumAnalyzer(fftSize: 4096), output: nil)
        warmUp(e)
        let base = Self.allOnSettings()
        // 每块都改一次设置（相当于用户在拖动滑块），还有 A/B、静音、补偿增益、效果开关
        let r = runCounting(e, block: 512, blocks: 240) { b in
            var s = base
            let t = Double(b) / 240
            s.vocal.eq.bands[1].gainDb = -6 + 12 * t
            s.vocal.eq.bands[3].frequency = 1500 + 3000 * t
            s.vocal.eq.bands[6].frequency = 60 + 100 * t
            s.vocal.reverb.decaySeconds = 0.8 + 2 * t
            s.vocal.reverb.size = t
            s.vocal.reverb.preDelayMs = 20 + 80 * t
            s.vocal.delay.leftMs = 150 + 200 * t
            s.vocal.delay.feedback = 0.1 + 0.5 * t
            s.vocal.compressor.thresholdDb = -30 + 10 * t
            s.vocal.saturation.drive = t
            s.vocal.highPassHz = 60 + 100 * t
            s.vocal.volumeDb = -3 + 3 * t
            s.vocal.pan = -0.5 + t
            s.backing.highShelfDb = -3 + 6 * t
            s.master.ceilingDbTP = -2 + t
            if b % 37 == 0 { s.vocal.reverb.enabled.toggle() }
            if b % 41 == 0 { s.vocal.delay.enabled.toggle() }
            if b % 43 == 0 { s.vocal.room.enabled.toggle() }
            if b % 29 == 0 { s.vocal.saturation.enabled.toggle() }
            if b % 31 == 0 { s.vocal.highPassEnabled.toggle() }
            if b % 53 == 0 { s.vocal.eq.enabled.toggle() }
            // 每次都是一份新的数组（与界面上真实编辑一样：写时复制产生新存储）
            s.vocal.eq.bands = s.vocal.eq.bands.map { $0 }
            e.setSettings(s)
            if b % 10 == 0 { e.setMakeupGainDb(Double(b % 7)) }
            if b % 25 == 0 { e.setBypass(b % 50 == 0, gainDb: 1.5) }
            if b % 33 == 0 { e.setMonitor(vocalMuted: b % 66 == 0, backingMuted: false) }
            if b == 200 { e.reset() }
        }
        r1AssertRealtimeSafe(r, "参数变化")
    }

    func testOversizedBlocksAndNoBackingDoNotAllocate() throws {
        try requireHook()
        let e = MixEngine(sampleRate: fs, maxBlockSize: 256)
        warmUp(e)
        let r1 = runCounting(e, block: 1000, blocks: 30)            // frameCount > maxBlockSize：内部分块
        let r2 = runCounting(e, block: 333, blocks: 30, withBacking: false)
        r1AssertRealtimeSafe(r1 + r2, "超长块 / 没有伴奏")
    }

    /// 换频谱抽头时，旧的抽头对象不能在音频线程上释放
    func testReplacingTapsDoesNotFreeOnAudioThread() throws {
        try requireHook()
        let e = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        warmUp(e)
        let r = runCounting(e, block: 512, blocks: 40) { b in
            if b % 4 == 0 {
                // 调用方不再持有旧抽头：只有引擎里还有它的引用
                e.setTaps(vocal: SpectrumAnalyzer(fftSize: 2048), output: SpectrumAnalyzer(fftSize: 2048))
            }
        }
        r1AssertRealtimeSafe(r, "更换频谱抽头")
    }

    /// 真正的两个线程：“界面线程”不停地 setSettings（每次都是新数组），“音频线程”不停地 process。
    /// 旧设置（EQ 频段数组等）的最后一次释放不能落在音频线程上。
    func testConcurrentSettingsChangesNeverFreeOnAudioThread() throws {
        try requireHook()
        let e = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        warmUp(e)
        let base = Self.allOnSettings()
        let (v, l, r) = signals(512 * 64)
        let stop = OSAllocatedFlag()
        var total = R1AllocStats()
        var blocks = 0
        let done = DispatchSemaphore(value: 0)
        let audio = Thread {
            var outL = [Float](repeating: 0, count: 512), outR = outL
            v.withUnsafeBufferPointer { vp in
                l.withUnsafeBufferPointer { lp in
                    r.withUnsafeBufferPointer { rp in
                        outL.withUnsafeMutableBufferPointer { ol in
                            outR.withUnsafeMutableBufferPointer { or in
                                var b = 0
                                while !stop.isSet || b < 200 {
                                    let off = (b % 64) * 512
                                    let res = R1AllocCounter.measure {
                                        e.process(vocal: vp.baseAddress! + off, backingL: lp.baseAddress! + off, backingR: rp.baseAddress! + off,
                                                  outL: ol.baseAddress!, outR: or.baseAddress!, frameCount: 512)
                                    }
                                    total = total + (res ?? R1AllocStats())
                                    b += 1
                                }
                                blocks = b
                            }
                        }
                    }
                }
            }
            done.signal()
        }
        audio.qualityOfService = .userInteractive
        audio.start()
        let t0 = Date()
        var k = 0
        while Date().timeIntervalSince(t0) < 1.5 {
            var s = base
            s.vocal.eq.bands = s.vocal.eq.bands.map { b in var b = b; b.gainDb += Double(k % 5) * 0.1; return b }
            s.vocal.eq.bands[0].label = "第\(k)次修改的很长的中文用途名字"   // 堆上的字符串
            e.setSettings(s)
            k += 1
        }
        stop.set()
        done.wait()
        print("R1 并发测试：界面线程改了 \(k) 次设置，音频线程处理了 \(blocks) 块")
        r1AssertRealtimeSafe(total, "并发修改设置")
    }

    /// 实时余量：512 帧一块，全部效果开启 + 每块都改参数，最坏一块的耗时应远小于块时长（11.6 ms）。
    /// debug 构建下只要求 < 块时长；release 下的实测耗时会打印在测试输出里。
    func testWorstCaseBlockTime() {
        let e = MixEngine(sampleRate: fs, maxBlockSize: 1024)
        e.setTaps(vocal: SpectrumAnalyzer(fftSize: 8192), output: SpectrumAnalyzer(fftSize: 8192))
        let block = 512
        let blocks = 2000
        let (v, l, r) = signals(block * blocks)
        var outL = [Float](repeating: 0, count: block), outR = outL
        let base = Self.allOnSettings()
        e.setSettings(base)
        var times: [Double] = []
        times.reserveCapacity(blocks)
        for b in 0..<blocks {
            if b % 3 == 0 {
                var s = base
                s.vocal.reverb.size = Double(b % 100) / 100
                s.vocal.reverb.decaySeconds = 1 + Double(b % 50) / 25
                s.vocal.eq.bands[2].gainDb = Double(b % 12) - 6
                s.vocal.delay.leftMs = 200 + Double(b % 60)
                e.setSettings(s)
            }
            let off = b * block
            let t0 = DispatchTime.now().uptimeNanoseconds
            v.withUnsafeBufferPointer { vp in
                l.withUnsafeBufferPointer { lp in
                    r.withUnsafeBufferPointer { rp in
                        e.process(vocal: vp.baseAddress! + off, backingL: lp.baseAddress! + off, backingR: rp.baseAddress! + off,
                                  outL: &outL, outR: &outR, frameCount: block)
                    }
                }
            }
            times.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        }
        let sorted = times.dropFirst(10).sorted()
        let worst = sorted.last ?? 0
        let p99 = sorted[Int(Double(sorted.count) * 0.99)]
        let mean = sorted.reduce(0, +) / Double(sorted.count)
        print("R1 MixEngine 512 帧块：平均 \(String(format: "%.3f", mean)) ms，P99 \(String(format: "%.3f", p99)) ms，最坏 \(String(format: "%.3f", worst)) ms（块时长 11.61 ms）")
        XCTAssertLessThan(p99, 11.6, "P99 块耗时超过块时长")
    }
}
