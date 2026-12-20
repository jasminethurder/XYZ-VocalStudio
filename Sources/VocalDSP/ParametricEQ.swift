import Foundation

// 【A1 负责】参数均衡器，最多 EQSettings.maxBands 段；cut 类型支持 12/24 dB/oct（24 = 两级巴特沃斯级联）。
// update() 在实时线程调用，必须不分配内存（预分配 maxBands × 2 个双二阶级）。
//
// 每个频段固定占两个“级”（slot 2b 和 2b+1）。系数变化时在约 20 ms 内（每 16 个样本一步）线性过渡，
// 保留滤波器状态，拖动参数不会有拉链噪声；第一次 update（或 reset 之后）直接到位。
// 处理与画曲线都用 EQBand.stageCoefficients(sampleRate:)，所以 responseDb 与实际处理完全一致。

public final class ParametricEQ {
    public let sampleRate: Double

    private let stageCount = EQSettings.maxBands * 2
    private let stages: UnsafeMutablePointer<A1RampBiquad>
    private let passThrough: UnsafeMutablePointer<A1RampBiquad>   // 凑满四级用的直通级
    private let rampSteps: Int
    private var needsSnap = true
    private var settled = true

    public init(sampleRate: Double) {
        self.sampleRate = BiquadCoefficients.safeRate(sampleRate)
        stages = .allocate(capacity: stageCount)
        stages.initialize(repeating: A1RampBiquad(), count: stageCount)
        passThrough = .allocate(capacity: 1)
        passThrough.initialize(to: A1RampBiquad())
        rampSteps = A1Ramp.steps(sampleRate: self.sampleRate)
    }

    deinit {
        stages.deinitialize(count: stageCount)
        stages.deallocate()
        passThrough.deinitialize(count: 1)
        passThrough.deallocate()
    }

    /// 实时安全：只计算系数，不分配内存
    public func update(_ settings: EQSettings) {
        let snap = needsSnap
        needsSnap = false
        let bands = settings.bands
        let count = bands.count
        var allSettled = true
        for slot in 0..<EQSettings.maxBands {
            var c0 = BiquadCoefficients.identity
            var c1 = BiquadCoefficients.identity
            if settings.enabled && slot < count {
                (c0, c1) = bands[slot].stageCoefficients(sampleRate: sampleRate)
            }
            stages[2 * slot].setTarget(c0, rampSteps: rampSteps, snap: snap)
            stages[2 * slot + 1].setTarget(c1, rampSteps: rampSteps, snap: snap)
            allSettled = allSettled && stages[2 * slot].isSettled && stages[2 * slot + 1].isSettled
        }
        settled = allSettled
    }

    public func reset() {
        for s in 0..<stageCount {
            stages[s].snapToTarget()
            stages[s].clearState()
        }
        settled = true
        needsSnap = true
    }

    public func process(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        if settled {
            // 非直通的级每四个一组在同一个循环里处理（不足四个用直通级补齐）
            let pt = passThrough
            var g0 = pt, g1 = pt, g2 = pt, g3 = pt
            var count = 0
            for s in 0..<stageCount where !stages[s].isIdentity {
                let p = stages + s
                switch count {
                case 0: g0 = p
                case 1: g1 = p
                case 2: g2 = p
                default: g3 = p
                }
                count += 1
                if count == 4 {
                    A1RampBiquad.runFused4(g0, g1, g2, g3, buffer, frameCount)
                    g0 = pt; g1 = pt; g2 = pt; g3 = pt
                    count = 0
                }
            }
            if count > 0 {
                A1RampBiquad.runFused4(g0, g1, g2, g3, buffer, frameCount)
            }
            for s in 0..<stageCount where !stages[s].isIdentity {
                stages[s].flushDenormals()
            }
            passThrough.pointee.clearState()   // 0·NaN = NaN：直通级的状态每次清零
            return
        }
        // 有系数在过渡：分 16 个样本一段处理
        let sub = A1Ramp.subBlock
        var offset = 0
        while offset < frameCount {
            let n = min(sub, frameCount - offset)
            let p = buffer + offset
            for s in 0..<stageCount {
                stages[s].advance()
                if stages[s].isIdentity {
                    stages[s].clearState()
                    continue
                }
                stages[s].run(p, n)
            }
            offset += n
        }
        var allSettled = true
        for s in 0..<stageCount {
            stages[s].flushDenormals()
            if !stages[s].isSettled { allSettled = false }
        }
        settled = allSettled
    }
}

public extension EQBand {
    /// 该频段对应的两级双二阶系数（第二级不用时为 identity；未启用时两级都是 identity）。
    /// 处理和画曲线共用这一个函数。
    /// - 低切/高切 12 dB/oct：一级，Q = q。
    /// - 低切/高切 24 dB/oct：四阶巴特沃斯两级（Q = 0.5412 与 1.3066），q 偏离 0.707 时谐振按比例加在第二级上。
    /// - 钟形/架形增益为 0 时视为直通。
    func stageCoefficients(sampleRate: Double) -> (BiquadCoefficients, BiquadCoefficients) {
        guard enabled else { return (.identity, .identity) }
        let f = frequency
        let qv = (q.isFinite && q > 0) ? q : 0.7071067811865476
        let fs = sampleRate
        let steep = slopeDbPerOct >= 18
        let q1 = 0.5411961001461970
        let q2 = 1.3065629648763766 * (qv / 0.7071067811865476)
        switch kind {
        case .lowCut:
            if steep {
                return (.highPass(frequency: f, q: q1, sampleRate: fs), .highPass(frequency: f, q: q2, sampleRate: fs))
            }
            return (.highPass(frequency: f, q: qv, sampleRate: fs), .identity)
        case .highCut:
            if steep {
                return (.lowPass(frequency: f, q: q1, sampleRate: fs), .lowPass(frequency: f, q: q2, sampleRate: fs))
            }
            return (.lowPass(frequency: f, q: qv, sampleRate: fs), .identity)
        case .lowShelf:
            guard gainDb.isFinite, abs(gainDb) > 1e-6 else { return (.identity, .identity) }
            return (.lowShelf(frequency: f, q: qv, gainDb: gainDb, sampleRate: fs), .identity)
        case .peak:
            guard gainDb.isFinite, abs(gainDb) > 1e-6 else { return (.identity, .identity) }
            return (.peak(frequency: f, q: qv, gainDb: gainDb, sampleRate: fs), .identity)
        case .highShelf:
            guard gainDb.isFinite, abs(gainDb) > 1e-6 else { return (.identity, .identity) }
            return (.highShelf(frequency: f, q: qv, gainDb: gainDb, sampleRate: fs), .identity)
        }
    }

    /// 该频段在一组频率上的响应（dB），未启用时全为 0。界面画曲线用。
    func responseDb(at frequencies: [Double], sampleRate: Double) -> [Double] {
        var out = [Double](repeating: 0, count: frequencies.count)
        guard enabled else { return out }
        let (c0, c1) = stageCoefficients(sampleRate: sampleRate)
        a1AccumulateResponse(c0, c1, frequencies, sampleRate, &out)
        return out
    }
}

public extension EQSettings {
    /// 整个 EQ 的合成响应（dB），未启用时全为 0。界面画曲线用。只计入前 maxBands 段（与处理一致）。
    func responseDb(at frequencies: [Double], sampleRate: Double) -> [Double] {
        var out = [Double](repeating: 0, count: frequencies.count)
        guard enabled else { return out }
        for band in bands.prefix(EQSettings.maxBands) where band.enabled {
            let (c0, c1) = band.stageCoefficients(sampleRate: sampleRate)
            a1AccumulateResponse(c0, c1, frequencies, sampleRate, &out)
        }
        return out
    }
}

private func a1AccumulateResponse(_ c0: BiquadCoefficients, _ c1: BiquadCoefficients,
                                  _ frequencies: [Double], _ sampleRate: Double, _ out: inout [Double]) {
    let use0 = c0 != .identity
    let use1 = c1 != .identity
    guard use0 || use1 else { return }
    for i in 0..<frequencies.count {
        var v = 0.0
        if use0 { v += c0.magnitudeDb(at: frequencies[i], sampleRate: sampleRate) }
        if use1 { v += c1.magnitudeDb(at: frequencies[i], sampleRate: sampleRate) }
        out[i] += v
    }
}
