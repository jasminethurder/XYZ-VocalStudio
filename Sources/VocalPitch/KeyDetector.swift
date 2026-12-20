import Foundation

// 【B1 负责】调性识别：按音符时长加权的音级直方图 + Krumhansl–Kessler 大/小调模板相关，取最高者。
//
// 细节：
// - 先估计整体音准偏移（所有音符小数部分的加权圆周平均），比如整首都偏低 30 音分也能正确归到音级。
// - 每个音符的权重 = 时长 × 电平权重（太小声的音不那么重要）；离半音中间很近的音按距离分给两个相邻音级。
// - 关系大小调（如降 A 大调 / F 小调）用的音几乎一样，只靠模板容易混淆，所以再加一点“主音证据”：
//   乐句结尾的音（后面有 ≥ 0.3 s 的停顿）、最后一个音、最长的几个音落在主音上会加分。

public enum KeyDetector {
    static let majorProfile: [Double] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    static let minorProfile: [Double] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    public static func detect(notes: [Note], track: PitchTrack) -> MusicalKey {
        let r = ranked(notes: notes, track: track)
        guard let first = r.first, first.score > 0 else { return .chromatic }
        return first.key
    }

    /// 所有 24 个调按得分从高到低
    public static func ranked(notes: [Note], track: PitchTrack) -> [(key: MusicalKey, score: Double)] {
        let evidence = Evidence(notes: notes, track: track)
        var result: [(key: MusicalKey, score: Double)] = []
        result.reserveCapacity(24)
        for scale in [ScaleKind.major, .minor] {
            let profile = scale == .major ? majorProfile : minorProfile
            for tonic in 0..<12 {
                var score = 0.0
                if evidence.total > 0 {
                    // 模板旋转到这个主音
                    var rotated = [Double](repeating: 0, count: 12)
                    for pc in 0..<12 { rotated[(pc + tonic) % 12] = profile[pc] }
                    score = pearson(evidence.histogram, rotated)
                    score += 0.25 * evidence.tonicShare[tonic]
                }
                result.append((MusicalKey(tonic: tonic, scale: scale), score))
            }
        }
        result.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            // 分数相同（比如没有音符）时按 C 大调、C 小调……的固定顺序
            if a.key.tonic != b.key.tonic { return a.key.tonic < b.key.tonic }
            return a.key.scale == .major && b.key.scale != .major
        }
        return result
    }

    // MARK: - 统计

    struct Evidence {
        var histogram = [Double](repeating: 0, count: 12)
        /// 每个音级作为“主音证据”的占比（0...1）
        var tonicShare = [Double](repeating: 0, count: 12)
        var total = 0.0

        init(notes: [Note], track: PitchTrack) {
            var items: [(midi: Double, weight: Double, start: Int, end: Int)] = []
            if !notes.isEmpty {
                let levels = notes.map { KeyDetector.noteLevel($0, track) }
                let ref = levels.max() ?? 0
                for (k, n) in notes.enumerated() where n.endFrame > n.startFrame && n.detectedMidi.isFinite {
                    let dur = Double(n.endFrame - n.startFrame) * max(track.frameDuration, 1e-9)
                    // 比最响的音低 20 dB 时权重约 0.3
                    let lw = min(1, max(0.25, pow(10, (levels[k] - ref) / 40)))
                    items.append((n.detectedMidi, dur * lw, n.startFrame, n.endFrame))
                }
            } else {
                // 没有音符时退回逐帧统计
                for i in 0..<track.frameCount {
                    if let m = track.midi(atFrame: i) {
                        items.append((m, track.frameDuration, i, i + 1))
                    }
                }
            }
            guard !items.isEmpty else { return }

            // 整体音准偏移（−0.5...0.5 半音）
            var sx = 0.0, sy = 0.0
            for it in items {
                let a = 2 * Double.pi * (it.midi - floor(it.midi))
                sx += it.weight * cos(a)
                sy += it.weight * sin(a)
            }
            let offset = (sx == 0 && sy == 0) ? 0 : atan2(sy, sx) / (2 * Double.pi)

            for it in items {
                let m = it.midi - offset
                let nearest = m.rounded()
                let d = m - nearest
                let pc = KeyDetector.pitchClass(Int(nearest))
                let split = max(0, abs(d) - 0.25) * 2      // |d| ≤ 0.25 全给最近的音级
                histogram[pc] += it.weight * (1 - split)
                if split > 0 {
                    let other = KeyDetector.pitchClass(Int(nearest) + (d > 0 ? 1 : -1))
                    histogram[other] += it.weight * split
                }
                total += it.weight
            }

            // 主音证据：乐句结尾音、最后一个音、最长的音
            guard !notes.isEmpty else { return }
            var share = [Double](repeating: 0, count: 12)
            let pause = Int((0.3 / max(track.frameDuration, 1e-9)).rounded())
            let pcs = items.map { KeyDetector.pitchClass(Int(($0.midi - offset).rounded())) }
            for k in 0..<items.count {
                let isPhraseEnd = k == items.count - 1 || items[k + 1].start - items[k].end >= pause
                if isPhraseEnd { share[pcs[k]] += items[k].weight }
            }
            // 最后一个音额外算一份
            if let last = items.indices.last { share[pcs[last]] += items[last].weight }
            // 最长的 5 个音
            let longest = items.indices.sorted { items[$0].weight > items[$1].weight }.prefix(5)
            for k in longest { share[pcs[k]] += items[k].weight * 0.5 }
            let sum = share.reduce(0, +)
            if sum > 0 { tonicShare = share.map { $0 / sum } }
        }
    }

    static func pitchClass(_ midi: Int) -> Int { ((midi % 12) + 12) % 12 }

    /// 音符有声帧的平均电平（dB）
    static func noteLevel(_ n: Note, _ track: PitchTrack) -> Double {
        var acc = 0.0, cnt = 0
        let a = max(0, n.startFrame), b = min(track.frameCount, n.endFrame)
        if b > a {
            for i in a..<b where track.isVoiced(i) && i < track.rmsDb.count {
                acc += pow(10, Double(track.rmsDb[i]) / 10)
                cnt += 1
            }
        }
        return cnt > 0 ? 10 * log10(max(acc / Double(cnt), 1e-12)) : -120
    }

    static func pearson(_ x: [Double], _ y: [Double]) -> Double {
        let n = Double(x.count)
        let mx = x.reduce(0, +) / n, my = y.reduce(0, +) / n
        var sxy = 0.0, sxx = 0.0, syy = 0.0
        for i in 0..<x.count {
            let dx = x[i] - mx, dy = y[i] - my
            sxy += dx * dy
            sxx += dx * dx
            syy += dy * dy
        }
        guard sxx > 0, syy > 0 else { return 0 }
        return sxy / sqrt(sxx * syy)
    }
}
