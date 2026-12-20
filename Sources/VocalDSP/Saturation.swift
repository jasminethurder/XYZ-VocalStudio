import Foundation
import Accelerate

// 【A1 负责】颗粒感/温暖饱和：取 lowHz...highHz 频段，4 倍过采样做柔和非线性（warmth 控制奇/偶次谐波比例），
// 降采样后只把“新产生的谐波差值”按 mix 加回干声：out = x + mix·(sat(band) − band)。drive=0 或 mix=0 时完全透明。
//
// 实现：
// 1. b = LP(highHz)(HP(lowHz)(x))（二阶巴特沃斯各一级）
// 2. 非线性 shape(u) = [tanh(k·u + β) − tanh β] / (k·sech²β)，小信号增益正好为 1；
//    k = 1 + drive×8，β = warmth×0.7（β=0 对称，只有奇次谐波；β 越大偶次谐波越多、越“暖”）。
// 3. 把 sat(b) − b 拆成两部分：
//    a) 基波压缩部分 (G(A) − 1)·b：G(A) 是该非线性对幅度 A 的正弦的“描述函数”增益（基波增益），A 为频段的峰值包络。
//       这部分在原采样率上直接计算，零延迟，与干声严格对齐（不会梳状滤波，也不会在频段边缘把声音抬高）。
//    b) 新谐波 shape(u) − G·u：在 4 倍过采样域计算（多相 FIR，224 点 Kaiser 加窗 sinc，阻带约 -89 dB，
//       原型转为最小相位，低频群延迟约 2.4 个原采样点），降采样后经 20 Hz 高通去掉不对称失真带来的直流。
//    小信号时 G → 1，两部分都趋于 0；线性部分在过采样域里完全抵消，干声不需要补延迟。
// 4. out = x + mix·(a + b)。drive 很小时（< 0.05）按比例渐入；drive=0、mix=0 或关闭时输出与输入逐样本相同。
// 实时安全：所有缓冲区在 init 里分配，内部按 256 个样本一段处理。

public final class Saturator {
    private let fs: Double
    private let maxBlockSize: Int
    private let chunk = 256
    private let taps = A1Oversampler4x.tapsPerPhase        // 每相 56 点
    private let length = A1Oversampler4x.length            // 原型 224 点
    private static let dfPoints = 12                        // 描述函数积分：1/4 周期内的采样点数

    private let upPhases: UnsafeMutablePointer<Float>      // 4 × taps，已乘 4（补偿插零）
    private let downRev: UnsafeMutablePointer<Float>       // length，倒序（vDSP_desamp 做相关）
    private let upHist: UnsafeMutablePointer<Float>        // taps − 1 + chunk
    private let downHist: UnsafeMutablePointer<Float>      // length − 4 + 4·chunk
    private let phaseBuf: UnsafeMutablePointer<Float>      // chunk
    private let bandBuf: UnsafeMutablePointer<Float>       // chunk：原采样率的 b
    private let gainBuf: UnsafeMutablePointer<Float>       // chunk：每样本的描述函数增益 G
    private let overBuf: UnsafeMutablePointer<Float>       // 4·chunk：过采样后的 u
    private let workBuf: UnsafeMutablePointer<Float>       // 4·chunk
    private let gOverBuf: UnsafeMutablePointer<Float>      // 4·chunk
    private let diffBuf: UnsafeMutablePointer<Float>       // chunk：降采样后的新谐波
    private let dfSin: UnsafeMutablePointer<Float>         // dfPoints 个 sin θ

    private var hp = A1RampBiquad()
    private var lp = A1RampBiquad()
    private var dcBlock: A1RampBiquad
    private let rampSteps: Int
    private let envRelease: Float
    private var needsSnap = true

    private var kTarget: Float = 1
    private var betaTarget: Float = 0
    private var amountTarget: Float = 0
    private var k: Float = 1
    private var beta: Float = 0
    private var amount: Float = 0
    private var env: Float = 0
    private var lastG: Float = 1
    private var active = false
    private var needsClear = true

    public init(sampleRate: Double, maxBlockSize: Int) {
        fs = BiquadCoefficients.safeRate(sampleRate)
        self.maxBlockSize = max(1, maxBlockSize)
        rampSteps = A1Ramp.steps(sampleRate: fs)
        envRelease = Float(1 - a1SmoothCoef(ms: 30, sampleRate: fs, steps: Double(A1Ramp.subBlock)))
        let h = A1Oversampler4x.prototype
        let T = A1Oversampler4x.tapsPerPhase
        let L = A1Oversampler4x.length
        upPhases = .allocate(capacity: 4 * T)
        for p in 0..<4 {
            for j in 0..<T {
                upPhases[p * T + j] = Float(4 * h[4 * j + p])
            }
        }
        downRev = .allocate(capacity: L)
        for i in 0..<L { downRev[i] = Float(h[L - 1 - i]) }
        func zeros(_ n: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }
        upHist = zeros(T - 1 + chunk)
        downHist = zeros(L - 4 + 4 * chunk)
        phaseBuf = zeros(chunk)
        bandBuf = zeros(chunk)
        gainBuf = zeros(chunk)
        overBuf = zeros(4 * chunk)
        workBuf = zeros(4 * chunk)
        gOverBuf = zeros(4 * chunk)
        diffBuf = zeros(chunk)
        let m = Saturator.dfPoints
        dfSin = zeros(m)
        for i in 0..<m {
            dfSin[i] = Float(sin(Double.pi / 2 * (Double(i) + 0.5) / Double(m)))
        }
        dcBlock = A1RampBiquad(.highPass(frequency: 20, q: 0.7071067811865476, sampleRate: fs))
    }

    deinit {
        upPhases.deallocate()
        downRev.deallocate()
        upHist.deallocate()
        downHist.deallocate()
        phaseBuf.deallocate()
        bandBuf.deallocate()
        gainBuf.deallocate()
        overBuf.deallocate()
        workBuf.deallocate()
        gOverBuf.deallocate()
        diffBuf.deallocate()
        dfSin.deallocate()
    }

    public func update(_ s: SaturationSettings) {
        let drive = s.drive.isFinite ? min(max(s.drive, 0), 1) : 0
        let mix = s.mix.isFinite ? min(max(s.mix, 0), 1) : 0
        let warmth = s.warmth.isFinite ? min(max(s.warmth, 0), 1) : 0
        let lo = s.lowHz.isFinite ? min(max(s.lowHz, 20), 0.4 * fs) : 150
        var hi = s.highHz.isFinite ? min(max(s.highHz, 40), 0.45 * fs) : 2500
        if hi < lo * 1.2 { hi = min(lo * 1.2, 0.49 * fs) }

        kTarget = Float(1 + drive * 8)
        betaTarget = Float(warmth * 0.7)
        amountTarget = (s.enabled && drive > 0 && mix > 0) ? Float(mix * min(1, drive / 0.05)) : 0

        let hpC = BiquadCoefficients.highPass(frequency: lo, q: 0.7071067811865476, sampleRate: fs)
        let lpC = BiquadCoefficients.lowPass(frequency: hi, q: 0.7071067811865476, sampleRate: fs)
        let snap = needsSnap || !active
        hp.setTarget(hpC, rampSteps: rampSteps, snap: snap)
        lp.setTarget(lpC, rampSteps: rampSteps, snap: snap)
        if snap {
            k = kTarget
            beta = betaTarget
        }
        if needsSnap {
            amount = amountTarget
            needsSnap = false
        }
        if amountTarget > 0 && !active {
            active = true
            needsClear = true
        }
    }

    public func reset() {
        hp.snapToTarget()
        lp.snapToTarget()
        k = kTarget
        beta = betaTarget
        amount = amountTarget
        active = amountTarget > 0
        needsClear = true
        needsSnap = true
    }

    private func clearState() {
        hp.clearState()
        lp.clearState()
        dcBlock.clearState()
        upHist.update(repeating: 0, count: taps - 1 + chunk)
        downHist.update(repeating: 0, count: length - 4 + 4 * chunk)
        env = 0
        lastG = 1
    }

    /// 描述函数：幅度 A 的正弦经过 shape 后基波的增益（A → 0 时为 1）
    @inline(__always) private func describingGain(_ A: Float, k: Float, beta: Float, norm: Float) -> Float {
        if A < 1e-7 { return 1 }
        let m = Saturator.dfPoints
        var acc: Float = 0
        let kA = k * A
        for i in 0..<m {
            let p = dfSin[i]
            let v = kA * p
            acc += (tanhf(beta + v) + tanhf(v - beta)) * p
        }
        // g = (1/(πA))∫ s(A sinθ) sinθ dθ，用 4m 点中点公式并利用对称性
        let g = acc * norm / (Float(m) * A)
        return g.isFinite ? min(max(g, 0), 1.5) : 1
    }

    public func process(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0, active else { return }
        if needsClear {
            clearState()
            needsClear = false
        }
        let T = taps
        let L = length
        let sub = A1Ramp.subBlock
        let rel = envRelease
        var offset = 0
        while offset < frameCount {
            let n = min(chunk, frameCount - offset)
            let x = buffer + offset
            let n4 = 4 * n

            // 本段参数（一阶平滑，段内线性过渡）
            let blockK = Float(a1SmoothCoef(ms: 20, sampleRate: fs, steps: Double(n)))
            let k0 = k
            let k1 = k + (kTarget - k) * blockK
            let b = beta
            let tb = tanhf(b)
            let sech2 = max(1 - tb * tb, 1e-6)
            let kMid = 0.5 * (k0 + k1)
            let normMid = 1 / (kMid * sech2)

            // 1. 取频段（写进上采样历史缓冲尾部），同时算峰值包络与描述函数增益
            let band = upHist + (T - 1)
            var e = env
            var gPrev = lastG
            var i = 0
            while i < n {
                let m = min(sub, n - i)
                hp.advance()
                lp.advance()
                var pk: Float = 0
                for j in i..<(i + m) {
                    var v = Float(lp.tick(hp.tick(Double(x[j]))))
                    if !v.isFinite {
                        // 输入里有 NaN/Inf：谐波通路按静音处理并清空滤波器，坏值只影响那几个样本本身
                        v = 0
                        hp.clearState()
                        lp.clearState()
                    }
                    band[j] = v
                    let a = abs(v)
                    if a > pk { pk = a }
                }
                e = max(pk, e * rel)
                let gNew = describingGain(e, k: kMid, beta: b, norm: normMid)
                let step = (gNew - gPrev) / Float(m)
                for j in 0..<m { gainBuf[i + j] = gPrev + step * Float(j + 1) }
                gPrev = gNew
                i += m
            }
            env = e.isFinite ? e : 0
            lastG = gPrev
            bandBuf.update(from: band, count: n)

            // 2. 4 倍上采样（多相）
            var one: Float = 1
            for p in 0..<4 {
                vDSP_conv(upHist, 1, upPhases + p * T + (T - 1), -1, phaseBuf, 1, vDSP_Length(n), vDSP_Length(T))
                vDSP_vsmul(phaseBuf, 1, &one, overBuf + p, 4, vDSP_Length(n))
                vDSP_vsmul(gainBuf, 1, &one, gOverBuf + p, 4, vDSP_Length(n))
            }
            memmove(upHist, upHist + n, (T - 1) * MemoryLayout<Float>.stride)

            // 3. 新谐波：shape(u) − G·u
            var kStart = k0
            var kStep = (k1 - k0) / Float(n4)
            vDSP_vrampmul(overBuf, 1, &kStart, &kStep, workBuf, 1, vDSP_Length(n4))
            var bb = b
            vDSP_vsadd(workBuf, 1, &bb, workBuf, 1, vDSP_Length(n4))
            var cnt = Int32(n4)
            vvtanhf(workBuf, workBuf, &cnt)
            var negTb = -tb
            vDSP_vsadd(workBuf, 1, &negTb, workBuf, 1, vDSP_Length(n4))
            let norm0 = 1 / (k0 * sech2)
            let norm1 = 1 / (k1 * sech2)
            var nStart = norm0
            var nStep = (norm1 - norm0) / Float(n4)
            vDSP_vrampmul(workBuf, 1, &nStart, &nStep, workBuf, 1, vDSP_Length(n4))
            vDSP_vmul(gOverBuf, 1, overBuf, 1, gOverBuf, 1, vDSP_Length(n4))
            // 写入降采样历史缓冲尾部：shape − G·u
            vDSP_vsub(gOverBuf, 1, workBuf, 1, downHist + (L - 4), 1, vDSP_Length(n4))
            k = k1
            beta += (betaTarget - beta) * blockK

            // 4. 降采样
            vDSP_desamp(downHist, 4, downRev, diffBuf, vDSP_Length(n), vDSP_Length(L))
            memmove(downHist, downHist + n4, (L - 4) * MemoryLayout<Float>.stride)

            // 5. 新谐波去直流 + 零延迟的基波压缩部分，按 mix 加回
            let a0 = amount
            let a1 = amount + (amountTarget - amount) * blockK
            let aStep = (a1 - a0) / Float(n)
            for j in 0..<n {
                let h = Float(dcBlock.tick(Double(diffBuf[j])))
                let c = (gainBuf[j] - 1) * bandBuf[j]
                x[j] += (a0 + aStep * Float(j + 1)) * (h + c)
            }
            amount = a1
            offset += n
        }
        hp.flushDenormals()
        lp.flushDenormals()
        dcBlock.flushDenormals()
        if !k.isFinite || !beta.isFinite || !amount.isFinite || !lastG.isFinite {
            k = kTarget; beta = betaTarget; amount = amountTarget; lastG = 1; env = 0
        }
        if amountTarget == 0 && amount < 1e-6 {
            amount = 0
            active = false
            needsClear = true
        }
    }
}
