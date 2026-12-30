import Foundation

// 【B2 负责】离线渲染修音后的人声：换气减弱 →（启用时）按 PitchCorrector 曲线做 PSOLA。
// 修正量全为 0 的区域必须与原声逐样本一致（或误差 < -90 dB），避免“没修的地方也变了”。

public enum VocalTuner {
    /// 修正量小于这个值（半音）当作“不修”：0.5 音分
    static let minimumCorrection = 0.005

    public static func render(_ samples: [Float], sampleRate: Double, analysis: VocalAnalysis,
                              settings: PitchCorrectionSettings, edits: [Int: NoteEdit],
                              timing: TimingSettings? = nil) -> [Float] {
        let tuned = tunePitch(samples, sampleRate: sampleRate, analysis: analysis, settings: settings, edits: edits)
        guard let timing, timing.enabled, sampleRate.isFinite, sampleRate > 0 else { return tuned }
        let map = TimingMap(analysis: analysis, settings: timing, duration: Double(tuned.count) / sampleRate)
        return TimingRenderer.render(tuned, sampleRate: sampleRate, map: map)
    }

    private static func tunePitch(_ samples: [Float], sampleRate: Double, analysis: VocalAnalysis,
                                  settings: PitchCorrectionSettings, edits: [Int: NoteEdit]) -> [Float] {
        let breathed = BreathDetector.apply(samples, sampleRate: sampleRate, breaths: analysis.breaths,
                                            reductionDb: settings.breathReductionDb)
        guard settings.enabled, !samples.isEmpty else { return breathed }
        let targets = targetFrequencies(analysis: analysis, settings: settings, edits: edits)
        guard targets.contains(where: { $0 > 0 }) else { return breathed }
        return PSOLA.shift(breathed, sampleRate: sampleRate, track: analysis.track, targetHz: targets)
    }

    /// 每帧目标频率（Hz，0 = 不变），由 PitchCorrector 曲线换算
    public static func targetFrequencies(analysis: VocalAnalysis, settings: PitchCorrectionSettings, edits: [Int: NoteEdit]) -> [Float] {
        let track = analysis.track
        let n = track.frameCount
        var out = [Float](repeating: 0, count: n)
        guard settings.enabled, n > 0 else { return out }
        let curve = PitchCorrector.correctedMidiCurve(analysis: analysis, settings: settings, edits: edits)
        let a4 = PitchCorrector.sanitizedA4(settings.referenceA4)
        for i in 0..<min(n, curve.count) {
            let f = Double(track.frequencies[i])
            let c = Double(curve[i])
            guard f > 0, f.isFinite, c.isFinite else { continue }
            let p = PitchMath.hzToMidi(f, a4: a4)
            guard abs(c - p) >= minimumCorrection else { continue }
            out[i] = Float(PitchMath.midiToHz(c, a4: a4))
        }
        return out
    }
}
