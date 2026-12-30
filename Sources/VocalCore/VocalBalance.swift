import Foundation
import VocalPitch
import VocalDSP

/// 录音室及独立双轨导入的初始电平。保留人声效果器的工作电平，只改变伴奏输入增益。
public enum VocalBalance {
    public static let targetLeadLU = 2.5

    /// 在有歌声的同一时间窗比较两轨。用当前预设的声像、动态、混响和伴奏让位，
    /// 不经母带。取各窗口差值的中位数，避免前奏、空白和少数大峰值左右整首歌。
    public static func backingTrimDb(vocal: [Float], backing: AudioData, analysis: VocalAnalysis,
                                     settings: MixSettings) -> Double? {
        let track = analysis.track
        let sr = backing.sampleRate
        guard (8000...192000).contains(sr), track.sampleRate == sr, track.hopSize > 0,
              track.frameCount > 0, track.rmsDb.count == track.frameCount, analysis.activeRMSDb.isFinite,
              let left = backing.channels.first, let right = backing.channels.last else { return nil }
        let count = min(vocal.count, left.count, right.count)
        let window = 4 * Int((sr * 0.1).rounded())
        guard count >= window else { return nil }
        let gate = max(-70, analysis.activeRMSDb - 10)
        var windows = [Int]()
        for start in stride(from: 0, through: count - window, by: window) {
            let first = start / track.hopSize
            let end = min(track.frameCount, (start + window) / track.hopSize)
            guard first < end else { continue }
            var voiced = 0
            for k in first..<end where track.isVoiced(k) && Double(track.rmsDb[k]) >= gate {
                voiced += 1
            }
            if voiced * 3 >= end - first { windows.append(start) }
        }
        guard !windows.isEmpty else { return nil }

        // 最多取 24 个分散在演唱区域的窗口。多读前 200 ms，让压缩、让位等跟上歌声。
        let pre = window / 2
        let voice = VocalChainProcessor(sampleRate: sr, maxBlockSize: window + pre)
        let music = BackingProcessor(sampleRate: sr, maxBlockSize: window + pre)
        var neutral = settings.backing
        neutral.inputTrimDb = 0
        voice.update(settings.vocal)
        music.update(neutral)
        var differences = [Double]()
        let samples = min(24, windows.count)
        for i in 0..<samples {
            let start = windows[(2 * i + 1) * windows.count / (2 * samples)]
            let range = max(0, start - pre)..<(start + window)
            var vl = [Float](repeating: 0, count: range.count), vr = vl
            var bl = Array(left[range]), br = Array(right[range])
            voice.reset()
            music.reset()
            vocal.withUnsafeBufferPointer { buffer in
                voice.process(input: buffer.baseAddress! + range.lowerBound, outL: &vl, outR: &vr, frameCount: range.count)
            }
            music.process(left: &bl, right: &br, activity: voice.activity, frameCount: range.count)
            func loudness(_ l: [Float], _ r: [Float]) -> Double {
                LoudnessMeter.integratedLUFS([Array(l.suffix(window)), Array(r.suffix(window))], sampleRate: sr)
            }
            let v = loudness(vl, vr), b = loudness(bl, br)
            if v > -55 && b > -55 { differences.append(v - b) }
        }
        guard !differences.isEmpty else { return nil }
        differences.sort()
        let median = (differences[(differences.count - 1) / 2] + differences[differences.count / 2]) / 2
        // 伴奏原本就轻时不用把底噪推高。以 0.1 dB 为单位，与界面读数一致。
        return min(6, max(-24, ((median - targetLeadLU) * 10).rounded() / 10))
    }
}

public extension Project {
    /// 导入同一个混音中分离的两轨时，保留原本的配比。独立音源的电平没有这种关系。
    mutating func balanceImportedTracks(vocal: [Float], backing: AudioData?, analysis: VocalAnalysis) {
        guard !separated, let backing else { return }
        let trim = VocalBalance.backingTrimDb(vocal: vocal, backing: backing, analysis: analysis, settings: mix)
        mix.backing.inputTrimDb = trim ?? min(0, mix.vocal.inputTrimDb)
    }
}
