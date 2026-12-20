import Foundation
import Accelerate

// 【A1 负责】立体声联动的前瞻限幅器（lookahead ≈ 1.5 ms），按 4 倍过采样估计真峰值，保证输出真峰值 ≤ ceiling。
// latencyFrames = 前瞻样本数。离线渲染时由调用者补偿延迟。
//
// 算法：
// 1. 每个样本用与 LoudnessMeter.truePeakDb 相同的 4 倍多相插值估计真峰值（左右取大，并覆盖前后相邻的样本间隔）；
// 2. 需要的增益 r = ceiling / 峰值（≤1）；
// 3. 在 “攻击窗 W + 保持 H” 内取滑动最小值，再做长度 W 的移动平均：增益在峰值到达前线性降到位，
//    并在峰值前后各保持约 H/2 个样本不变（插值核附近增益平坦，真峰值估计不受增益变化影响）；
// 4. 增益回升走指数释放（releaseMs）；音频走延迟线（latencyFrames）。
// enabled = false 时增益（平滑地）回到 1，之后只延迟、不改变信号。

public final class Limiter {
    private let fs: Double
    private let maxBlockSize: Int
    private let chunk = 256
    private let D = A1TruePeakFIR.delay              // 插值滤波器延迟（12）
    private let T = A1TruePeakFIR.tapsPerPhase       // 每相点数（24）
    private let hold = 12
    private let window: Int                          // 攻击（移动平均）长度 W
    private let minWindow: Int                       // 滑动最小值窗口 W + H
    private let latency: Int
    private let invWindow: Double

    private let phaseCoefs: UnsafeMutablePointer<Float>   // 3 × T
    private let histL: UnsafeMutablePointer<Float>        // T − 1 + chunk
    private let histR: UnsafeMutablePointer<Float>
    private let phaseBuf: UnsafeMutablePointer<Float>     // chunk
    private let peakBuf: UnsafeMutablePointer<Float>      // chunk
    private let delayL: UnsafeMutablePointer<Float>       // latency
    private let delayR: UnsafeMutablePointer<Float>
    private var delayPos = 0

    // 滑动最小值（单调队列，环形）
    private let dqVal: UnsafeMutablePointer<Float>
    private let dqIdx: UnsafeMutablePointer<Int>
    private let dqCap: Int
    private var dqHead = 0
    private var dqCount = 0
    private var sampleIndex = 0

    // 移动平均
    private let maRing: UnsafeMutablePointer<Float>
    private var maPos = 0
    private var maSum = 0.0

    private var gain: Float = 1
    private var prevPeak: Float = 0
    private var ceilingLin: Float = 0.8854   // −1 dB 再留 0.05 dB 余量
    private var releaseCoef: Float = 0.9997
    private var enabled = true

    public init(sampleRate: Double, maxBlockSize: Int) {
        fs = BiquadCoefficients.safeRate(sampleRate)
        self.maxBlockSize = max(1, maxBlockSize)
        let minLatency = A1TruePeakFIR.delay + 6 + 8 - 1
        latency = max(Int((0.0015 * fs).rounded()), minLatency)
        window = latency - A1TruePeakFIR.delay - 6 + 1
        minWindow = window + 12
        invWindow = 1 / Double(window)

        let T = A1TruePeakFIR.tapsPerPhase
        phaseCoefs = .allocate(capacity: 3 * T)
        for k in 0..<3 {
            for j in 0..<T { phaseCoefs[k * T + j] = A1TruePeakFIR.phases[k][j] }
        }
        histL = .allocate(capacity: T - 1 + chunk)
        histL.initialize(repeating: 0, count: T - 1 + chunk)
        histR = .allocate(capacity: T - 1 + chunk)
        histR.initialize(repeating: 0, count: T - 1 + chunk)
        phaseBuf = .allocate(capacity: chunk)
        phaseBuf.initialize(repeating: 0, count: chunk)
        peakBuf = .allocate(capacity: chunk)
        peakBuf.initialize(repeating: 0, count: chunk)
        delayL = .allocate(capacity: latency)
        delayL.initialize(repeating: 0, count: latency)
        delayR = .allocate(capacity: latency)
        delayR.initialize(repeating: 0, count: latency)
        dqCap = minWindow + 2
        dqVal = .allocate(capacity: dqCap)
        dqVal.initialize(repeating: 1, count: dqCap)
        dqIdx = .allocate(capacity: dqCap)
        dqIdx.initialize(repeating: 0, count: dqCap)
        maRing = .allocate(capacity: window)
        maRing.initialize(repeating: 1, count: window)
        maSum = Double(window)
        update(ceilingDb: -1, releaseMs: 80, enabled: true)
    }

    deinit {
        phaseCoefs.deallocate()
        histL.deallocate()
        histR.deallocate()
        phaseBuf.deallocate()
        peakBuf.deallocate()
        delayL.deallocate()
        delayR.deallocate()
        dqVal.deallocate()
        dqIdx.deallocate()
        maRing.deallocate()
    }

    /// 总延迟（样本数）≈ 1.5 ms
    public var latencyFrames: Int { latency }

    public func update(ceilingDb: Double, releaseMs: Double = 80, enabled: Bool = true) {
        let c = ceilingDb.isFinite ? min(max(ceilingDb, -40), 6) : -1
        ceilingLin = Float(dbToGain(c - 0.05))
        let r = releaseMs.isFinite ? min(max(releaseMs, 1), 5000) : 80
        releaseCoef = Float(exp(-1 / (r * 0.001 * fs)))
        self.enabled = enabled
    }

    public func reset() {
        histL.update(repeating: 0, count: T - 1 + chunk)
        histR.update(repeating: 0, count: T - 1 + chunk)
        delayL.update(repeating: 0, count: latency)
        delayR.update(repeating: 0, count: latency)
        delayPos = 0
        dqHead = 0
        dqCount = 0
        sampleIndex = 0
        maRing.update(repeating: 1, count: window)
        maPos = 0
        maSum = Double(window)
        gain = 1
        prevPeak = 0
        gainReductionDb = 0
    }

    public func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        let T = self.T
        let lat = latency
        let mw = minWindow
        let W = window
        let cap = dqCap
        let invW = invWindow
        let ceil = ceilingLin
        let relC = releaseCoef
        let en = enabled
        var g = gain
        var minGain: Float = 1
        var prev = prevPeak
        var idx = sampleIndex
        var head = dqHead, count = dqCount
        var mPos = maPos
        var mSum = maSum
        var dPos = delayPos

        var offset = 0
        while offset < frameCount {
            let n = min(chunk, frameCount - offset)
            let l = left + offset
            let r = right + offset
            let vn = vDSP_Length(n)

            // 1. 真峰值估计（与响度表同一插值滤波器）
            (histL + (T - 1)).update(from: l, count: n)
            (histR + (T - 1)).update(from: r, count: n)
            // 非有限值（上游出错）当作静音，不让它把检测器和增益拖到 0
            let tl = histL + (T - 1), tr = histR + (T - 1)
            for j in 0..<n {
                if !tl[j].isFinite { tl[j] = 0 }
                if !tr[j].isFinite { tr[j] = 0 }
            }
            // 相位 0 = 延迟 D 的原样本
            vDSP_vabs(histL + (T - 1 - D), 1, peakBuf, 1, vn)
            vDSP_vmaxmg(histR + (T - 1 - D), 1, peakBuf, 1, peakBuf, 1, vn)
            for k in 0..<3 {
                let f = phaseCoefs + k * T + (T - 1)
                vDSP_conv(histL, 1, f, -1, phaseBuf, 1, vn, vDSP_Length(T))
                vDSP_vmaxmg(phaseBuf, 1, peakBuf, 1, peakBuf, 1, vn)
                vDSP_conv(histR, 1, f, -1, phaseBuf, 1, vn, vDSP_Length(T))
                vDSP_vmaxmg(phaseBuf, 1, peakBuf, 1, peakBuf, 1, vn)
            }
            memmove(histL, histL + n, (T - 1) * MemoryLayout<Float>.stride)
            memmove(histR, histR + n, (T - 1) * MemoryLayout<Float>.stride)

            // 2. 逐样本增益
            for i in 0..<n {
                let pr = peakBuf[i]
                let p = pr > prev ? pr : prev
                prev = pr
                var need: Float = 1
                if en && p > ceil { need = ceil / p }

                // 滑动最小值（单调队列）
                while count > 0 {
                    let back = (head + count - 1) % cap
                    if dqVal[back] >= need { count -= 1 } else { break }
                }
                let slot = (head + count) % cap
                dqVal[slot] = need
                dqIdx[slot] = idx
                count += 1
                while dqIdx[head] <= idx - mw {
                    head = (head + 1) % cap
                    count -= 1
                }
                let m = dqVal[head]

                // 移动平均（线性斜坡）
                mSum += Double(m - maRing[mPos])
                maRing[mPos] = m
                mPos += 1
                if mPos == W { mPos = 0 }
                let gma = Float(mSum * invW)

                // 释放（只往上慢慢回，永远不超过移动平均值）
                if gma < g {
                    g = gma
                } else {
                    g = gma + (g - gma) * relC
                }
                if g < minGain { minGain = g }

                // 延迟线
                let dl = delayL[dPos]
                let dr = delayR[dPos]
                let xl = l[i], xr = r[i]
                delayL[dPos] = xl.isFinite ? xl : 0     // 母带最后一道：非有限值一律变成静音
                delayR[dPos] = xr.isFinite ? xr : 0
                dPos += 1
                if dPos == lat { dPos = 0 }
                l[i] = dl * g
                r[i] = dr * g
                idx += 1
            }
            offset += n
        }
        // 偶尔重算移动平均的和，消除累积误差
        if idx & 0xFFFF < frameCount {
            var s = 0.0
            for j in 0..<W { s += Double(maRing[j]) }
            mSum = s
        }
        if !g.isFinite { g = 1 }
        gain = g
        prevPeak = prev.isFinite ? prev : 0
        sampleIndex = idx
        dqHead = head
        dqCount = count
        maPos = mPos
        maSum = mSum
        delayPos = dPos
        gainReductionDb = -gainToDbF(max(minGain, 1e-6))
    }

    public private(set) var gainReductionDb: Float = 0
}
