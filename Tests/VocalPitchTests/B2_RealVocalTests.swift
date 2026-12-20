import XCTest
import VocalPitch

/// 真实素材（Vocal.wav）上的修音测试。素材或 PitchNet 参考数据不存在时跳过。
final class B2_RealVocalTests: XCTestCase {
    struct Report {
        var before: Double      // 修音前：音符中心与目标的平均绝对偏差（音分）
        var after: Double       // 修音后
        var afterVsExpected: Double   // 修音后与“修正后中心”的平均绝对偏差（音分）
        var measured: Int
        var clickBlocks: Int
        var maxDiffRatio: Double
        var peakGainDb: Double
        var seconds: Double
    }

    func loadVocal() throws -> (x: [Float], fs: Double) {
        let path = B2Support.workDir + "/Vocal.wav"
        guard let r = B2Support.readMono(path) else { throw XCTSkip("找不到测试素材 \(path)") }
        return (r.samples, r.sampleRate)
    }

    func loadFixtureAnalysis(_ x: [Float], _ fs: Double) throws -> VocalAnalysis {
        guard let fx = B2Support.loadFixture() else { throw XCTSkip("找不到 PitchNet 参考数据") }
        return B2Support.analysisFromFixture(fx, samples: x, sampleRate: fs)
    }

    /// 修音并测量前后对比
    func evaluate(label: String, x: [Float], fs: Double, analysis: VocalAnalysis, settings: PitchCorrectionSettings,
                  writeTo: String? = nil) -> Report {
        let t0 = Date()
        let y = VocalTuner.render(x, sampleRate: fs, analysis: analysis, settings: settings, edits: [:])
        let dt = Date().timeIntervalSince(t0)
        XCTAssertEqual(y.count, x.count)
        XCTAssertFalse(y.contains { !$0.isFinite }, "\(label) 输出有 NaN/Inf")

        let hop = analysis.track.hopSize
        let before = B2Support.measureNoteCenters(x, sampleRate: fs, notes: analysis.notes, hop: hop, guide: analysis.track)
        let after = B2Support.measureNoteCenters(y, sampleRate: fs, notes: analysis.notes, hop: hop, guide: analysis.track)
        var eb: [Double] = [], ea: [Double] = [], ee: [Double] = []
        for note in analysis.notes {
            guard let b = before[note.id], let a = after[note.id] else { continue }
            let target = PitchCorrector.noteTarget(note, settings: settings, edit: nil)
            let expected = PitchCorrector.correctedCenter(note, settings: settings, edit: nil)
            eb.append(abs(b - target) * 100)
            ea.append(abs(a - target) * 100)
            ee.append(abs(a - expected) * 100)
        }
        let mean: ([Double]) -> Double = { $0.isEmpty ? .nan : $0.reduce(0, +) / Double($0.count) }

        // 爆音检查：每 256 样本块的最大相邻样本差，与原声附近 ±2 块的最大值比较
        let blk = 256
        let nb = x.count / blk
        var dIn = [Float](repeating: 0, count: nb), dOut = [Float](repeating: 0, count: nb)
        for b in 0..<nb {
            let s = max(1, b * blk), e = (b + 1) * blk
            var mi: Float = 0, mo: Float = 0
            for i in s..<e {
                mi = max(mi, abs(x[i] - x[i - 1]))
                mo = max(mo, abs(y[i] - y[i - 1]))
            }
            dIn[b] = mi; dOut[b] = mo
        }
        var clicks = 0
        for b in 0..<nb {
            var ref: Float = 0
            for c in max(0, b - 2)...min(nb - 1, b + 2) { ref = max(ref, dIn[c]) }
            if dOut[b] > 2 * ref + 0.01 { clicks += 1 }
        }
        let maxDiffRatio = Double(B2Support.maxAbsDiff(y[...]) / max(1e-9, B2Support.maxAbsDiff(x[...])))
        let peakIn = x.map { abs($0) }.max() ?? 0, peakOut = y.map { abs($0) }.max() ?? 0
        let peakGain = 20 * log10(Double(peakOut) / Double(max(peakIn, 1e-9)))

        let r = Report(before: mean(eb), after: mean(ea), afterVsExpected: mean(ee), measured: ea.count,
                       clickBlocks: clicks, maxDiffRatio: maxDiffRatio, peakGainDb: peakGain, seconds: dt)
        B2Support.log("[B2] \(label)：测到 \(r.measured)/\(analysis.notes.count) 个音；音符中心与目标的平均偏差 修音前 "
              + "\(String(format: "%.1f", r.before)) 音分 → 修音后 \(String(format: "%.1f", r.after)) 音分"
              + "（与预期修正后中心偏差 \(String(format: "%.1f", r.afterVsExpected)) 音分）；"
              + "疑似爆音块 \(clicks)，最大相邻差比 \(String(format: "%.2f", maxDiffRatio))，峰值变化 \(String(format: "%+.2f", peakGain)) dB，"
              + "渲染耗时 \(String(format: "%.2f", dt)) s")
        if let path = writeTo {
            B2Support.writeMono(y, sampleRate: fs, path: path)
            B2Support.log("[B2] 已写出 \(path)")
        }
        return r
    }

    func testFixtureFullCenter() throws {
        let (x, fs) = try loadVocal()
        let an = try loadFixtureAnalysis(x, fs)
        let s = PitchCorrectionSettings(key: an.detectedKey, centerAmount: 1, driftAmount: 0.5, breathReductionDb: 0)
        let r = evaluate(label: "PitchNet 参考分析 center=1 drift=0.5", x: x, fs: fs, analysis: an, settings: s,
                         writeTo: B2Support.outDir + "/Vocal-tuned-center1-drift05.wav")
        XCTAssertGreaterThan(r.measured, 200)
        XCTAssertLessThan(r.after, 10)
        XCTAssertLessThan(r.after, r.before)
        XCTAssertLessThan(r.peakGainDb, 1)
        XCTAssertLessThan(r.maxDiffRatio, 1.5)
        XCTAssertLessThan(r.clickBlocks, 5)
    }

    func testFixtureGentlePreset() throws {
        let (x, fs) = try loadVocal()
        let an = try loadFixtureAnalysis(x, fs)
        let s = PitchCorrectionSettings(key: an.detectedKey, centerAmount: 0.55, driftAmount: 0.14, breathReductionDb: 0)
        let r = evaluate(label: "PitchNet 参考分析 center=0.55 drift=0.14", x: x, fs: fs, analysis: an, settings: s,
                         writeTo: B2Support.outDir + "/Vocal-tuned-center055-drift014.wav")
        XCTAssertGreaterThan(r.measured, 200)
        XCTAssertLessThan(r.after, r.before)
        XCTAssertLessThan(r.afterVsExpected, 10)
        XCTAssertLessThan(r.peakGainDb, 1)
        XCTAssertLessThan(r.maxDiffRatio, 1.5)
        XCTAssertLessThan(r.clickBlocks, 5)
    }

    func testFixtureHardTune() throws {
        let (x, fs) = try loadVocal()
        let an = try loadFixtureAnalysis(x, fs)
        let s = PitchCorrectionSettings(key: an.detectedKey, style: .hard, hardRetuneMs: 10, breathReductionDb: 0)
        let r = evaluate(label: "PitchNet 参考分析 电音模式", x: x, fs: fs, analysis: an, settings: s,
                         writeTo: B2Support.outDir + "/Vocal-tuned-hard.wav")
        XCTAssertLessThan(r.after, 10)
        XCTAssertLessThan(r.peakGainDb, 1.5)
        XCTAssertLessThan(r.maxDiffRatio, 1.5)
    }

    /// 性能：95 秒人声修音渲染（release 下要求 < 1.5 s）
    func testRenderPerformance() throws {
        let (x, fs) = try loadVocal()
        let an = try loadFixtureAnalysis(x, fs)
        let s = PitchCorrectionSettings(key: an.detectedKey, centerAmount: 0.55, driftAmount: 0.14, breathReductionDb: 0)
        _ = VocalTuner.render(Array(x[0..<Int(fs * 5)]), sampleRate: fs, analysis: an, settings: s, edits: [:])
        let t0 = Date()
        let curve = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [:])
        let t1 = Date()
        let y = VocalTuner.render(x, sampleRate: fs, analysis: an, settings: s, edits: [:])
        let t2 = Date()
        XCTAssertEqual(y.count, x.count)
        XCTAssertEqual(curve.count, an.track.frameCount)
        let dCurve = t1.timeIntervalSince(t0), dRender = t2.timeIntervalSince(t1)
        #if DEBUG
        let mode = "debug"
        #else
        let mode = "release"
        #endif
        B2Support.log("[B2] 性能（\(mode)）：\(String(format: "%.1f", Double(x.count) / fs)) 秒人声，修音曲线 \(String(format: "%.1f", dCurve * 1000)) ms，"
              + "完整渲染 \(String(format: "%.3f", dRender)) s")
        #if !DEBUG
        XCTAssertLessThan(dRender, 1.5)
        #endif
    }

    /// B1 的分析器完成后，用真实分析结果再跑一遍
    func testWithVocalAnalyzer() throws {
        let (x, fs) = try loadVocal()
        let probe = PitchDetector.analyze(Array(x[0..<min(x.count, Int(fs * 30))]), sampleRate: fs)
        guard probe.frequencies.contains(where: { $0 > 0 }) else { throw XCTSkip("PitchDetector 还是桩实现") }
        let t0 = Date()
        let an = VocalAnalyzer.analyze(x, sampleRate: fs)
        B2Support.log("[B2] VocalAnalyzer：\(an.notes.count) 个音，调性 \(an.detectedKey.displayName)，换气 \(an.breaths.count) 处，"
              + "耗时 \(String(format: "%.2f", Date().timeIntervalSince(t0))) s")
        guard an.notes.count > 20 else { throw XCTSkip("NoteSegmenter 还没完成（只有 \(an.notes.count) 个音）") }
        let s1 = PitchCorrectionSettings(key: an.detectedKey, centerAmount: 1, driftAmount: 0.5, breathReductionDb: 0)
        let r1 = evaluate(label: "VocalAnalyzer 分析 center=1 drift=0.5", x: x, fs: fs, analysis: an, settings: s1,
                          writeTo: B2Support.outDir + "/Vocal-tuned-analyzer-center1.wav")
        XCTAssertLessThan(r1.after, 10)
        XCTAssertLessThan(r1.after, r1.before)
        XCTAssertLessThan(r1.peakGainDb, 1)
        XCTAssertLessThan(r1.maxDiffRatio, 1.5)
        // 用 B1 的检测器重新测量修音结果（与分析同一口径）
        let y1 = VocalTuner.render(x, sampleRate: fs, analysis: an, settings: s1, edits: [:])
        let m1 = measureWithDetector(original: an, tuned: y1, fs: fs, settings: s1)
        B2Support.log("[B2] VocalAnalyzer 分析 center=1 drift=0.5，用 PitchDetector 重新测量：\(m1.count) 个音，"
              + "修音前 \(String(format: "%.1f", m1.before)) 音分 → 修音后 \(String(format: "%.1f", m1.after)) 音分"
              + "（与预期修正后中心偏差 \(String(format: "%.1f", m1.afterVsExpected)) 音分）")
        XCTAssertLessThan(m1.after, 10)
        XCTAssertLessThan(m1.after, m1.before)
        let s2 = PitchCorrectionSettings(key: an.detectedKey, centerAmount: 0.55, driftAmount: 0.14, breathReductionDb: 4)
        let r2 = evaluate(label: "VocalAnalyzer 分析 center=0.55 drift=0.14 换气-4dB", x: x, fs: fs, analysis: an, settings: s2,
                          writeTo: B2Support.outDir + "/Vocal-tuned-analyzer-center055.wav")
        XCTAssertLessThan(r2.after, r2.before)
        XCTAssertLessThan(r2.peakGainDb, 1)
        let y2 = VocalTuner.render(x, sampleRate: fs, analysis: an, settings: s2, edits: [:])
        let m2 = measureWithDetector(original: an, tuned: y2, fs: fs, settings: s2)
        B2Support.log("[B2] VocalAnalyzer 分析 center=0.55 drift=0.14，用 PitchDetector 重新测量：修音前 \(String(format: "%.1f", m2.before)) 音分 → "
              + "修音后 \(String(format: "%.1f", m2.after)) 音分（与预期修正后中心偏差 \(String(format: "%.1f", m2.afterVsExpected)) 音分）")
        XCTAssertLessThan(m2.after, m2.before)
        XCTAssertLessThan(m2.afterVsExpected, 10)
    }

    /// 用 PitchDetector 重新检测修音结果；每个音取“原轨迹与新轨迹都有声”的帧的中位数
    func measureWithDetector(original an: VocalAnalysis, tuned y: [Float], fs: Double, settings: PitchCorrectionSettings)
        -> (before: Double, after: Double, afterVsExpected: Double, count: Int) {
        let tr = PitchDetector.analyze(y, sampleRate: fs)
        var eb: [Double] = [], ea: [Double] = [], ee: [Double] = []
        for note in an.notes {
            var mb: [Double] = [], ma: [Double] = []
            for i in note.frameRange where i < tr.frameCount && an.track.isVoiced(i) && tr.isVoiced(i) {
                let a = PitchMath.hzToMidi(Double(an.track.frequencies[i])), b = PitchMath.hzToMidi(Double(tr.frequencies[i]))
                guard abs(a - b) < 6 else { continue }
                mb.append(a); ma.append(b)
            }
            guard mb.count >= 3 else { continue }
            let target = PitchCorrector.noteTarget(note, settings: settings, edit: nil)
            let expected = PitchCorrector.correctedCenter(note, settings: settings, edit: nil)
            let before = B2Support.median(mb), after = B2Support.median(ma)
            eb.append(abs(before - target) * 100)
            ea.append(abs(after - target) * 100)
            ee.append(abs(after - (expected + before - note.detectedMidi)) * 100)
        }
        let mean: ([Double]) -> Double = { $0.isEmpty ? .nan : $0.reduce(0, +) / Double($0.count) }
        return (mean(eb), mean(ea), mean(ee), ea.count)
    }
}
