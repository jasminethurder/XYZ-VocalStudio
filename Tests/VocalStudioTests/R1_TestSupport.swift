import Foundation
import XCTest
import Darwin
@testable import VocalStudio
import VocalCore
import VocalDSP

// 【R1】播放引擎测试用的小工具：分配统计（malloc_logger 钩子）、测试信号、离线驱动 PlaybackEngine。

typealias R1MallocLoggerFn = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

/// release：allocs = frees = 0；debug（-Onone 下 `for i in 0..<n` 每次迭代都会临时 malloc/free）：
/// foreignFrees（释放了别处分配的对象）= 0、liveAllocs（分配了却没释放）= 0
struct R1AllocStats {
    var allocs = 0, frees = 0, foreignFrees = 0, liveAllocs = 0
    static func + (a: R1AllocStats, b: R1AllocStats) -> R1AllocStats {
        R1AllocStats(allocs: a.allocs + b.allocs, frees: a.frees + b.frees,
                     foreignFrees: a.foreignFrees + b.foreignFrees, liveAllocs: a.liveAllocs + b.liveAllocs)
    }
}

enum R1AllocCounter {
    nonisolated(unsafe) static var thread: pthread_t?
    nonisolated(unsafe) static var allocs = 0
    nonisolated(unsafe) static var frees = 0
    nonisolated(unsafe) static var foreignFrees = 0
    nonisolated(unsafe) static var live = 0
    static let tableSize = 1 << 18
    nonisolated(unsafe) static let table: UnsafeMutablePointer<UInt> = {
        let p = UnsafeMutablePointer<UInt>.allocate(capacity: tableSize)
        p.initialize(repeating: 0, count: tableSize)
        return p
    }()
    static var isOptimized: Bool { !_isDebugAssertConfiguration() }
    static let hookSlot: UnsafeMutablePointer<R1MallocLoggerFn?>? = {
        guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { return nil }
        return p.assumingMemoryBound(to: Optional<R1MallocLoggerFn>.self)
    }()
    @inline(__always) static func slot(_ ptr: UInt) -> Int { Int(truncatingIfNeeded: (ptr >> 4) &* 0x9E3779B97F4A7C15) & (tableSize - 1) }
    static func remember(_ ptr: UInt) {
        guard ptr > 1 else { return }
        var i = slot(ptr), probes = 0
        while table[i] > 1 && probes < tableSize { i = (i + 1) & (tableSize - 1); probes += 1 }
        table[i] = ptr
        live &+= 1
    }
    static func forget(_ ptr: UInt) -> Bool {
        guard ptr > 1 else { return true }
        var i = slot(ptr), probes = 0
        while table[i] != 0 && probes < tableSize {
            if table[i] == ptr { table[i] = 1; live &-= 1; return true }
            i = (i + 1) & (tableSize - 1); probes += 1
        }
        return false
    }
    static let logger: R1MallocLoggerFn = { type, _, arg2, _, result, _ in
        guard let t = R1AllocCounter.thread, pthread_equal(pthread_self(), t) != 0 else { return }
        if type & 4 != 0 {
            R1AllocCounter.frees &+= 1
            if !R1AllocCounter.forget(arg2) { R1AllocCounter.foreignFrees &+= 1 }
        }
        if type & 2 != 0 {
            R1AllocCounter.allocs &+= 1
            R1AllocCounter.remember(result)
        }
    }
    static func measure(_ body: () -> Void) -> R1AllocStats? {
        guard let slot = hookSlot else { return nil }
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

func r1AssertRealtimeSafe(_ r: R1AllocStats, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
    if R1AllocCounter.isOptimized {
        XCTAssertEqual(r.allocs, 0, "\(what)：音频线程上分配了内存", file: file, line: line)
        XCTAssertEqual(r.frees, 0, "\(what)：音频线程上释放了内存", file: file, line: line)
    } else {
        XCTAssertEqual(r.foreignFrees, 0, "\(what)：音频线程上释放了别处分配的对象", file: file, line: line)
        XCTAssertEqual(r.liveAllocs, 0, "\(what)：音频线程上分配了内存且没有释放", file: file, line: line)
    }
}

enum R1Sig {
    static let sr = 44100.0

    /// 类人声：前面 lead 秒静音，之后是有起伏的谐波音（乐句之间有停顿）
    static func vocalLike(seconds: Double, lead: Double = 0.5, amp: Float = 0.12) -> [Float] {
        let n = Int(seconds * sr)
        var x = [Float](repeating: 0, count: n)
        for i in Int(lead * sr)..<n {
            let t = Double(i) / sr - lead
            let phrase = t.truncatingRemainder(dividingBy: 2.0)
            guard phrase < 1.6 else { continue }
            let env = sin(.pi * phrase / 1.6)
            let f0 = 220 * (1 + 0.01 * sin(2 * .pi * 5.5 * t))
            var v = 0.0
            for h in 1...8 { v += sin(2 * .pi * f0 * Double(h) * t) / Double(h) }
            x[i] = amp * Float(env * v * 0.5)
        }
        return x
    }

    static func backingLike(seconds: Double, lead: Double = 0.5, amp: Float = 0.06) -> AudioData {
        let n = Int(seconds * sr)
        var l = [Float](repeating: 0, count: n), r = l
        var seed: UInt64 = 7
        for i in Int(lead * sr)..<n {
            let t = Double(i) / sr
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let noise = Double(seed >> 11) / Double(1 << 53) - 0.5
            let chord = sin(2 * .pi * 110 * t) + 0.7 * sin(2 * .pi * 164.8 * t) + 0.5 * sin(2 * .pi * 277.2 * t)
            l[i] = amp * Float(chord * 0.5 + 0.2 * noise)
            r[i] = amp * Float(chord * 0.45 - 0.2 * noise)
        }
        return AudioData(channels: [l, r], sampleRate: sr)
    }

    static func sine(_ n: Int, _ f: Double, _ amp: Float, phase: Double = 0) -> [Float] {
        (0..<n).map { amp * Float(sin(2 * .pi * f * Double($0) / sr + phase)) }
    }

    /// 只留限幅器的“透明”设置（检查爆音时用纯音最敏感）
    static func transparentSettings() -> MixSettings {
        var s = MixSettings()
        s.vocal.highPassEnabled = false
        s.vocal.compressor.enabled = false
        s.vocal.deEsser.enabled = false
        s.vocal.eq.enabled = false
        s.vocal.reverb.enabled = false
        s.vocal.room.enabled = false
        s.vocal.delay.enabled = false
        s.backing.duckingEnabled = false
        s.master.normalize = false
        return s
    }
}

@MainActor
enum R1Play {
    /// 建一个不连声卡的播放引擎
    static func engine(vocal: [Float], tuned: [Float]? = nil, backing: AudioData?, settings: MixSettings,
                       makeupDb: Double = 0) -> PlaybackEngine {
        let e = PlaybackEngine()
        e.offlineForTesting = true
        e.load(original: vocal, tuned: tuned ?? vocal, backing: backing, sampleRate: R1Sig.sr)
        e.setSettings(settings)
        e.setMakeupGainDb(makeupDb)
        e.setMonitor(vocalMuted: false, backingMuted: false)
        e.setBypass(original: false, gainDb: 0)
        return e
    }

    /// 像声卡一样按 block 帧拉取 frames 帧；beforeBlock(块序号, 块起点帧) 在每块之前调用（模拟界面操作）
    static func pull(_ e: PlaybackEngine, frames: Int, block: Int = 512,
                     beforeBlock: (Int, Int) -> Void = { _, _ in }) -> (l: [Float], r: [Float]) {
        var l = [Float](repeating: 0, count: frames), r = l
        var done = 0, b = 0
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                while done < frames {
                    beforeBlock(b, done)
                    let m = min(block, frames - done)
                    e.renderForTesting(frameCount: m, left: lp.baseAddress! + done, right: rp.baseAddress! + done)
                    done += m
                    b += 1
                }
            }
        }
        return (l, r)
    }

    /// 二阶差分的最大值（检测爆音/跳变：纯音的二阶差分很小，任何台阶都会变成很大的尖峰）
    static func maxSecondDiff(_ x: [Float], from: Int = 0, to: Int? = nil) -> (value: Float, index: Int) {
        let end = min(to ?? x.count, x.count)
        var best: Float = 0, idx = -1
        guard end - from > 2 else { return (0, -1) }
        for i in (from + 2)..<end {
            let d = abs(x[i] - 2 * x[i - 1] + x[i - 2])
            if d > best { best = d; idx = i }
        }
        return (best, idx)
    }
}
