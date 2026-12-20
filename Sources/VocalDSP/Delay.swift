import Foundation

// 【A2 负责】立体声延迟：左右独立延迟时间（最大 2 s），反馈回路带高低切（每次回声都更“远”、更柔），输出 100% 湿声。
//
// 每个声道：写入 = 低切(高切(输入 + feedback × 回声))；回声 = 延迟线读出。所以第一次回声就已经过滤，之后越来越暗、越来越薄。
// 延迟时间变化时用两个读头交叉淡化（约 40 ms），不会出现拉链噪声或音高滑动；feedback 每样本平滑，上限 0.85。
// 滤波器截止频率在固定的 32 样本控制网格上平滑更新（与外部块大小无关）。实时安全：缓冲区 init 时按 2 s 预分配。

public final class StereoDelay {
    private static let tick = 32
    private static let maxDelaySeconds = 2.0
    private static let maxFeedback = 0.85

    private let fs: Double
    private let maxBlockSize: Int
    private let buf: UnsafeMutablePointer<Float>       // 2 × bufLen
    private let bufLen: Int
    private let mask: Int
    private var w = 0

    /// 单个声道的读头状态
    private struct Head {
        var cur = 1          // 当前延迟（样本）
        var next = 1         // 交叉淡化目标
        var target = 1
        var fading = false
        var fadePos = 0
    }
    private var headL = Head()
    private var headR = Head()
    private let fadeLen: Int
    private let invFadeLen: Float

    private var lowL = A2Biquad(), highL = A2Biquad()
    private var lowR = A2Biquad(), highR = A2Biquad()
    private var tLowLog = log(400.0), tHighLog = log(5000.0)
    private var sLowLog = log(400.0), sHighLog = log(5000.0)
    private var appliedLow = -1.0, appliedHigh = -1.0
    private var fb: A2Smooth
    private let kFilter: Double

    private var tickPos = 0
    private var needsSnap = true

    public init(sampleRate: Double, maxBlockSize: Int) {
        let fs = (sampleRate.isFinite && sampleRate > 1000) ? sampleRate : 44100
        self.fs = fs
        self.maxBlockSize = max(1, maxBlockSize)
        bufLen = a2NextPow2(Int(ceil(StereoDelay.maxDelaySeconds * fs)) + 8)
        mask = bufLen - 1
        buf = .allocate(capacity: bufLen * 2)
        buf.initialize(repeating: 0, count: bufLen * 2)
        fadeLen = max(16, Int(0.04 * fs))
        invFadeLen = 1 / Float(fadeLen)
        fb = A2Smooth(0.25, coeff: A2Smooth.coefficient(seconds: 0.02, sampleRate: fs))
        kFilter = A2Smooth.coefficient(seconds: 0.03, sampleRate: fs, step: StereoDelay.tick)
        update(DelaySettings())
    }

    deinit { buf.deallocate() }

    public func update(_ s: DelaySettings) {
        let maxD = Double(bufLen - 4)
        headL.target = Int(min(max((a2Clamp(s.leftMs, 1, 2000, 220) * fs / 1000).rounded(), 1), maxD))
        headR.target = Int(min(max((a2Clamp(s.rightMs, 1, 2000, 330) * fs / 1000).rounded(), 1), maxD))
        fb.target = a2Clamp(s.feedback, 0, StereoDelay.maxFeedback, 0.25)
        let nyq = fs * 0.45
        let low = a2Clamp(s.lowCutHz, 20, 5000, 400)
        let high = a2Clamp(s.highCutHz, 500, 20000, 5000)
        tLowLog = log(min(low, nyq * 0.5))
        tHighLog = log(min(max(high, low * 1.2), nyq))
    }

    public func reset() {
        buf.update(repeating: 0, count: bufLen * 2)
        lowL.reset(); highL.reset(); lowR.reset(); highR.reset()
        w = 0
        tickPos = 0
        needsSnap = true
    }

    public func process(input: UnsafePointer<Float>, outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>, frameCount: Int) {
        var done = 0
        let tick = StereoDelay.tick
        while done < frameCount {
            if tickPos == 0 { controlTick() }
            let n = min(frameCount - done, tick - tickPos)
            render(input + done, outL + done, outR + done, n)
            tickPos = (tickPos + n) & (tick - 1)
            done += n
        }
    }

    private func controlTick() {
        if needsSnap {
            sLowLog = tLowLog
            sHighLog = tHighLog
            fb.snap()
            headL.cur = headL.target; headL.fading = false
            headR.cur = headR.target; headR.fading = false
            needsSnap = false
        } else {
            let dl = tLowLog - sLowLog
            sLowLog = abs(dl) < 1e-4 ? tLowLog : sLowLog + dl * kFilter
            let dh = tHighLog - sHighLog
            sHighLog = abs(dh) < 1e-4 ? tHighLog : sHighLog + dh * kFilter
        }
        if sLowLog != appliedLow {
            let f = exp(sLowLog)
            lowL.setHighPass(f, q: 0.7071, fs: fs)
            lowR.setHighPass(f, q: 0.7071, fs: fs)
            appliedLow = sLowLog
        }
        if sHighLog != appliedHigh {
            let f = exp(sHighLog)
            highL.setLowPass(f, q: 0.7071, fs: fs)
            highR.setLowPass(f, q: 0.7071, fs: fs)
            appliedHigh = sHighLog
        }
    }

    /// 读一个声道的回声（交叉淡化中则混合两个读头）
    @inline(__always) private static func readHead(_ h: inout Head, _ base: UnsafeMutablePointer<Float>, _ mask: Int, _ w: Int,
                                                   _ fadeLen: Int, _ invFade: Float) -> Float {
        if h.fading {
            let a = base[(w &- h.cur) & mask]
            let b = base[(w &- h.next) & mask]
            let t = Float(h.fadePos) * invFade
            h.fadePos += 1
            if h.fadePos >= fadeLen {
                h.cur = h.next
                h.fading = false
            }
            return a + (b - a) * t
        }
        let y = base[(w &- h.cur) & mask]
        if h.target != h.cur {
            h.next = h.target
            h.fadePos = 1
            h.fading = true
        }
        return y
    }

    private func render(_ input: UnsafePointer<Float>, _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>, _ count: Int) {
        let bL = buf, bR = buf + bufLen, mask = self.mask
        var w = self.w
        var hL = headL, hR = headR
        var lowL = self.lowL, highL = self.highL, lowR = self.lowR, highR = self.highR
        var fb = self.fb
        let fadeLen = self.fadeLen, invFade = self.invFadeLen
        for k in 0..<count {
            let x = input[k]
            let g = Float(fb.next())
            let yl = StereoDelay.readHead(&hL, bL, mask, w, fadeLen, invFade)
            let yr = StereoDelay.readHead(&hR, bR, mask, w, fadeLen, invFade)
            var sl = Double(x + g * yl)
            sl = lowL.process(sl)
            sl = highL.process(sl)
            var sr = Double(x + g * yr)
            sr = lowR.process(sr)
            sr = highR.process(sr)
            bL[w] = Float(sl)
            bR[w] = Float(sr)
            outL[k] = yl
            outR[k] = yr
            w = (w &+ 1) & mask
        }
        self.w = w
        headL = hL; headR = hR
        self.lowL = lowL; self.highL = highL; self.lowR = lowR; self.highR = highR
        self.fb = fb
    }
}
