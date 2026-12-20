import XCTest
import VocalPitch

/// 【R2】修音听感相关的回归测试（真实人声 Vocal.wav 的前 30 秒；素材不存在时跳过）：
/// - 手动把音拖高/拖低 3、7 个半音后，音高落在目标上，而且音量和原来一样（以前拖高 7 个半音会小约 4 dB）；
/// - A4 基准改成 432 时，修音后的音落在 432 的半音格上（分析结果按 440 切音符也一样）。
final class R2_TuningQualityTests: XCTestCase {
    struct Clip {
        let x: [Float]
        let fs: Double
        let an: VocalAnalysis
    }

    private static var cached: Clip?

    private func clip() throws -> Clip {
        if let c = Self.cached { return c }
        guard let (all, fs) = B2Support.readMono(B2Support.workDir + "/Vocal.wav") else { throw XCTSkip("没有素材") }
        let x = Array(all[0..<min(all.count, Int(30 * fs))])
        let c = Clip(x: x, fs: fs, an: VocalAnalyzer.analyze(x, sampleRate: fs))
        Self.cached = c
        return c
    }

    /// 时长 ≥ 0.35 s、几乎全有声、彼此隔开的音
    private func pickNotes(_ an: VocalAnalysis, fs: Double) -> [Note] {
        let hop = an.track.hopSize
        var picks: [Note] = []
        var lastEnd = -1000
        for note in an.notes {
            let len = note.endFrame - note.startFrame
            let dur = Double(len * hop) / fs
            let voiced = note.frameRange.filter { an.track.isVoiced($0) }.count
            guard dur >= 0.35, Double(voiced) / Double(len) > 0.85, note.startFrame - lastEnd > Int(0.3 * fs / Double(hop)) else { continue }
            picks.append(note)
            lastEnd = note.endFrame
        }
        return picks
    }

    private func rmsDb(_ v: ArraySlice<Float>) -> Double {
        var s = 0.0
        for x in v { s += Double(x) * Double(x) }
        return 10 * log10(max(1e-20, s / Double(max(1, v.count))))
    }

    func testDraggedNotesKeepPitchAndLoudness() throws {
        let c = try clip()
        let picks = pickNotes(c.an, fs: c.fs)
        XCTAssertGreaterThanOrEqual(picks.count, 8)
        let hop = c.an.track.hopSize
        let settings = PitchCorrectionSettings(key: c.an.detectedKey, centerAmount: 0.55, driftAmount: 0.14, breathReductionDb: 0)
        for shift in [7.0, -7.0, 3.0, -3.0] {
            var edits: [Int: NoteEdit] = [:]
            for n in picks { edits[n.id] = NoteEdit(targetMidi: n.detectedMidi.rounded() + shift) }
            let y = VocalTuner.render(c.x, sampleRate: c.fs, analysis: c.an, settings: settings, edits: edits)
            XCTAssertEqual(y.count, c.x.count)
            XCTAssertFalse(y.contains { !$0.isFinite })
            let tr = PitchDetector.analyze(y, sampleRate: c.fs)
            var pitchErr: [Double] = [], levelDiff: [Double] = []
            for n in picks {
                let len = n.endFrame - n.startFrame
                let a = n.startFrame + len / 5, b = n.endFrame - len / 5
                var m: [Double] = []
                for i in a..<b where tr.isVoiced(i) { m.append(PitchMath.hzToMidi(Double(tr.frequencies[i]))) }
                if m.count >= 3 { pitchErr.append(abs(B2Support.median(m) - (n.detectedMidi.rounded() + shift)) * 100) }
                let s0 = a * hop, s1 = min(c.x.count, b * hop)
                levelDiff.append(rmsDb(y[s0..<s1]) - rmsDb(c.x[s0..<s1]))
            }
            let medErr = B2Support.median(pitchErr)
            let medLevel = B2Support.median(levelDiff)
            let worstLevel = levelDiff.map { abs($0) }.max() ?? 0
            B2Support.log("[R2] 拖动 \(shift > 0 ? "+" : "")\(Int(shift)) 个半音：\(picks.count) 个音，音高与目标偏差中位 \(String(format: "%.1f", medErr)) 音分，"
                + "电平变化中位 \(String(format: "%+.2f", medLevel)) dB，最大 \(String(format: "%.2f", worstLevel)) dB")
            XCTAssertLessThan(medErr, 10, "拖动 \(shift) 半音后音高没对准")
            XCTAssertLessThan(abs(medLevel), 0.5, "拖动 \(shift) 半音后音量变了")
            XCTAssertLessThan(worstLevel, 1.5, "拖动 \(shift) 半音后有的音音量变化太大")
        }
    }

    func testA4At432LandsOn432Grid() throws {
        let c = try clip()
        let a4 = 432.0
        let off = 12 * log2(440 / a4)
        let settings = PitchCorrectionSettings(key: c.an.detectedKey, referenceA4: a4, centerAmount: 1, driftAmount: 0.14, breathReductionDb: 0)
        // 分析结果按 440 切音符（导入时就是这样），修音时 referenceA4 = 432
        let y = VocalTuner.render(c.x, sampleRate: c.fs, analysis: c.an, settings: settings, edits: [:])
        let tr = PitchDetector.analyze(y, sampleRate: c.fs)
        var dev432: [Double] = [], dev440: [Double] = []
        for n in c.an.notes {
            let len = n.endFrame - n.startFrame
            guard len >= 30 else { continue }
            let a = n.startFrame + len / 5, b = n.endFrame - len / 5
            var m: [Double] = []
            for i in a..<b where tr.isVoiced(i) && c.an.track.isVoiced(i) { m.append(PitchMath.hzToMidi(Double(tr.frequencies[i]), a4: a4)) }
            guard m.count >= 5 else { continue }
            let med = B2Support.median(m)
            // 期望目标：音符中心换到 432 基准后最近的调内音
            let target = c.an.detectedKey.nearestScaleMidi(n.detectedMidi + off)
            dev432.append(abs(med - target) * 100)
            dev440.append(abs((med - off) - (med - off).rounded()) * 100)
        }
        let m432 = dev432.reduce(0, +) / Double(max(1, dev432.count))
        let m440 = dev440.reduce(0, +) / Double(max(1, dev440.count))
        B2Support.log("[R2] A4=432、居中 100%：\(dev432.count) 个音，与 432 半音格平均偏差 \(String(format: "%.1f", m432)) 音分（与 440 半音格 \(String(format: "%.1f", m440)) 音分）")
        XCTAssertGreaterThan(dev432.count, 30)
        XCTAssertLessThan(m432, 10)
        XCTAssertGreaterThan(m440, 20)
    }
}
