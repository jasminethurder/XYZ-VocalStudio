import Foundation
import VocalDSP

// 【C 负责】离线渲染（导出、响度测量）。内部用 MixEngine（与实时试听完全相同的处理），按块处理并补偿 latencyFrames。
//
// - 块大小 4096；多渲染 latency 帧的尾巴，再裁掉开头 latency 帧，输出与输入严格对齐（开头对齐）。
// - 开头/结尾各 256 样本（约 6 ms）的输入淡入淡出（R1）：录音第一个或最后一个样本还有声音时不会“咔”一声；试听用同一个函数。
// - 结尾的混响/延迟尾巴（R1）：带人声效果的导出（完整混音、人声分轨）在原长度之后继续渲染，
//   让混响/延迟自然结束，而不是在最后一个样本处被一刀切断（用户的录音常常唱完最后一个字 0.5 秒就结束了）。
//   尾巴最长 = 按设置估算的衰减时间（≤ maxTailSeconds = 3 秒）；渲染后去掉尾巴里已经听不见（< −80 dBFS）的部分，
//   最后一段做余弦淡出，保证文件结尾不会有咔哒声。效果全关、或者尾巴本来就已经结束时，输出与输入等长。
//   修音后干声（tunedDryVocal）和伴奏分轨不加尾巴（与歌曲严格等长）。试听（PlaybackEngine）停止后本来就会继续处理几秒让尾巴响完，两边一致。
// - normalize 时两遍：先在“补偿增益 = 0、限幅器关闭”下测整首响度，补偿增益 = 目标 − 测得；
//   再带补偿增益渲染，测最终响度/真峰值；如果限幅器压得多、最终响度比目标低超过 0.5 LU，再补增益重渲染（最多 2 次）。
// - 导出内容：vocalWithEffects = 伴奏静音，backing = 人声静音（都仍经过母带，用整首混音算出的补偿增益，
//   这样分轨叠起来与完整混音一致）；tunedDryVocal = 修音后干声原样，只做峰值保护到 −1 dBFS。

public struct RenderResult: Sendable {
    public var audio: AudioData           // 立体声
    public var integratedLUFS: Double
    public var truePeakDb: Double
    public var makeupGainDb: Double       // 用到的响度补偿增益
}

public enum MixRenderer {
    /// 离线渲染块大小
    public static let blockSize = 4096
    /// 测不到有效响度（几乎无声）时的下限
    static let silentLUFS = -70.0
    /// 开头淡入 / 结尾淡出的长度（样本，约 6 ms）：录音的第一个或最后一个样本处还有声音时（手机录音常常唱完就停），
    /// 直接从静音跳到有声、或从有声跳到尾巴的静音，会“咔”一声。试听（PlaybackEngine）用同一个函数，结果一致。
    public static let edgeFadeFrames = 256

    /// 输入在位置 pos（0..<total）处的边缘淡入淡出增益（线性，第一个样本 1/256，最后一个样本 1/256）
    @inline(__always) public static func edgeFadeGain(position pos: Int, total: Int) -> Float {
        let f = edgeFadeFrames
        let a = pos + 1, b = total - pos
        let k = min(a, b)
        return k >= f ? 1 : Float(max(k, 0)) / Float(f)
    }

    /// 对一段输入做边缘淡入淡出（原地）
    static func applyEdgeFades(_ x: inout [Float], total: Int) {
        let f = edgeFadeFrames
        let n = min(x.count, total)
        guard n > 0 else { return }
        x.withUnsafeMutableBufferPointer { p in
            for i in 0..<min(f, n) { p[i] *= edgeFadeGain(position: i, total: total) }
            for i in max(min(f, n), n - f)..<n { p[i] *= edgeFadeGain(position: i, total: total) }
        }
    }

    /// 导出时结尾最多多渲染几秒（让混响/延迟自然结束）
    public static let maxTailSeconds = 3.0
    /// 尾巴里低于这个电平（dBFS）的部分算“已经听不见”，会被去掉
    static let tailSilenceDb = -80.0

    /// 按设置估算：歌声停下后，混响/延迟衰减到比干声低约 60 dB 需要多少秒（不超过 maxTailSeconds）。效果全关时为 0。
    public static func tailSeconds(for settings: MixSettings) -> Double {
        let v = settings.vocal
        var t = 0.0
        for r in [v.room, v.reverb] where r.enabled {
            let decay = r.decaySeconds.isFinite ? min(max(r.decaySeconds, 0.1), 12) : 1.4
            let level = r.levelDb.isFinite ? min(r.levelDb, 12) : -20
            let pre = r.preDelayMs.isFinite ? min(max(r.preDelayMs, 0), 250) / 1000 : 0.04
            // RT60 = 衰减 60 dB 的时间；湿声本身比干声低 -level dB，只需再衰减 (60 + level) dB
            t = max(t, pre + decay * max(0, 60 + level) / 60)
        }
        if v.delay.enabled {
            let d = v.delay
            let longest = max(d.leftMs.isFinite ? d.leftMs : 220, d.rightMs.isFinite ? d.rightMs : 330) / 1000
            let level = d.levelDb.isFinite ? min(d.levelDb, 12) : -24
            let fb = d.feedback.isFinite ? min(max(d.feedback, 0), 0.85) : 0.25
            var repeats = 1.0
            if fb > 0.001 {
                let perEcho = -20 * log10(fb)                  // 每次回声衰减的 dB（反馈回路里的高低切会让它更快）
                repeats += (max(0, 60 + level) / perEcho).rounded(.up)
            }
            t = max(t, longest * repeats)
        }
        guard t > 0 else { return 0 }
        return min(maxTailSeconds, t + 0.1)
    }

    /// 不加母带补偿增益时（makeup = 0）整首混音的综合响度，用来算补偿增益
    public static func measurePreMasterLUFS(vocal: [Float], backing: AudioData?, sampleRate: Double, settings: MixSettings) -> Double {
        measurePreMasterLUFS(vocal: vocal, backing: backing, sampleRate: sampleRate, settings: settings, progress: nil)
    }

    /// 同上，带进度（0...1）
    public static func measurePreMasterLUFS(vocal: [Float], backing: AudioData?, sampleRate: Double, settings: MixSettings,
                                            progress: ((Double) -> Void)?) -> Double {
        guard !vocal.isEmpty, sampleRate > 0 else { return -120 }
        var s = settings
        s.master.limiterEnabled = false
        let out = renderPass(vocal: vocal, backing: backing, sampleRate: sampleRate, settings: s, makeupDb: 0,
                             vocalMuted: false, backingMuted: false, progress: progress)
        return LoudnessMeter.integratedLUFS(out, sampleRate: sampleRate)
    }

    /// 补偿增益 = 目标响度 − 测得响度（normalize 关闭时为 0）
    public static func makeupGainDb(vocal: [Float], backing: AudioData?, sampleRate: Double, settings: MixSettings) -> Double {
        guard settings.master.normalize else { return 0 }
        let measured = measurePreMasterLUFS(vocal: vocal, backing: backing, sampleRate: sampleRate, settings: settings)
        return makeup(target: settings.master.targetLUFS, measured: measured)
    }

    /// 原声（不处理）对比用：让原声人声+伴奏达到与处理后相同响度所需的增益（dB）
    public static func bypassGainDb(vocal: [Float], backing: AudioData?, sampleRate: Double, settings: MixSettings, targetLUFS: Double) -> Double {
        guard !vocal.isEmpty, sampleRate > 0 else { return 0 }
        let n = vocal.count
        let gv = Float(dbToGain(settings.vocal.inputTrimDb))
        let gb = Float(dbToGain(settings.backing.inputTrimDb))
        // 与 MixEngine 的 bypass 一致：人声（单声道）放在中间，L/R 各加一份
        var l = [Float](repeating: 0, count: n)
        var r = [Float](repeating: 0, count: n)
        vocal.withUnsafeBufferPointer { v in
            for i in 0..<n { let x = v[i] * gv; l[i] = x; r[i] = x }
        }
        if let b = backing?.stereo(), b.frameCount > 0 {
            let m = min(n, b.frameCount)
            b.channels[0].withUnsafeBufferPointer { bl in for i in 0..<m { l[i] += bl[i] * gb } }
            b.channels[1].withUnsafeBufferPointer { br in for i in 0..<m { r[i] += br[i] * gb } }
        }
        let measured = LoudnessMeter.integratedLUFS([l, r], sampleRate: sampleRate)
        guard measured > silentLUFS, targetLUFS.isFinite else { return 0 }
        return min(max(targetLUFS - measured, -40), 40)
    }

    /// 完整渲染。content 决定输出内容（见 ExportContent）。progress 0...1
    public static func render(vocal: [Float], backing: AudioData?, sampleRate: Double, settings: MixSettings,
                              content: ExportContent = .fullMix, progress: ((Double) -> Void)? = nil) -> RenderResult {
        guard !vocal.isEmpty, sampleRate > 0 else {
            return RenderResult(audio: AudioData(channels: [[], []], sampleRate: sampleRate), integratedLUFS: -120, truePeakDb: -120, makeupGainDb: 0)
        }
        if content == .tunedDryVocal {
            return renderDryVocal(vocal: vocal, sampleRate: sampleRate, progress: progress)
        }
        let report = ProgressMapper(progress)
        let vocalMuted = content == .backing
        let backingMuted = content == .vocalWithEffects
        let master = settings.master

        // 第一遍：测补偿前响度
        var makeupDb = 0.0
        let normalize = master.normalize
        if normalize {
            let pre = measurePreMasterLUFS(vocal: vocal, backing: backing, sampleRate: sampleRate, settings: settings,
                                           progress: report.range(0, 0.4))
            makeupDb = makeup(target: master.targetLUFS, measured: pre)
        }

        // 第二遍：正式渲染（结尾带混响/延迟尾巴）
        // 伴奏分轨里没有人声的混响/延迟（伴奏处理没有空间效果），保持与歌曲完全等长，方便在别的软件里对齐
        let tailFrames = content == .backing ? 0 : Int((tailSeconds(for: settings) * sampleRate).rounded())
        let renderRange = normalize ? (0.4, 0.92) : (0.0, 0.92)
        var out = renderPass(vocal: vocal, backing: backing, sampleRate: sampleRate, settings: settings, makeupDb: makeupDb,
                             vocalMuted: vocalMuted, backingMuted: backingMuted, tailFrames: tailFrames,
                             progress: report.range(renderRange.0, renderRange.1))
        var lufs = LoudnessMeter.integratedLUFS(out, sampleRate: sampleRate)

        // 限幅器压掉的响度：补增益重渲染（最多 2 次）。只对完整混音做，分轨沿用完整混音的增益
        if normalize, content == .fullMix, master.limiterEnabled, lufs > silentLUFS {
            var attempt = 0
            while attempt < 2, lufs < master.targetLUFS - 0.5 {
                attempt += 1
                let newMakeup = min(makeupDb + (master.targetLUFS - lufs), 40)
                if newMakeup <= makeupDb + 0.05 { break }
                makeupDb = newMakeup
                let base = 0.92 + 0.03 * Double(attempt - 1)
                out = renderPass(vocal: vocal, backing: backing, sampleRate: sampleRate, settings: settings, makeupDb: makeupDb,
                                 vocalMuted: vocalMuted, backingMuted: backingMuted, tailFrames: tailFrames,
                                 progress: report.range(base, base + 0.03))
                lufs = LoudnessMeter.integratedLUFS(out, sampleRate: sampleRate)
            }
        }
        let tp = LoudnessMeter.truePeakDb(out, sampleRate: sampleRate)
        report.report(1)
        return RenderResult(audio: AudioData(channels: out, sampleRate: sampleRate), integratedLUFS: lufs,
                            truePeakDb: tp, makeupGainDb: makeupDb)
    }

    // MARK: - 内部

    static func makeup(target: Double, measured: Double) -> Double {
        guard measured > silentLUFS, measured.isFinite, target.isFinite else { return 0 }
        return min(max(target - measured, -40), 40)
    }

    /// 修音后干声：不经过任何效果，只在峰值超过 −1 dBFS 时整体降低音量
    static func renderDryVocal(vocal: [Float], sampleRate: Double, progress: ((Double) -> Void)?) -> RenderResult {
        var v = vocal
        v.withUnsafeMutableBufferPointer { p in
            for i in 0..<p.count where !p[i].isFinite { p[i] = 0 }
        }
        let peakDb = LoudnessMeter.samplePeakDb([v])
        var gainDb = 0.0
        if peakDb > -1.0 {
            gainDb = -1.0 - peakDb
            let g = Float(dbToGain(gainDb))
            v.withUnsafeMutableBufferPointer { p in for i in 0..<p.count { p[i] *= g } }
        }
        progress?(0.8)
        let channels = [v, v]
        let lufs = LoudnessMeter.integratedLUFS(channels, sampleRate: sampleRate)
        let tp = LoudnessMeter.truePeakDb(channels, sampleRate: sampleRate)
        progress?(1)
        return RenderResult(audio: AudioData(channels: channels, sampleRate: sampleRate), integratedLUFS: lufs,
                            truePeakDb: tp, makeupGainDb: gainDb)
    }

    /// 用 MixEngine 按设定渲染一遍（不做响度测量和补偿循环）。输出与输入等长（已补偿延迟）的立体声
    public static func renderPass(vocal: [Float], backing: AudioData?, sampleRate: Double, settings: MixSettings, makeupDb: Double,
                           vocalMuted: Bool, backingMuted: Bool, progress: ((Double) -> Void)?) -> [[Float]] {
        renderPass(vocal: vocal, backing: backing, sampleRate: sampleRate, settings: settings, makeupDb: makeupDb,
                   vocalMuted: vocalMuted, backingMuted: backingMuted, tailFrames: 0, progress: progress)
    }

    /// 同上，但在原长度之后最多多渲染 tailFrames 帧（输入补静音），让混响/延迟自然结束：
    /// 去掉尾巴里已经听不见的部分，最后一段余弦淡出。输出长度在 vocal.count ... vocal.count + tailFrames 之间。
    static func renderPass(vocal: [Float], backing: AudioData?, sampleRate: Double, settings: MixSettings, makeupDb: Double,
                           vocalMuted: Bool, backingMuted: Bool, tailFrames: Int, progress: ((Double) -> Void)?) -> [[Float]] {
        let n = vocal.count
        let tail = max(0, tailFrames)
        let engine = MixEngine(sampleRate: sampleRate, maxBlockSize: blockSize)
        engine.setSettings(settings)
        engine.setMakeupGainDb(makeupDb)
        engine.setBypass(false, gainDb: 0)
        engine.setMonitor(vocalMuted: vocalMuted, backingMuted: backingMuted)
        // reset 让平滑器直接落在目标值上（不从默认值慢慢滑过来）
        engine.reset()
        let latency = max(0, engine.latencyFrames)
        let total = n + tail + latency

        // 输入补齐到 total（尾部补零，用来冲出延迟里的样本）
        var v = vocal
        v.reserveCapacity(total)
        applyEdgeFades(&v, total: n)
        if total > n { v.append(contentsOf: repeatElement(0, count: total - n)) }
        var bl: [Float] = []
        var br: [Float] = []
        let hasBacking: Bool
        if let b = backing, b.frameCount > 0 {
            let st = b.stereo()
            bl = paddedOrTrimmed(st.channels[0], to: total, keep: n)
            br = paddedOrTrimmed(st.channels[1], to: total, keep: n)
            applyEdgeFades(&bl, total: n)
            applyEdgeFades(&br, total: n)
            hasBacking = true
        } else {
            hasBacking = false
        }

        var outL = [Float](repeating: 0, count: total)
        var outR = [Float](repeating: 0, count: total)
        let step = blockSize
        var lastReported = -1.0
        v.withUnsafeBufferPointer { vp in
            bl.withUnsafeBufferPointer { blp in
                br.withUnsafeBufferPointer { brp in
                    outL.withUnsafeMutableBufferPointer { ol in
                        outR.withUnsafeMutableBufferPointer { or in
                            var pos = 0
                            while pos < total {
                                let count = min(step, total - pos)
                                engine.process(vocal: vp.baseAddress! + pos,
                                               backingL: hasBacking ? blp.baseAddress! + pos : nil,
                                               backingR: hasBacking ? brp.baseAddress! + pos : nil,
                                               outL: ol.baseAddress! + pos, outR: or.baseAddress! + pos, frameCount: count)
                                pos += count
                                if let progress {
                                    let f = Double(pos) / Double(total)
                                    if f - lastReported >= 0.01 || pos >= total { lastReported = f; progress(f) }
                                }
                            }
                        }
                    }
                }
            }
        }
        if latency > 0 {
            outL.removeFirst(latency)
            outR.removeFirst(latency)
        }
        // 防御：处理器出问题时不让 NaN/Inf 进入文件
        sanitize(&outL)
        sanitize(&outR)
        if tail > 0 { trimTail(&outL, &outR, keep: n, sampleRate: sampleRate) }
        return [outL, outR]
    }

    /// 尾巴处理：去掉结尾已经听不见的部分（至少保留原长度 keep），再把尾巴的最后一段余弦淡出到 0
    static func trimTail(_ l: inout [Float], _ r: inout [Float], keep: Int, sampleRate: Double) {
        let count = min(l.count, r.count)
        guard count > keep else { return }
        let threshold = Float(dbToGain(tailSilenceDb))
        var last = keep - 1          // 尾巴里最后一个听得见的样本
        var i = count - 1
        while i >= keep {
            if abs(l[i]) > threshold || abs(r[i]) > threshold { last = i; break }
            i -= 1
        }
        // 多留 10 ms 再结束（尾巴本来就已经结束时，正好等于原长度）
        let pad = last >= keep ? Int(0.01 * sampleRate) : 0
        let length = min(count, last + 1 + pad)
        if length < l.count { l.removeLast(l.count - length) }
        if length < r.count { r.removeLast(r.count - length) }
        let kept = length - keep
        guard kept > 0 else { return }
        // 淡出：尾巴后一半、最长 1 秒（尾巴被 maxTailSeconds 截住时，避免最后一刀切断）
        let fade = max(1, min(Int(sampleRate), kept / 2))
        let start = length - fade
        for k in 0..<fade {
            let g = Float(0.5 + 0.5 * cos(Double.pi * Double(k + 1) / Double(fade)))
            l[start + k] *= g
            r[start + k] *= g
        }
    }

    /// 取前 keep 个样本（不够补零），再补零到 total
    private static func paddedOrTrimmed(_ x: [Float], to total: Int, keep: Int) -> [Float] {
        var r = x.count >= keep ? Array(x.prefix(keep)) : x + [Float](repeating: 0, count: keep - x.count)
        if total > keep { r.append(contentsOf: repeatElement(0, count: total - keep)) }
        return r
    }

    private static func sanitize(_ x: inout [Float]) {
        x.withUnsafeMutableBufferPointer { p in
            for i in 0..<p.count where !p[i].isFinite { p[i] = 0 }
        }
    }

    /// 把子阶段的 0...1 映射到总进度的一段，保证单调
    private final class ProgressMapper {
        let sink: ((Double) -> Void)?
        var last = 0.0
        init(_ sink: ((Double) -> Void)?) { self.sink = sink }
        func report(_ v: Double) {
            guard let sink else { return }
            let c = min(max(v, last), 1)
            last = c
            sink(c)
        }
        func range(_ a: Double, _ b: Double) -> ((Double) -> Void)? {
            guard sink != nil else { return nil }
            return { [self] f in self.report(a + (b - a) * min(max(f, 0), 1)) }
        }
    }
}
