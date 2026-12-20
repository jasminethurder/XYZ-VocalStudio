import Foundation

// 【A2 负责】母带：响度补偿增益（makeupGainDb，由离线测量得出）→ 真峰值限幅器（Limiter）→ 最后安全软削波。
//
// makeup 增益逐样本一阶平滑（约 50 ms）；第一次处理之前（或 reset 之后）设置的值直接到位。
// 软削波只在 |x| > 0.999 时起作用：超出部分用 tanh 柔和地压到 1.0 以内，其余样本逐位不变。
// MixEngine 在 A/B 对比时需要“原声不加 makeup 但同样过限幅器”，所以把两步拆成 applyMakeup / applyLimiter 两个公开方法。

public final class MasterProcessor {
    private let fs: Double
    private let maxBlockSize: Int
    private let limiter: Limiter
    private var makeup: A2Smooth
    private var hasProcessed = false
    private var ceilingDb = -1.0
    private var limiterEnabled = true

    public init(sampleRate: Double, maxBlockSize: Int) {
        let fs = (sampleRate.isFinite && sampleRate > 1000) ? sampleRate : 44100
        self.fs = fs
        self.maxBlockSize = max(1, maxBlockSize)
        limiter = Limiter(sampleRate: fs, maxBlockSize: self.maxBlockSize)
        makeup = A2Smooth(1, coeff: A2Smooth.coefficient(seconds: 0.05, sampleRate: fs))
        limiter.update(ceilingDb: ceilingDb, enabled: limiterEnabled)
    }

    public var latencyFrames: Int { limiter.latencyFrames }

    public func update(_ s: MasterSettings) {
        ceilingDb = a2Clamp(s.ceilingDbTP, -20, 0, -1)
        limiterEnabled = s.limiterEnabled
        limiter.update(ceilingDb: ceilingDb, enabled: limiterEnabled)
    }

    /// 平滑变化，不爆音
    public func setMakeupGainDb(_ db: Double) {
        makeup.target = dbToGain(a2Clamp(db, -60, 40, 0))
        if !hasProcessed { makeup.snap() }
    }

    public func reset() {
        limiter.reset()
        makeup.snap()
        hasProcessed = false
    }

    public func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int) {
        applyMakeup(left: left, right: right, frameCount: frameCount)
        applyLimiter(left: left, right: right, frameCount: frameCount)
    }

    /// 只乘响度补偿增益（平滑）
    public func applyMakeup(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        hasProcessed = true
        var m = makeup
        if m.settled {
            let k = Float(m.value)
            if k != 1 {
                for i in 0..<frameCount { left[i] *= k; right[i] *= k }
            }
        } else {
            for i in 0..<frameCount {
                let k = Float(m.next())
                left[i] *= k
                right[i] *= k
            }
        }
        makeup = m
    }

    /// 限幅器 + 安全软削波（按 maxBlockSize 分段调用限幅器）
    public func applyLimiter(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        hasProcessed = true
        var done = 0
        while done < frameCount {
            let n = min(maxBlockSize, frameCount - done)
            limiter.process(left: left + done, right: right + done, frameCount: n)
            done += n
        }
        MasterProcessor.safetyClip(left, frameCount)
        MasterProcessor.safetyClip(right, frameCount)
    }

    /// |x| ≤ 0.999 原样；超出部分柔和压到 1.0 以内（连续、一阶导连续）；NaN/Inf → 0
    @inline(__always) static func safetyClip(_ x: UnsafeMutablePointer<Float>, _ n: Int) {
        let t: Float = 0.999
        let room: Float = 1 - t
        for i in 0..<n {
            let v = x[i]
            let a = abs(v)
            if !(a <= t) {          // 也接住 NaN
                if !v.isFinite {
                    x[i] = 0
                } else {
                    let y = t + room * tanhf((a - t) / room)
                    x[i] = v < 0 ? -y : y
                }
            }
        }
    }

    public func readMeters(into m: inout MixMeters) {
        m.limiterGRDb = limiter.gainReductionDb
    }
}
