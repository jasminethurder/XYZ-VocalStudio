import Foundation
import Accelerate

// 【B1 负责】音高检测：YIN（差分函数用 FFT/vDSP 加速）+ 多候选 Viterbi 去八度错误 + 电平门限。
// hopSize：44.1/48 kHz 用 256，更高采样率按比例放大（保持约 5.3–5.8 ms）。帧约定见 PitchTrack。
//
// 实现要点：
// 1. 先用二阶高通（约 0.6·minHz）去掉直流和低频隆隆声。
// 2. 每帧取以 i·hop 为中心、长度 L ≈ 2·τmax 的窗口（两端补零），用 FFT 求自相关 r(τ)，
//    差分函数 d(τ) = m(τ) − 2r(τ)，m(τ) = Σ(x_j² + x_{j+τ}²)（“对称/收缩窗口”形式，各个 τ 的分析中心都在帧中心），
//    归一化 dn(τ) = d(τ)/m(τ)，再做 YIN 的累积均值归一化 d'(τ)。
// 3. 在 [fs/maxHz, fs/minHz] 找所有局部极小作为候选（最多 5 个），用“阈值扫描”（pYIN 思路，阈值服从 Beta 先验）
//    给每个候选一个相对概率：阈值从低到高扫，每个阈值选“第一个低于阈值的谷”，于是靠前（高频）的深谷占优，
//    后面的倍周期谷只在前面没有好谷时才有份量。抛物线插值得到亚样本周期。
// 4. 帧有声概率 = 周期性（最优 d'）× 电平（相对整首有声段高分位电平的门限）。
// 5. Viterbi：状态 = 各候选 + “无声”。代价 = −ln(发射概率) + λ·|log2 频率跳变| + 有声/无声切换代价。
//    零星的八度跳变、抖动会被平滑掉，而真正的音程跳变只付一次代价。

public enum PitchDetector {
    public static func defaultHopSize(sampleRate: Double) -> Int { sampleRate <= 50_000 ? 256 : 512 }

    /// progress 在工作线程上回调（彼此串行、单调不减，约每 2% 一次，最后一次为 1）；需要更新界面时请自行切回主线程。
    public static func analyze(_ samples: [Float], sampleRate: Double, minHz: Double = 65, maxHz: Double = 1100,
                               progress: ((Double) -> Void)? = nil) -> PitchTrack {
        // 非有限值（NaN/Inf）当 0 处理，避免污染滤波器状态和电平
        var samples = samples
        if samples.contains(where: { !$0.isFinite }) {
            for i in samples.indices where !samples[i].isFinite { samples[i] = 0 }
        }
        let hop = defaultHopSize(sampleRate: sampleRate)
        let frameCount = samples.count / hop + 1
        guard sampleRate > 0, !samples.isEmpty else {
            progress?(1)
            return PitchTrack(sampleRate: sampleRate, hopSize: hop,
                              frequencies: Array(repeating: 0, count: frameCount),
                              confidence: Array(repeating: 0, count: frameCount),
                              rmsDb: Array(repeating: -120, count: frameCount))
        }

        let config = YINConfig(sampleRate: sampleRate, minHz: minHz, maxHz: maxHz, hop: hop)
        let filtered = highPass(samples, cutoff: max(20, config.loHz * 0.6), sampleRate: sampleRate)

        // ---- 第一遍：逐帧 YIN（多线程分块），得到候选与电平 ----
        let K = YINConfig.maxCandidates
        var candFreq = [Float](repeating: 0, count: frameCount * K)
        var candD = [Float](repeating: 1, count: frameCount * K)
        var candQ = [Float](repeating: 0, count: frameCount * K)
        var candCount = [Int32](repeating: 0, count: frameCount)
        var dMin = [Float](repeating: 1, count: frameCount)
        var rmsDb = [Float](repeating: -120, count: frameCount)

        let chunkSize = max(48, frameCount / 120 + 1)
        let chunkCount = (frameCount + chunkSize - 1) / chunkSize
        let reporter = ProgressReporter(total: frameCount, scale: 0.92, callback: progress)
        let fft = FFTHolder(log2n: config.log2N)

        filtered.withUnsafeBufferPointer { xf in
        samples.withUnsafeBufferPointer { xo in
        candFreq.withUnsafeMutableBufferPointer { cf in
        candD.withUnsafeMutableBufferPointer { cd in
        candQ.withUnsafeMutableBufferPointer { cq in
        candCount.withUnsafeMutableBufferPointer { cc in
        dMin.withUnsafeMutableBufferPointer { dm in
        rmsDb.withUnsafeMutableBufferPointer { rd in
            // 这些指针在各线程里写互不重叠的下标区间
            let out = FrameOutputs(candFreq: cf.baseAddress!, candD: cd.baseAddress!, candQ: cq.baseAddress!,
                                   candCount: cc.baseAddress!, dMin: dm.baseAddress!, rmsDb: rd.baseAddress!)
            let input = FrameInputs(filtered: xf.baseAddress!, original: xo.baseAddress!, count: xf.count)
            DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
                let worker = YINWorker(config: config, fft: fft)
                let start = chunk * chunkSize
                let end = min(frameCount, start + chunkSize)
                for i in start..<end {
                    worker.analyzeFrame(i, input: input, output: out)
                }
                reporter.add(end - start)
            }
        }}}}}}}}

        // ---- 电平门限：相对整首“有声段”高分位电平 ----
        let gate = levelGate(rmsDb: rmsDb, dMin: dMin)

        // ---- 第二遍：Viterbi 选路径 ----
        let path = viterbi(frameCount: frameCount, K: K, candFreq: candFreq, candD: candD, candQ: candQ,
                           candCount: candCount, dMin: dMin, rmsDb: rmsDb, gate: gate)

        var frequencies = [Float](repeating: 0, count: frameCount)
        var confidence = [Float](repeating: 0, count: frameCount)
        for i in 0..<frameCount {
            let s = path[i]
            if s >= 0 {
                frequencies[i] = candFreq[i * K + s]
                confidence[i] = min(1, max(0, 1 - candD[i * K + s]))
            }
        }
        cleanVoicedRuns(&frequencies, &confidence, frameDuration: Double(hop) / sampleRate)
        progress?(1)
        return PitchTrack(sampleRate: sampleRate, hopSize: hop, frequencies: frequencies,
                          confidence: confidence, rmsDb: rmsDb)
    }

    // MARK: - 门限与 Viterbi

    /// 返回电平门限（dBFS）：整首有声（周期性好）帧的 95 分位电平 − 45 dB，且不低于约 −60 dBFS。
    static func levelGate(rmsDb: [Float], dMin: [Float]) -> Float {
        var periodic: [Float] = []
        periodic.reserveCapacity(rmsDb.count / 2)
        for i in 0..<rmsDb.count where dMin[i] < 0.25 && rmsDb[i] > -100 { periodic.append(rmsDb[i]) }
        if periodic.count < 10 {
            periodic = rmsDb.filter { $0 > -100 }
        }
        guard !periodic.isEmpty else { return 0 }   // 全是静音：任何帧都过不了门限
        periodic.sort()
        let ref = periodic[min(periodic.count - 1, Int(Double(periodic.count - 1) * 0.95))]
        // 录音整体很小声时，绝对门限跟着放低，避免整首被判成无声
        let absoluteFloor = min(-60, ref - 20)
        return max(ref - 45, absoluteFloor)
    }

    /// 周期性 → 有声概率
    @inline(__always) static func periodicity(_ d: Float) -> Float {
        // 干净的歌声 d' 通常 < 0.06；> 0.3 基本是气声、嘶哑或噪声
        1 / (1 + expf((d - 0.25) / 0.04))
    }

    /// 电平 → 有声概率（门限以下为 0）
    @inline(__always) static func levelFactor(_ rms: Float, gate: Float) -> Float {
        if rms < gate { return 0 }
        return 1 / (1 + expf(-(rms - gate - 3) / 2))
    }

    static func viterbi(frameCount n: Int, K: Int, candFreq: [Float], candD: [Float], candQ: [Float],
                        candCount: [Int32], dMin: [Float], rmsDb: [Float], gate: Float) -> [Int] {
        let lambda: Float = 6.0        // 每跳一个八度的代价
        let switchCost: Float = 2.5    // 有声 ↔ 无声切换代价
        let big: Float = 1e9
        let S = K + 1                  // 最后一个状态是“无声”
        var prev = [Float](repeating: big, count: S)
        var cur = [Float](repeating: big, count: S)
        var back = [Int8](repeating: -1, count: n * S)
        var logF = [Float](repeating: 0, count: n * K)
        for i in 0..<(n * K) where candFreq[i] > 0 { logF[i] = log2f(candFreq[i]) }

        func emissions(_ t: Int, _ e: inout [Float]) {
            let pv = min(0.9999, max(0, periodicity(dMin[t]) * levelFactor(rmsDb[t], gate: gate)))
            let c = Int(candCount[t])
            for k in 0..<K {
                if k < c && pv > 1e-4 {
                    e[k] = -logf(pv) - logf(max(1e-4, candQ[t * K + k]))
                } else {
                    e[k] = big
                }
            }
            e[K] = -logf(max(1e-4, 1 - pv))
        }

        var e = [Float](repeating: 0, count: S)
        emissions(0, &e)
        for s in 0..<S { prev[s] = e[s] }
        for t in 1..<max(1, n) {
            emissions(t, &e)
            let c = Int(candCount[t]), pc = Int(candCount[t - 1])
            for s in 0..<S {
                if e[s] >= big { cur[s] = big; back[t * S + s] = -1; continue }
                var best = big
                var arg = -1
                if s == K {
                    // 到无声
                    for p in 0..<pc where prev[p] < big {
                        let v = prev[p] + switchCost
                        if v < best { best = v; arg = p }
                    }
                    if prev[K] < best { best = prev[K]; arg = K }
                } else {
                    guard s < c else { cur[s] = big; continue }
                    let lf = logF[t * K + s]
                    for p in 0..<pc where prev[p] < big {
                        let v = prev[p] + lambda * abs(lf - logF[(t - 1) * K + p])
                        if v < best { best = v; arg = p }
                    }
                    if prev[K] + switchCost < best { best = prev[K] + switchCost; arg = K }
                }
                cur[s] = best + e[s]
                back[t * S + s] = Int8(arg)
            }
            swap(&prev, &cur)
        }
        // 回溯
        var path = [Int](repeating: -1, count: n)
        var state = K
        var bestCost = big
        for s in 0..<S where prev[s] < bestCost { bestCost = prev[s]; state = s }
        var t = n - 1
        while t >= 0 {
            path[t] = state == K ? -1 : state
            if t == 0 { break }
            let b = Int(back[t * S + state])
            state = b < 0 ? K : b
            t -= 1
        }
        return path
    }

    /// 清理有声碎片：
    /// - 极短（< 3 帧）的一律去掉；
    /// - 短（< 约 45 ms）且质量差（d' 中位数 > 0.15）的去掉——多是嘶哑起音、气声里偶然的周期；
    /// - 短且与 60 ms 内相邻有声段相差超过 7 个半音的去掉——孤立的八度/共振峰误判。
    static func cleanVoicedRuns(_ f: inout [Float], _ c: inout [Float], frameDuration: Double) {
        let n = f.count
        var runs: [(Int, Int)] = []
        var i = 0
        while i < n {
            if f[i] > 0 {
                var j = i
                while j < n && f[j] > 0 { j += 1 }
                runs.append((i, j))
                i = j
            } else {
                i += 1
            }
        }
        guard !runs.isEmpty else { return }
        let shortLen = max(3, Int((0.045 / frameDuration).rounded()))
        let near = max(1, Int((0.06 / frameDuration).rounded()))
        func median(_ v: [Float]) -> Float {
            let s = v.sorted()
            return s[s.count / 2]
        }
        let medPitch: [Float] = runs.map { r in median((r.0..<r.1).map { log2f(f[$0]) }) }
        let medD: [Float] = runs.map { r in median((r.0..<r.1).map { 1 - c[$0] }) }
        var kill = [Bool](repeating: false, count: runs.count)
        for (k, r) in runs.enumerated() {
            let len = r.1 - r.0
            if len < 3 { kill[k] = true; continue }
            guard len < shortLen else { continue }
            if medD[k] > 0.15 { kill[k] = true; continue }
            // 与附近较长的有声段比较
            var far = false
            var hasNeighbor = false
            if k > 0, r.0 - runs[k - 1].1 <= near, runs[k - 1].1 - runs[k - 1].0 >= len {
                hasNeighbor = true
                if abs(medPitch[k] - medPitch[k - 1]) > 7.0 / 12 { far = true }
            }
            if k + 1 < runs.count, runs[k + 1].0 - r.1 <= near, runs[k + 1].1 - runs[k + 1].0 >= len {
                if hasNeighbor && !far { continue }
                hasNeighbor = true
                far = abs(medPitch[k] - medPitch[k + 1]) > 7.0 / 12
            }
            if hasNeighbor && far { kill[k] = true }
        }
        for (k, r) in runs.enumerated() where kill[k] {
            for j in r.0..<r.1 { f[j] = 0; c[j] = 0 }
        }
    }

    // MARK: - 预处理

    /// 二阶 Butterworth 高通（双精度状态）
    static func highPass(_ x: [Float], cutoff: Double, sampleRate: Double) -> [Float] {
        let w0 = 2 * Double.pi * min(cutoff, sampleRate * 0.45) / sampleRate
        let cw = cos(w0), sw = sin(w0)
        let q = 1 / sqrt(2.0)
        let alpha = sw / (2 * q)
        let a0 = 1 + alpha
        let b0 = (1 + cw) / 2 / a0, b1 = -(1 + cw) / a0, b2 = (1 + cw) / 2 / a0
        let a1 = -2 * cw / a0, a2 = (1 - alpha) / a0
        var y = [Float](repeating: 0, count: x.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        x.withUnsafeBufferPointer { xp in
            y.withUnsafeMutableBufferPointer { yp in
                for i in 0..<xp.count {
                    let xi = Double(xp[i])
                    let yi = b0 * xi + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                    x2 = x1; x1 = xi; y2 = y1; y1 = yi
                    yp[i] = Float(yi)
                }
            }
        }
        return y
    }
}

// MARK: - 内部类型

extension PitchDetector {

    struct YINConfig {
        static let maxCandidates = 5
        let sampleRate: Double
        let hop: Int
        let loHz: Double
        let hiHz: Double
        let tauMin: Int
        let tauMax: Int
        let frameLength: Int     // L
        let fftSize: Int         // N
        let log2N: Int
        let rmsWindow: Int

        init(sampleRate: Double, minHz: Double, maxHz: Double, hop: Int) {
            self.sampleRate = sampleRate
            self.hop = hop
            let lo = max(20, min(minHz, maxHz))
            let hi = min(sampleRate / 4, max(minHz, maxHz, lo * 2))
            loHz = lo
            hiHz = hi
            tauMin = max(2, Int(floor(sampleRate / hi)))
            tauMax = max(tauMin + 4, Int(ceil(sampleRate / lo)))
            frameLength = 2 * (tauMax + 2)
            var n = 1, l2 = 0
            while n < frameLength + tauMax + 2 { n <<= 1; l2 += 1 }
            fftSize = n
            log2N = l2
            rmsWindow = 4 * hop
        }
    }

    /// FFT setup 只读，可在多线程间共享
    final class FFTHolder: @unchecked Sendable {
        let setup: FFTSetup
        init(log2n: Int) { setup = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2))! }
        deinit { vDSP_destroy_fftsetup(setup) }
    }

    struct FrameInputs: @unchecked Sendable {
        let filtered: UnsafePointer<Float>
        let original: UnsafePointer<Float>
        let count: Int
    }

    struct FrameOutputs: @unchecked Sendable {
        let candFreq: UnsafeMutablePointer<Float>
        let candD: UnsafeMutablePointer<Float>
        let candQ: UnsafeMutablePointer<Float>
        let candCount: UnsafeMutablePointer<Int32>
        let dMin: UnsafeMutablePointer<Float>
        let rmsDb: UnsafeMutablePointer<Float>
    }

    /// 线程安全的进度汇报（降频：每 2% 回调一次，回调彼此串行）
    final class ProgressReporter: @unchecked Sendable {
        private let lock = NSLock()
        private var done = 0
        private var lastReported = -1.0
        let total: Int
        let scale: Double
        let callback: ((Double) -> Void)?

        init(total: Int, scale: Double, callback: ((Double) -> Void)?) {
            self.total = max(1, total)
            self.scale = scale
            self.callback = callback
        }

        func add(_ k: Int) {
            guard let callback else { return }
            lock.lock()
            defer { lock.unlock() }
            done += k
            let p = Double(done) / Double(total) * scale
            if p - lastReported >= 0.02 || done >= total {
                lastReported = p
                callback(p)
            }
        }
    }

    /// 单线程的逐帧 YIN 计算器（每个线程一个，缓冲区在 init 里一次分配好，热循环全部用指针）
    final class YINWorker {
        let cfg: YINConfig
        let fft: FFTHolder
        let L: Int, N: Int, half: Int
        let frame: UnsafeMutablePointer<Float>      // L
        let padded: UnsafeMutablePointer<Float>     // N
        let re: UnsafeMutablePointer<Float>         // N/2
        let im: UnsafeMutablePointer<Float>         // N/2
        let mags: UnsafeMutablePointer<Float>       // N/2
        let acf: UnsafeMutablePointer<Float>        // N
        let prefix: UnsafeMutablePointer<Double>    // L + 1
        let dn: UnsafeMutablePointer<Float>         // tauMax + 3
        let dp: UnsafeMutablePointer<Float>         // tauMax + 3
        let rmsWeights: UnsafeMutablePointer<Float> // rmsWindow
        let rmsBuf: UnsafeMutablePointer<Float>     // rmsWindow
        let rmsWeightSum: Float
        // 局部极小
        var minTau: [Int]
        var minVal: [Float]
        var minWeight: [Float]
        let betaB: Double = 11.0     // Beta(2, b) 先验：阈值均值约 2/(2+b) ≈ 0.15

        init(config: YINConfig, fft: FFTHolder) {
            cfg = config
            self.fft = fft
            L = config.frameLength
            N = config.fftSize
            half = N / 2
            func alloc<T: Numeric>(_ n: Int, _: T.Type) -> UnsafeMutablePointer<T> {
                let p = UnsafeMutablePointer<T>.allocate(capacity: n)
                p.initialize(repeating: 0, count: n)
                return p
            }
            frame = alloc(L, Float.self)
            padded = alloc(N, Float.self)
            re = alloc(N / 2, Float.self)
            im = alloc(N / 2, Float.self)
            mags = alloc(N / 2, Float.self)
            acf = alloc(N, Float.self)
            prefix = alloc(L + 1, Double.self)
            dn = alloc(config.tauMax + 3, Float.self)
            dp = alloc(config.tauMax + 3, Float.self)
            let w = config.rmsWindow
            rmsWeights = alloc(w, Float.self)
            rmsBuf = alloc(w, Float.self)
            var sum: Float = 0
            for k in 0..<w {
                let v = Float(0.5 - 0.5 * cos(2 * Double.pi * (Double(k) + 0.5) / Double(w)))
                rmsWeights[k] = v
                sum += v
            }
            rmsWeightSum = sum
            minTau = []
            minVal = []
            minWeight = []
            minTau.reserveCapacity(64)
            minVal.reserveCapacity(64)
            minWeight.reserveCapacity(64)
        }

        deinit {
            for p in [frame, padded, re, im, mags, acf, dn, dp, rmsWeights, rmsBuf] { p.deallocate() }
            prefix.deallocate()
        }

        @inline(__always) func betaCDF(_ x: Float) -> Float {
            let xd = Double(min(1, max(0, x)))
            return Float(1 - pow(1 - xd, betaB) * (1 + betaB * xd))
        }

        /// 把 src[start ..< start+n]（越界部分补零）拷到 dst
        @inline(__always) func copyPadded(_ src: UnsafePointer<Float>, count: Int, start: Int, n: Int, into dst: UnsafeMutablePointer<Float>) {
            let a = max(0, start), b = min(count, start + n)
            if b <= a {
                dst.update(repeating: 0, count: n)
                return
            }
            let lead = a - start
            if lead > 0 { dst.update(repeating: 0, count: lead) }
            (dst + lead).update(from: src + a, count: b - a)
            let tail = n - lead - (b - a)
            if tail > 0 { (dst + lead + (b - a)).update(repeating: 0, count: tail) }
        }

        func analyzeFrame(_ i: Int, input: FrameInputs, output: FrameOutputs) {
            let K = YINConfig.maxCandidates
            let center = i * cfg.hop
            let count = input.count

            // ---- 电平（Hann 加权 RMS，原始信号）----
            do {
                let w = cfg.rmsWindow
                copyPadded(input.original, count: count, start: center - w / 2, n: w, into: rmsBuf)
                vDSP_vsq(rmsBuf, 1, rmsBuf, 1, vDSP_Length(w))
                var acc: Float = 0
                vDSP_dotpr(rmsBuf, 1, rmsWeights, 1, &acc, vDSP_Length(w))
                let ms = acc / rmsWeightSum
                output.rmsDb[i] = ms > 1e-12 ? max(-120, 10 * log10f(ms)) : -120
            }

            // ---- 取帧（两端补零），去均值 ----
            copyPadded(input.filtered, count: count, start: center - L / 2, n: L, into: frame)
            var mean: Float = 0
            vDSP_meanv(frame, 1, &mean, vDSP_Length(L))
            var negMean = -mean
            vDSP_vsadd(frame, 1, &negMean, frame, 1, vDSP_Length(L))
            var energy = 0.0
            prefix[0] = 0
            for k in 0..<L {
                let v = Double(frame[k])
                energy += v * v
                prefix[k + 1] = energy
            }
            output.candCount[i] = 0
            output.dMin[i] = 1
            guard energy > 1e-10 else { return }

            // ---- FFT 自相关 ----
            padded.update(from: frame, count: L)
            (padded + L).update(repeating: 0, count: N - L)
            let log2N = vDSP_Length(cfg.log2N)
            var split = DSPSplitComplex(realp: re, imagp: im)
            padded.withMemoryRebound(to: DSPComplex.self, capacity: half) { cp in
                vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(half))
            }
            vDSP_fft_zrip(fft.setup, &split, 1, log2N, FFTDirection(FFT_FORWARD))
            let dc = re[0], ny = im[0]
            im[0] = 0
            vDSP_zvmags(&split, 1, mags, 1, vDSP_Length(half))
            re.update(from: mags, count: half)
            im.update(repeating: 0, count: half)
            re[0] = dc * dc
            im[0] = ny * ny
            vDSP_fft_zrip(fft.setup, &split, 1, log2N, FFTDirection(FFT_INVERSE))
            acf.withMemoryRebound(to: DSPComplex.self, capacity: half) { cp in
                vDSP_ztoc(&split, 1, cp, 2, vDSP_Length(half))
            }
            guard acf[0] > 0 else { return }
            let scale = energy / Double(acf[0])

            // ---- 差分函数、归一化、累积均值归一化 ----
            let tauMax = cfg.tauMax
            let tauMin = cfg.tauMin
            let total = prefix[L]
            var running: Double = 0
            dn[0] = 0
            dp[0] = 1
            for tau in 1...(tauMax + 1) {
                let m = prefix[L - tau] + total - prefix[tau]
                let r = Double(acf[tau]) * scale
                var v: Double = m > 1e-12 ? (m - 2 * r) / m : 1
                if v < 0 { v = 0 }
                dn[tau] = Float(v)
                running += v
                dp[tau] = running > 0 ? Float(v * Double(tau) / running) : 1
            }

            // ---- 局部极小 ----
            minTau.removeAll(keepingCapacity: true)
            minVal.removeAll(keepingCapacity: true)
            var gMin: Float = 10
            for tau in max(tauMin, 2)...tauMax {
                let v = dp[tau]
                if v < gMin { gMin = v }
                if v < dp[tau - 1] && v <= dp[tau + 1] {
                    minTau.append(tau)
                    minVal.append(v)
                }
            }
            output.dMin[i] = min(1, gMin)
            guard !minTau.isEmpty else { return }

            // ---- 阈值扫描权重：只有“从左往右的新低”才会被某个阈值选中 ----
            minWeight.removeAll(keepingCapacity: true)
            var prefixMin: Float = 2
            for k in 0..<minTau.count {
                let v = minVal[k]
                if v < prefixMin {
                    minWeight.append(max(0, betaCDF(min(prefixMin, 1)) - betaCDF(v)))
                    prefixMin = v
                } else {
                    minWeight.append(0)
                }
            }

            // ---- 选最多 K 个候选：先按权重，再按 d' ----
            var chosen = (-1, -1, -1, -1, -1)
            var nChosen = 0
            func isChosen(_ k: Int) -> Bool {
                k == chosen.0 || k == chosen.1 || k == chosen.2 || k == chosen.3 || k == chosen.4
            }
            func setChosen(_ c: Int, _ k: Int) {
                switch c {
                case 0: chosen.0 = k
                case 1: chosen.1 = k
                case 2: chosen.2 = k
                case 3: chosen.3 = k
                default: chosen.4 = k
                }
            }
            func getChosen(_ c: Int) -> Int {
                switch c {
                case 0: return chosen.0
                case 1: return chosen.1
                case 2: return chosen.2
                case 3: return chosen.3
                default: return chosen.4
                }
            }
            while nChosen < K {
                var best = -1
                var bestW: Float = -1, bestV: Float = 10
                for k in 0..<minTau.count where !isChosen(k) {
                    // 太差的谷（类噪声）不要
                    if minVal[k] > 0.85 { continue }
                    let wk = minWeight[k], vk = minVal[k]
                    if wk > bestW || (wk == bestW && vk < bestV) {
                        bestW = wk
                        bestV = vk
                        best = k
                    }
                }
                if best < 0 { break }
                setChosen(nChosen, best)
                nChosen += 1
            }
            guard nChosen > 0 else { return }

            var wSum: Float = 0
            let floorW: Float = 0.01
            for c in 0..<nChosen { wSum += minWeight[getChosen(c)] + floorW }
            for c in 0..<nChosen {
                let k = getChosen(c)
                let tau = minTau[k]
                // 在 dn 上做一步下降 + 抛物线插值
                var t0 = tau
                if t0 - 1 >= max(1, tauMin - 1) && dn[t0 - 1] < dn[t0] { t0 -= 1 }
                else if t0 + 1 <= tauMax && dn[t0 + 1] < dn[t0] { t0 += 1 }
                var refined = Double(t0)
                if t0 >= 1 && t0 + 1 <= tauMax + 1 {
                    let a = Double(dn[t0 - 1]), b = Double(dn[t0]), cc = Double(dn[t0 + 1])
                    let denom = a - 2 * b + cc
                    if denom > 1e-12 {
                        let delta = max(-1, min(1, 0.5 * (a - cc) / denom))
                        refined = Double(t0) + delta
                    }
                }
                let f = cfg.sampleRate / refined
                let idx = i * K + c
                output.candFreq[idx] = Float(f)
                output.candD[idx] = minVal[k]
                output.candQ[idx] = (minWeight[k] + floorW) / wSum
            }
            output.candCount[i] = Int32(nChosen)
        }
    }
}
