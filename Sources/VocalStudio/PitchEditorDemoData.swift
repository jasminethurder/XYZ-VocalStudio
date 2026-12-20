import Foundation
import VocalCore
import VocalPitch

// 【E 负责】调试截图用的假数据：一段约 20 秒的降 A 大调旋律（带颤音、滑音、无声间隙、个别跑调的音），
// 以及从 PitchNet 参考分析（JSON）还原出的整首歌数据。只在 --snapshot 调试视图里用。

enum PitchEditorDemoData {
    private struct DemoNote {
        var start: Double
        var end: Double
        var midi: Double
        var cents: Double
        var scoop: Bool = false
        var gapAfter: Bool = false   // 和下一个音之间有一小段清辅音（曲线断开）
    }

    private struct LCG {
        var s: UInt64
        mutating func next() -> Double {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Double(s >> 11) / Double(1 << 53)
        }
        mutating func symmetric() -> Double { next() * 2 - 1 }
    }

    /// 约 20 秒、hop = 256 @ 44.1 kHz 的分析结果
    static func makeAnalysis() -> VocalAnalysis {
        let sr = 44100.0, hopSize = 256
        let hop = Double(hopSize) / sr
        let duration = 20.0
        let frameCount = Int(duration / hop)

        // 三个乐句 + 结尾（A♭ 大调：A♭ B♭ C D♭ E♭ F G）
        let phrases: [[DemoNote]] = [
            [
                DemoNote(start: 0.60, end: 0.95, midi: 63, cents: 8, scoop: true),
                DemoNote(start: 0.95, end: 1.30, midi: 65, cents: -12),
                DemoNote(start: 1.30, end: 1.95, midi: 68, cents: 5, gapAfter: true),
                DemoNote(start: 2.00, end: 2.35, midi: 68, cents: -31),
                DemoNote(start: 2.35, end: 2.75, midi: 70, cents: 10),
                DemoNote(start: 2.75, end: 3.55, midi: 72, cents: -36),
                DemoNote(start: 3.55, end: 3.95, midi: 70, cents: 6),
                DemoNote(start: 3.95, end: 5.60, midi: 68, cents: -9),
            ],
            [
                DemoNote(start: 6.60, end: 6.90, midi: 68, cents: 4, scoop: true),
                DemoNote(start: 6.90, end: 7.25, midi: 70, cents: -8),
                DemoNote(start: 7.25, end: 7.70, midi: 72, cents: 12),
                DemoNote(start: 7.70, end: 8.60, midi: 75, cents: -28, scoop: true),
                DemoNote(start: 8.60, end: 9.00, midi: 73, cents: 5, gapAfter: true),
                DemoNote(start: 9.06, end: 9.45, midi: 72, cents: -14),
                DemoNote(start: 9.45, end: 11.20, midi: 70, cents: 22),
            ],
            [
                DemoNote(start: 12.20, end: 12.55, midi: 65, cents: 3, scoop: true),
                DemoNote(start: 12.55, end: 12.95, midi: 68, cents: -6),
                DemoNote(start: 12.95, end: 13.40, midi: 67, cents: 33),
                DemoNote(start: 13.40, end: 13.80, midi: 65, cents: -9),
                DemoNote(start: 13.80, end: 14.30, midi: 63, cents: 11),
                DemoNote(start: 14.30, end: 14.70, midi: 65, cents: -20),
                DemoNote(start: 14.70, end: 17.20, midi: 68, cents: -12),
            ],
            [
                DemoNote(start: 18.00, end: 18.50, midi: 72, cents: -38, scoop: true),
                DemoNote(start: 18.50, end: 19.60, midi: 68, cents: 5),
            ],
        ]

        var rng = LCG(s: 20261219)
        var midi = [Double](repeating: .nan, count: frameCount)

        for phrase in phrases {
            guard let first = phrase.first, let last = phrase.last else { continue }
            let f0 = Int((first.start / hop).rounded())
            let f1 = min(frameCount, Int((last.end / hop).rounded()))
            // 阶梯 → 双向一阶平滑（音与音之间自然的滑音）
            var stair = [Double](repeating: 0, count: f1 - f0)
            for i in 0..<stair.count {
                let t = Double(f0 + i) * hop
                let n = phrase.last { $0.start <= t + 1e-9 } ?? first
                stair[i] = n.midi + n.cents / 100
            }
            let a = exp(-hop / 0.022)
            var y = stair[0]
            for i in 0..<stair.count { y = a * y + (1 - a) * stair[i]; stair[i] = y }
            y = stair[stair.count - 1]
            for i in stride(from: stair.count - 1, through: 0, by: -1) { y = a * y + (1 - a) * stair[i]; stair[i] = y }

            for (k, n) in phrase.enumerated() {
                let s = Int((n.start / hop).rounded()), e = min(frameCount, Int((n.end / hop).rounded()))
                let dur = n.end - n.start
                let driftAmp = 0.05 + 0.07 * rng.next()
                let driftPhase = rng.next() * 2 * .pi
                let trend = rng.symmetric() * 0.08
                let vibRate = 5.2 + rng.next() * 0.6
                let vibDepth = dur > 1.0 ? 0.20 + rng.next() * 0.08 : 0
                for f in s..<e {
                    let t = Double(f) * hop - n.start
                    var m = stair[f - f0]
                    m += driftAmp * sin(2 * .pi * 0.45 * t + driftPhase) + trend * (t / max(dur, 0.1) - 0.5)
                    if vibDepth > 0 {
                        let ramp = min(1, max(0, (t - 0.35) / 0.45))
                        m += vibDepth * ramp * sin(2 * .pi * vibRate * t)
                    }
                    if n.scoop { m -= 0.9 * exp(-t / 0.05) }
                    m += rng.symmetric() * 0.025
                    midi[f] = m
                }
                // 清辅音：曲线断开几帧
                if n.gapAfter, k + 1 < phrase.count {
                    let g0 = Int((n.end / hop).rounded()) - 1
                    for f in g0..<min(frameCount, g0 + 6) { midi[f] = .nan }
                }
            }
            // 乐句尾音轻微下滑
            let tail = min(frameCount, Int((last.end / hop).rounded()))
            for f in max(f0, tail - 10)..<tail where midi[f].isFinite {
                midi[f] -= Double(f - (tail - 10)) * 0.04
            }
        }

        var freqs = [Float](repeating: 0, count: frameCount)
        var conf = [Float](repeating: 0, count: frameCount)
        var rms = [Float](repeating: -72, count: frameCount)
        for i in 0..<frameCount where midi[i].isFinite {
            freqs[i] = Float(PitchMath.midiToHz(midi[i]))
            conf[i] = 0.92
            rms[i] = Float(-19 + 3 * sin(Double(i) * 0.013))
        }
        let track = PitchTrack(sampleRate: sr, hopSize: hopSize, frequencies: freqs, confidence: conf, rmsDb: rms)

        // 音符：起止帧 + 稳定部分（去掉开头 20%）的中位数
        var notes: [Note] = []
        for phrase in phrases {
            for n in phrase {
                let s = Int((n.start / hop).rounded()), e = min(frameCount, Int((n.end / hop).rounded()))
                let skip = (e - s) / 5
                let vals = (s + skip..<e).compactMap { midi[$0].isFinite ? midi[$0] : nil }.sorted()
                let med = vals.isEmpty ? n.midi : vals[vals.count / 2]
                notes.append(Note(id: notes.count, startFrame: s, endFrame: e, detectedMidi: med))
            }
        }
        let breaths = [
            BreathRegion(startSample: Int(5.9 * sr), endSample: Int(6.35 * sr), confidence: 0.8),
            BreathRegion(startSample: Int(11.5 * sr), endSample: Int(11.95 * sr), confidence: 0.85),
        ]
        return VocalAnalysis(track: track, notes: notes, detectedKey: MusicalKey(tonic: 8, scale: .major),
                             breaths: breaths, activeRMSDb: -19, peakDb: -4.5)
    }

    /// 从 PitchNet 参考分析（rawF0Hz、hopSeconds、notes[start,end,originalMidi]）还原成 hop = 256 的分析结果
    static func loadReference(path: String) -> VocalAnalysis? {
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = obj["rawF0Hz"] as? [Double],
              let refHop = obj["hopSeconds"] as? Double, refHop > 0,
              let rawNotes = obj["notes"] as? [[String: Any]] else { return nil }
        let sr = 44100.0, hopSize = 256
        let hop = Double(hopSize) / sr
        let total = Double(raw.count) * refHop
        let n = Int(total / hop)
        var freqs = [Float](repeating: 0, count: n)
        var conf = [Float](repeating: 0, count: n)
        var rms = [Float](repeating: -72, count: n)
        for i in 0..<n {
            let pos = Double(i) * hop / refHop
            let j = Int(pos)
            guard j < raw.count else { break }
            let a = raw[j], b = j + 1 < raw.count ? raw[j + 1] : 0
            var f = 0.0
            if a > 0 && b > 0 {
                let fr = pos - Double(j)
                f = exp(log(a) * (1 - fr) + log(b) * fr)
            } else if a > 0 && pos - Double(j) < 0.5 {
                f = a
            } else if b > 0 && pos - Double(j) >= 0.5 {
                f = b
            }
            if f > 0 { freqs[i] = Float(f); conf[i] = 0.9; rms[i] = -20 }
        }
        var notes: [Note] = []
        for r in rawNotes {
            guard let s = r["start"] as? Double, let e = r["end"] as? Double, let m = r["originalMidi"] as? Double else { continue }
            let sf = Int((s / hop).rounded()), ef = min(n, Int((e / hop).rounded()))
            guard ef > sf else { continue }
            notes.append(Note(id: notes.count, startFrame: sf, endFrame: ef, detectedMidi: m))
        }
        let track = PitchTrack(sampleRate: sr, hopSize: hopSize, frequencies: freqs, confidence: conf, rmsDb: rms)
        return VocalAnalysis(track: track, notes: notes, detectedKey: MusicalKey(tonic: 8, scale: .major),
                             breaths: [], activeRMSDb: -20, peakDb: -3)
    }

    /// 把分析结果装进 AppState，并摆出一个有代表性的编辑状态（选中两个音、一个音手动改过目标、一个音不修）
    @MainActor
    static func install(_ analysis: VocalAnalysis, into state: AppState, name: String, demoEdits: Bool) {
        var settings = PitchCorrectionSettings()
        settings.key = analysis.detectedKey
        settings.centerAmount = 0.55
        settings.driftAmount = 0.14
        let total = Double(analysis.track.frameCount) * analysis.track.frameDuration
        var project = Project(name: name, sampleRate: analysis.track.sampleRate, hasBacking: false, pitch: settings)
        if demoEdits, analysis.notes.count > 12 {
            // 第 6 个音（C5，偏低 36 音分）被手动拖到 D♭5；第 12 个音不修
            let n = analysis.notes[5]
            project.noteEdits[n.id] = NoteEdit(targetMidi: (n.detectedMidi + 1).rounded())
            project.noteEdits[analysis.notes[12].id] = NoteEdit(bypass: true)
        }
        state.project = project
        state.analysis = analysis
        state.correctedCurve = PitchCorrector.correctedMidiCurve(analysis: analysis, settings: settings, edits: project.noteEdits)
        if demoEdits, analysis.notes.count > 6 {
            state.selectedNoteIDs = [analysis.notes[3].id, analysis.notes[5].id]
        }
        state.transport.duration = total
        state.transport.currentTime = min(total, 4.6)
        state.transport.loopStart = min(total, 6.5)
        state.transport.loopEnd = min(total, 11.3)
        state.transport.loopEnabled = true
        state.visibleStart = 0
        state.visibleDuration = min(total, 12.5)
        let fit = PitchEditorView.pitchFit(for: analysis, state: state)
        state.visibleLowMidi = fit.low
        state.visibleHighMidi = fit.high
    }
}
