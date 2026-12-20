import Foundation

/// 波形概览：每 samplesPerBucket 个样本记一对 min/max，界面画波形用
public struct WaveformOverview: Sendable, Equatable {
    public var samplesPerBucket: Int
    public var mins: [Float]
    public var maxs: [Float]
    public var sampleRate: Double

    public init(samples: [Float], sampleRate: Double, samplesPerBucket: Int = 256) {
        let samplesPerBucket = max(1, samplesPerBucket)   // 0 会除以零
        self.samplesPerBucket = samplesPerBucket
        self.sampleRate = sampleRate
        let n = (samples.count + samplesPerBucket - 1) / samplesPerBucket
        var mins = [Float](repeating: 0, count: n)
        var maxs = [Float](repeating: 0, count: n)
        samples.withUnsafeBufferPointer { p in
            for b in 0..<n {
                let s = b * samplesPerBucket
                let e = min(samples.count, s + samplesPerBucket)
                var lo: Float = 0, hi: Float = 0
                for i in s..<e { let v = p[i]; if v < lo { lo = v }; if v > hi { hi = v } }
                mins[b] = lo; maxs[b] = hi
            }
        }
        self.mins = mins
        self.maxs = maxs
    }

    public var bucketCount: Int { mins.count }
    public var bucketDuration: Double { Double(samplesPerBucket) / sampleRate }
}
