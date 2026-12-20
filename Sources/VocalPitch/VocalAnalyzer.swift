import Foundation

// 【B1 负责】一站式分析：音高 → 音符 → 调性 → 换气 → 电平统计。progress 0...1。
// 进度分配：音高 0–0.8，音符 0.85，调性 0.88，换气 0.98，完成 1。

public enum VocalAnalyzer {
    public static func analyze(_ samples: [Float], sampleRate: Double, progress: ((Double) -> Void)? = nil) -> VocalAnalysis {
        let track = PitchDetector.analyze(samples, sampleRate: sampleRate, progress: progress.map { cb in
            { p in cb(min(0.8, max(0, p * 0.8))) }
        })
        progress?(0.8)
        let notes = NoteSegmenter.segment(track)
        progress?(0.85)
        let key = KeyDetector.detect(notes: notes, track: track)
        progress?(0.88)
        let breaths = BreathDetector.detect(samples: samples, sampleRate: sampleRate, track: track)
        progress?(0.98)
        let active = activeRMSDb(track: track, samples: samples)
        let peak = peakDb(samples)
        progress?(1)
        return VocalAnalysis(track: track, notes: notes, detectedKey: key, breaths: breaths,
                             activeRMSDb: active, peakDb: peak)
    }

    /// 有声帧 RMS 的能量平均（dB）。没有有声帧时退回整段 RMS；全静音为 −120。
    static func activeRMSDb(track: PitchTrack, samples: [Float]) -> Double {
        var acc = 0.0
        var count = 0
        for i in 0..<min(track.frameCount, track.rmsDb.count) where track.isVoiced(i) {
            acc += pow(10, Double(track.rmsDb[i]) / 10)
            count += 1
        }
        if count > 0 && acc > 0 {
            return max(-120, 10 * log10(acc / Double(count)))
        }
        guard !samples.isEmpty else { return -120 }
        var ss = 0.0
        for v in samples { ss += Double(v) * Double(v) }
        let ms = ss / Double(samples.count)
        return ms > 1e-12 ? max(-120, 10 * log10(ms)) : -120
    }

    /// 采样峰值（dBFS），静音为 −120
    static func peakDb(_ samples: [Float]) -> Double {
        var peak: Float = 0
        for v in samples {
            let a = abs(v)
            if a > peak { peak = a }
        }
        return peak > 1e-6 ? max(-120, 20 * log10(Double(peak))) : -120
    }
}
