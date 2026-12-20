import XCTest
import VocalPitch

final class B2_PitchCorrectorTests: XCTestCase {
    let fs = 44100.0
    let hop = 256
    var frameRate: Double { fs / Double(hop) }

    /// 由逐帧 MIDI（nan = 无声）构造分析结果
    func makeAnalysis(_ midi: [Double], notes: [(Int, Int)], key: MusicalKey = MusicalKey(tonic: 0, scale: .major)) -> VocalAnalysis {
        let f = midi.map { $0.isNaN ? Float(0) : Float(PitchMath.midiToHz($0)) }
        let tr = PitchTrack(sampleRate: fs, hopSize: hop, frequencies: f, confidence: f.map { $0 > 0 ? 1 : 0 },
                            rmsDb: f.map { $0 > 0 ? -12 : -120 })
        let ns = notes.enumerated().map { (i, r) -> Note in
            let vals = (r.0..<r.1).compactMap { midi[$0].isNaN ? nil : midi[$0] }.sorted()
            return Note(id: i, startFrame: r.0, endFrame: r.1, detectedMidi: vals[vals.count / 2])
        }
        return VocalAnalysis(track: tr, notes: ns, detectedKey: key, breaths: [], activeRMSDb: -20, peakDb: 0)
    }

    func frames(_ sec: Double) -> Int { Int(sec * frameRate) }

    /// 两个音：60.3（偏高 30 音分）带 5.5 Hz ±40 音分颤音、64.0 − 0.25 带缓慢漂移；中间 60 ms 滑音
    func twoNotes() -> (midi: [Double], notes: [(Int, Int)]) {
        let n = frames(2.4)
        var m = [Double](repeating: .nan, count: n)
        let a0 = frames(0.2), a1 = frames(1.0), b0 = frames(1.06), b1 = frames(2.1)
        for i in a0..<a1 {
            let t = Double(i - a0) / frameRate
            m[i] = 60.3 + 0.4 * sin(2 * .pi * 5.5 * t)
        }
        for i in a1..<b0 { m[i] = 60.3 + (63.75 - 60.3) * Double(i - a1) / Double(b0 - a1) }
        for i in b0..<b1 {
            let t = Double(i - b0) / frameRate
            m[i] = 63.75 + 0.3 * (t - 0.5)    // 1 秒内从 −15 到 +15 音分的漂移
        }
        return (m, [(a0, a1), (b0, b1)])
    }

    func testDisabledAndUnvoiced() {
        let (m, notes) = twoNotes()
        let an = makeAnalysis(m, notes: notes)
        var s = PitchCorrectionSettings(centerAmount: 1, driftAmount: 1)
        s.enabled = false
        let c = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [:])
        XCTAssertEqual(c.count, m.count)
        for i in 0..<m.count {
            if m[i].isNaN { XCTAssertTrue(c[i].isNaN) } else { XCTAssertEqual(Double(c[i]), m[i], accuracy: 1e-4) }
        }
        XCTAssertTrue(VocalTuner.targetFrequencies(analysis: an, settings: s, edits: [:]).allSatisfy { $0 == 0 })
        s.enabled = true
        let c2 = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [:])
        for i in 0..<m.count where m[i].isNaN { XCTAssertTrue(c2[i].isNaN) }
    }

    func testCenterPullsNoteToTargetAndKeepsVibrato() {
        let (m, notes) = twoNotes()
        let an = makeAnalysis(m, notes: notes)
        let s = PitchCorrectionSettings(key: MusicalKey(tonic: 0, scale: .major), centerAmount: 1, driftAmount: 0)
        let c = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [:])
        let n0 = an.notes[0]
        XCTAssertEqual(PitchCorrector.noteTarget(n0, settings: s, edit: nil), 60)
        // 音符中段：修正量恒定 = T − c，颤音原样保留
        let mid = (n0.startFrame + 20)..<(n0.endFrame - 20)
        for i in mid { XCTAssertEqual(Double(c[i]) - m[i], 60 - n0.detectedMidi, accuracy: 1e-3) }
        // 整个音的中位数 = 目标
        let corrected = n0.frameRange.map { Double(c[$0]) }.sorted()
        XCTAssertEqual(corrected[corrected.count / 2], 60, accuracy: 0.03)
        XCTAssertEqual(PitchCorrector.correctedCenter(n0, settings: s, edit: nil), 60, accuracy: 1e-9)
        // center = 0.5：修正量为一半
        let s2 = PitchCorrectionSettings(key: MusicalKey(tonic: 0, scale: .major), centerAmount: 0.5, driftAmount: 0)
        let c2 = PitchCorrector.correctedMidiCurve(analysis: an, settings: s2, edits: [:])
        let cc = PitchCorrector.correctedCenter(n0, settings: s2, edit: nil)
        for i in mid { XCTAssertEqual(Double(c2[i]) - m[i], cc - n0.detectedMidi, accuracy: 1e-3) }
    }

    func testDriftFlattensSlowWanderButKeepsVibrato() {
        let (m, notes) = twoNotes()
        let an = makeAnalysis(m, notes: notes)
        let s = PitchCorrectionSettings(key: MusicalKey(tonic: 0, scale: .major), centerAmount: 1, driftAmount: 1, preserveAttackMs: 50)
        let c = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [:])
        // 第二个音（漂移 ±15 音分）：中段被拉平到 64 附近
        let n1 = an.notes[1]
        let mid1 = (n1.startFrame + 30)..<(n1.endFrame - 30)
        let devs = mid1.map { abs(Double(c[$0]) - 64) }
        B2Support.log("[B2] 漂移修正后最大偏差 \(String(format: "%.1f", (devs.max() ?? 0) * 100)) 音分（原始 ±15 音分漂移）")
        XCTAssertLessThan(devs.max()!, 0.05)
        // 第一个音（颤音 ±40 音分）：颤音幅度基本保留
        let n0 = an.notes[0]
        let mid0 = (n0.startFrame + 30)..<(n0.endFrame - 30)
        let amp = (mid0.map { Double(c[$0]) }.max()! - mid0.map { Double(c[$0]) }.min()!) / 2
        B2Support.log("[B2] 漂移修正后颤音幅度 \(String(format: "%.1f", amp * 100)) 音分（原始 40 音分）")
        XCTAssertGreaterThan(amp, 0.33)
        XCTAssertLessThan(amp, 0.45)
    }

    func testVibratoAmountScalesVibrato() {
        let (m, notes) = twoNotes()
        let an = makeAnalysis(m, notes: notes)
        let n0 = an.notes[0]
        let mid0 = (n0.startFrame + 30)..<(n0.endFrame - 30)
        for (vib, expected) in [(0.0, 0.0), (0.5, 0.2), (1.5, 0.6)] {
            let s = PitchCorrectionSettings(key: MusicalKey(tonic: 0, scale: .major), centerAmount: 1, driftAmount: 0, vibratoAmount: vib)
            let c = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [:])
            let vals = mid0.map { Double(c[$0]) }
            let amp = (vals.max()! - vals.min()!) / 2
            B2Support.log("[B2] 颤音保留 \(vib)：颤音幅度 \(String(format: "%.1f", amp * 100)) 音分")
            XCTAssertEqual(amp, expected, accuracy: 0.07)
        }
    }

    func testAttackScoopIsPreserved() {
        // 一个音开头 60 ms 从 −80 音分滑上来
        let n = frames(1.2)
        var m = [Double](repeating: .nan, count: n)
        let s0 = frames(0.1), e0 = frames(1.0), scoop = frames(0.06)
        for i in s0..<e0 {
            let k = i - s0
            m[i] = 62.2 + (k < scoop ? -0.8 * (1 - Double(k) / Double(scoop)) : 0)
        }
        let an = makeAnalysis(m, notes: [(s0, e0)])
        let s = PitchCorrectionSettings(key: MusicalKey(tonic: 0, scale: .major), centerAmount: 1, driftAmount: 1, preserveAttackMs: 80)
        let c = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [:])
        // 起音第一帧：只有中心修正（−20 音分），滑音形状保留
        XCTAssertEqual(Double(c[s0]) - m[s0], 62 - 62.2, accuracy: 0.02)
        XCTAssertLessThan(Double(c[s0]), 61.5)
    }

    func testBypassAndManualTarget() {
        let (m, notes) = twoNotes()
        let an = makeAnalysis(m, notes: notes)
        let s = PitchCorrectionSettings(key: MusicalKey(tonic: 0, scale: .major), centerAmount: 1, driftAmount: 0.5, transitionMs: 80)
        // 第一个音不修
        let c = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [0: NoteEdit(bypass: true)])
        let n0 = an.notes[0], n1 = an.notes[1]
        for i in n0.frameRange { XCTAssertEqual(Double(c[i]), m[i], accuracy: 1e-4) }
        XCTAssertEqual(PitchCorrector.correctedCenter(n0, settings: s, edit: NoteEdit(bypass: true)), n0.detectedMidi)
        // 第二个音手动目标 65.3（没给居中量 → 完全对准）
        let edit = NoteEdit(targetMidi: 65.3)
        let c2 = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [1: edit])
        let mid = (n1.startFrame + 30)..<(n1.endFrame - 30)
        let vals = mid.map { Double(c2[$0]) }.sorted()
        XCTAssertEqual(vals[vals.count / 2], 65.3, accuracy: 0.03)
        XCTAssertEqual(PitchCorrector.correctedCenter(n1, settings: s, edit: edit), 65.3, accuracy: 1e-9)
        // 单独的居中量覆盖
        let c3 = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [1: NoteEdit(targetMidi: 65, centerAmount: 0.5, driftAmount: 0)])
        for i in mid { XCTAssertEqual(Double(c3[i]) - m[i], 0.5 * (65 - n1.detectedMidi), accuracy: 2e-3) }
    }

    /// 修正量在音符边界处连续（transitionMs 平滑），滑音帧做插值
    func testTransitionIsSmooth() {
        let (m, notes) = twoNotes()
        let an = makeAnalysis(m, notes: notes, key: MusicalKey(tonic: 1, scale: .major))   // 让两个音修正方向相反
        let s = PitchCorrectionSettings(key: MusicalKey(tonic: 1, scale: .major), centerAmount: 1, driftAmount: 0.3, transitionMs: 60)
        let c = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [:])
        var maxStep = 0.0
        var prev: Double? = nil
        for i in 0..<m.count where !m[i].isNaN {
            let d = Double(c[i]) - m[i]
            if let p = prev { maxStep = max(maxStep, abs(d - p)) }
            prev = d
        }
        let d0 = an.notes.map { PitchCorrector.correctedCenter($0, settings: s, edit: nil) - $0.detectedMidi }
        B2Support.log("[B2] 两音修正量 \(d0.map { String(format: "%.2f", $0) })，相邻帧修正量最大跳变 \(String(format: "%.3f", maxStep)) 半音")
        XCTAssertGreaterThan(abs(d0[1] - d0[0]), 0.4)
        XCTAssertLessThan(maxStep, 0.12)
    }

    func testHardModeSnapsAndRemovesVibrato() {
        let (m, notes) = twoNotes()
        let an = makeAnalysis(m, notes: notes)
        let s = PitchCorrectionSettings(key: MusicalKey(tonic: 0, scale: .major), centerAmount: 0.2, style: .hard, hardRetuneMs: 10)
        let c = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [:])
        let n0 = an.notes[0], n1 = an.notes[1]
        for i in (n0.startFrame + 10)..<(n0.endFrame - 10) { XCTAssertEqual(Double(c[i]), 60, accuracy: 0.01) }
        for i in (n1.startFrame + 10)..<(n1.endFrame - 10) { XCTAssertEqual(Double(c[i]), 64, accuracy: 0.01) }
        XCTAssertEqual(PitchCorrector.correctedCenter(n0, settings: s, edit: nil), 60, accuracy: 1e-9)
        // bypass 在电音模式下也严格不修
        let c2 = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [1: NoteEdit(bypass: true)])
        for i in n1.frameRange { XCTAssertEqual(Double(c2[i]), m[i], accuracy: 1e-4) }
    }

    func testTargetFrequencies() {
        let (m, notes) = twoNotes()
        let an = makeAnalysis(m, notes: notes)
        let s = PitchCorrectionSettings(key: MusicalKey(tonic: 0, scale: .major), centerAmount: 1, driftAmount: 0)
        let tf = VocalTuner.targetFrequencies(analysis: an, settings: s, edits: [:])
        let curve = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [:])
        XCTAssertEqual(tf.count, m.count)
        for i in 0..<m.count {
            if m[i].isNaN { XCTAssertEqual(tf[i], 0) } else {
                XCTAssertEqual(Double(tf[i]), PitchMath.midiToHz(Double(curve[i])), accuracy: 0.01)
            }
        }
        // 全部 bypass → 全 0
        let tf0 = VocalTuner.targetFrequencies(analysis: an, settings: s, edits: [0: NoteEdit(bypass: true), 1: NoteEdit(bypass: true)])
        XCTAssertTrue(tf0.allSatisfy { $0 == 0 })
    }

    /// 没修的地方渲染结果与原声逐样本一致
    func testRenderIsIdentityWhenNothingChanges() {
        let n = Int(fs * 1.5)
        let x = B2Support.saw(count: n, sampleRate: fs) { _ in 261.6 }
        let tr = B2Support.track(count: n, sampleRate: fs) { _ in 261.6 }
        let an = VocalAnalysis(track: tr, notes: [Note(id: 0, startFrame: 10, endFrame: tr.frameCount - 10, detectedMidi: 60)],
                               detectedKey: .chromatic, breaths: [], activeRMSDb: -20, peakDb: 0)
        var s = PitchCorrectionSettings(centerAmount: 1, driftAmount: 0.5, breathReductionDb: 0)
        let y = VocalTuner.render(x, sampleRate: fs, analysis: an, settings: s, edits: [:])
        XCTAssertLessThan(B2Support.errorDb(y[...], x[...]), -90)
        s.enabled = false
        XCTAssertEqual(VocalTuner.render(x, sampleRate: fs, analysis: an, settings: s, edits: [:]), x)
    }

    /// A4 基准 = 432：目标落在 432 基准的半音格上（音符按 440 或按 432 切都一样）
    func testReferenceA4() {
        let off = 12 * log2(440.0 / 432)
        let n = frames(1.2)
        var m440 = [Double](repeating: .nan, count: n)
        let s0 = frames(0.1), e0 = frames(1.1)
        for i in s0..<e0 { m440[i] = 60.2 - off + 0.1 * sin(Double(i) * 0.4) }   // 432 基准下 60.2
        var s = PitchCorrectionSettings(key: MusicalKey(tonic: 0, scale: .major), referenceA4: 432, centerAmount: 1, driftAmount: 0)
        let an440 = makeAnalysis(m440, notes: [(s0, e0)])
        var an432 = an440
        an432.notes[0].detectedMidi += off
        for an in [an440, an432] {
            let c = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [:])
            let vals = (s0..<e0).map { Double(c[$0]) }.sorted()
            XCTAssertEqual(vals[vals.count / 2], 60, accuracy: 0.02)
            let tf = VocalTuner.targetFrequencies(analysis: an, settings: s, edits: [:])
            let hz = (s0 + 20..<e0 - 20).map { Double(tf[$0]) / Double(an.track.frequencies[$0]) }
            // 修正量 = −20 音分
            XCTAssertEqual(1200 * log2(hz.sorted()[hz.count / 2]), -20, accuracy: 1)
        }
        s.referenceA4 = 440
        let c = PitchCorrector.correctedMidiCurve(analysis: an440, settings: s, edits: [:])
        let vals = (s0..<e0).map { Double(c[$0]) }.sorted()
        XCTAssertEqual(vals[vals.count / 2], 60, accuracy: 0.02)   // 440 基准下 59.88 → 60
    }

    /// 渲染顺序：先换气减弱（不修音时也做），修音关闭时其余部分原样
    func testRenderAppliesBreathReduction() {
        let n = Int(fs * 1.5)
        var x = B2Support.saw(count: n, sampleRate: fs) { _ in 220 }
        var rng = SystemRandomNumberGenerator()
        let b0 = Int(0.6 * fs), b1 = Int(0.9 * fs)
        for i in b0..<b1 { x[i] = Float.random(in: -0.05...0.05, using: &rng) }
        let tr = B2Support.track(count: n, sampleRate: fs) { i in (i >= b0 && i < b1) ? 0 : 220 }
        let an = VocalAnalysis(track: tr, notes: [], detectedKey: .chromatic,
                               breaths: [BreathRegion(startSample: b0, endSample: b1, confidence: 1)], activeRMSDb: -20, peakDb: 0)
        var s = PitchCorrectionSettings(enabled: false, breathReductionDb: 6)
        let y = VocalTuner.render(x, sampleRate: fs, analysis: an, settings: s, edits: [:])
        let mid = (b0 + Int(0.05 * fs))..<(b1 - Int(0.05 * fs))
        let gain = 20 * log10(B2Support.rms(y[mid]) / B2Support.rms(x[mid]))
        B2Support.log("[B2] 换气减弱 6 dB：换气段中部电平变化 \(String(format: "%.2f", gain)) dB")
        XCTAssertEqual(gain, -6, accuracy: 0.5)
        XCTAssertEqual(Array(y[0..<Int(0.5 * fs)]), Array(x[0..<Int(0.5 * fs)]))
        s.enabled = true
        let y2 = VocalTuner.render(x, sampleRate: fs, analysis: an, settings: s, edits: [:])
        XCTAssertEqual(y2, y)   // 没有音符 → 没有修音，只有换气减弱
    }

    /// 交互速度：一首歌 260 个音的曲线重算
    func testCurveSpeed() {
        let n = Int(95 * frameRate)
        var m = [Double](repeating: .nan, count: n)
        var notes: [(Int, Int)] = []
        var i = 20
        while i + 100 < n {
            let len = 40 + (i % 50)
            let base = 55 + Double((i / 7) % 12) + 0.2
            for k in 0..<len { m[i + k] = base + 0.3 * sin(Double(k) * 0.2) }
            notes.append((i, i + len))
            i += len + 15
        }
        let an = makeAnalysis(m, notes: notes)
        let s = PitchCorrectionSettings(centerAmount: 0.55, driftAmount: 0.14)
        let t0 = Date()
        let c = PitchCorrector.correctedMidiCurve(analysis: an, settings: s, edits: [:])
        let dt = Date().timeIntervalSince(t0)
        B2Support.log("[B2] 修音曲线：\(an.notes.count) 个音、\(n) 帧，耗时 \(String(format: "%.1f", dt * 1000)) ms")
        XCTAssertEqual(c.count, n)
        XCTAssertLessThan(dt, 0.5)
    }
}
