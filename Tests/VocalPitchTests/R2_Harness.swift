import XCTest
import VocalPitch

/// R2 的测量工具（不是回归测试）：只有设置环境变量 R2_HARNESS=1 时才运行，
/// 把多组修音结果写到系统临时目录的 XYZVocalStudioTests/r2/h/ 下，配合本机的 Python 脚本（不在仓库里）做共振峰、谐波噪声比等独立测量。
final class R2_Harness: XCTestCase {
    static let out = LocalTestAudio.scratchDir + "r2/h"

    func testDumpManualShifts() throws {
        guard ProcessInfo.processInfo.environment["R2_HARNESS"] == "1" else { throw XCTSkip("只在 R2_HARNESS=1 时运行") }
        guard let (x, fs) = B2Support.readMono(B2Support.workDir + "/Vocal.wav") else { throw XCTSkip("没有素材") }
        let an = VocalAnalyzer.analyze(x, sampleRate: fs)
        try? FileManager.default.createDirectory(atPath: Self.out, withIntermediateDirectories: true)
        let hop = an.track.hopSize
        // 选音：时长 ≥ 0.35 s、有声比例高；隔一个取一个（避免相邻两个都改）
        var picks: [Note] = []
        var lastEnd = -1000
        for note in an.notes {
            let dur = Double(note.endFrame - note.startFrame) * Double(hop) / fs
            var v = 0
            for i in note.frameRange where an.track.isVoiced(i) { v += 1 }
            guard dur >= 0.35, Double(v) / Double(note.endFrame - note.startFrame) > 0.85,
                  note.startFrame - lastEnd > Int(0.3 * fs / Double(hop)) else { continue }
            picks.append(note)
            lastEnd = note.endFrame
        }
        B2Support.log("[R2] 选了 \(picks.count) 个音")
        var settings = PitchCorrectionSettings(key: an.detectedKey, centerAmount: 0.55, driftAmount: 0.14, breathReductionDb: 0)
        var json: [String: Any] = [:]
        for shift in [1, -1, 3, -3, 7, -7, 12, -12] {
            var edits: [Int: NoteEdit] = [:]
            var list: [[String: Any]] = []
            for note in picks {
                let t = note.detectedMidi.rounded() + Double(shift)
                edits[note.id] = NoteEdit(targetMidi: t)
                list.append(["id": note.id, "start": Double(note.startFrame * hop) / fs, "end": Double(note.endFrame * hop) / fs,
                             "detected": note.detectedMidi, "target": t])
            }
            let t0 = Date()
            let y = VocalTuner.render(x, sampleRate: fs, analysis: an, settings: settings, edits: edits)
            let dt = Date().timeIntervalSince(t0)
            let path = Self.out + "/shift\(shift).wav"
            B2Support.writeMono(y, sampleRate: fs, path: path)
            // PitchDetector 重新测量：音符中段（去掉首尾 20%）的中位数
            let tr = PitchDetector.analyze(y, sampleRate: fs)
            var errs: [Double] = []
            var octaveErr = 0
            for (k, note) in picks.enumerated() {
                let len = note.endFrame - note.startFrame
                let a = note.startFrame + len / 5, b = note.endFrame - len / 5
                var m: [Double] = []
                for i in a..<b where tr.isVoiced(i) { m.append(PitchMath.hzToMidi(Double(tr.frequencies[i]))) }
                guard m.count >= 3 else { continue }
                let med = B2Support.median(m)
                let t = list[k]["target"] as! Double
                if abs(med - t) > 6 { octaveErr += 1; continue }
                errs.append(abs(med - t) * 100)
                list[k]["measured"] = med
            }
            let mean = errs.isEmpty ? .nan : errs.reduce(0, +) / Double(errs.count)
            let mx = errs.max() ?? .nan
            B2Support.log("[R2] 平移 \(shift) 半音：渲染 \(String(format: "%.2f", dt)) s，测到 \(errs.count)/\(picks.count)，"
                + "与目标平均偏差 \(String(format: "%.1f", mean)) 音分，最大 \(String(format: "%.1f", mx))，八度/大错 \(octaveErr)")
            json["shift\(shift)"] = list
        }
        // 颤音保留：center=1 drift=0 vibrato=1 / 0.5
        for vib in [1.0, 0.5] {
            settings = PitchCorrectionSettings(key: an.detectedKey, centerAmount: 1, driftAmount: 0, vibratoAmount: vib, breathReductionDb: 0)
            let y = VocalTuner.render(x, sampleRate: fs, analysis: an, settings: settings, edits: [:])
            B2Support.writeMono(y, sampleRate: fs, path: Self.out + "/vib\(vib).wav")
        }
        // 自动全曲 center 1 / hard
        settings = PitchCorrectionSettings(key: an.detectedKey, centerAmount: 1, driftAmount: 0.5, breathReductionDb: 0)
        B2Support.writeMono(VocalTuner.render(x, sampleRate: fs, analysis: an, settings: settings, edits: [:]),
                            sampleRate: fs, path: Self.out + "/auto_c1_d05.wav")
        var notesJ: [[String: Any]] = []
        for note in an.notes {
            notesJ.append(["id": note.id, "start": Double(note.startFrame * hop) / fs, "end": Double(note.endFrame * hop) / fs,
                           "detected": note.detectedMidi,
                           "target": PitchCorrector.noteTarget(note, settings: settings, edit: nil)])
        }
        json["notes"] = notesJ
        json["f0"] = an.track.frequencies.map { Double($0) }
        json["hop"] = Double(hop) / fs
        let data = try JSONSerialization.data(withJSONObject: json)
        try data.write(to: URL(fileURLWithPath: Self.out + "/info.json"))
    }
}

extension R2_Harness {
    /// 颤音、起音滑音保留：原声与修音后（PitchDetector 重测）的对比
    func testVibratoAndGlide() throws {
        guard ProcessInfo.processInfo.environment["R2_HARNESS"] == "1" else { throw XCTSkip("只在 R2_HARNESS=1 时运行") }
        guard let (x, fs) = B2Support.readMono(B2Support.workDir + "/Vocal.wav") else { throw XCTSkip("没有素材") }
        let an = VocalAnalyzer.analyze(x, sampleRate: fs)
        let hop = an.track.hopSize
        let frameRate = fs / Double(hop)
        for (label, s) in [("center1 drift0 vib1", PitchCorrectionSettings(key: an.detectedKey, centerAmount: 1, driftAmount: 0, vibratoAmount: 1, breathReductionDb: 0)),
                           ("center0.55 drift0.14 vib1", PitchCorrectionSettings(key: an.detectedKey, centerAmount: 0.55, driftAmount: 0.14, vibratoAmount: 1, breathReductionDb: 0)),
                           ("center1 drift0.5 vib1", PitchCorrectionSettings(key: an.detectedKey, centerAmount: 1, driftAmount: 0.5, vibratoAmount: 1, breathReductionDb: 0)),
                           ("center1 drift0 vib0.5", PitchCorrectionSettings(key: an.detectedKey, centerAmount: 1, driftAmount: 0, vibratoAmount: 0.5, breathReductionDb: 0))] {
            let y = VocalTuner.render(x, sampleRate: fs, analysis: an, settings: s, edits: [:])
            let tr = PitchDetector.analyze(y, sampleRate: fs)
            var ratios: [Double] = []
            var glideErr: [Double] = []
            var glideCount = 0
            for note in an.notes {
                let len = note.endFrame - note.startFrame
                guard Double(len) / frameRate >= 0.4 else { continue }
                var a: [Double] = [], b: [Double] = []
                var ok = true
                for i in note.frameRange {
                    guard an.track.isVoiced(i), tr.isVoiced(i) else { ok = false; break }
                    a.append(PitchMath.hzToMidi(Double(an.track.frequencies[i])))
                    b.append(PitchMath.hzToMidi(Double(tr.frequencies[i])))
                }
                guard ok else { continue }
                // 颤音：去掉 2.5 Hz 以下慢变化后的标准差（中段）
                func vibStd(_ v: [Double]) -> Double {
                    let lp = PitchCorrectorProbe.lowpass(v, frameRate: frameRate)
                    let k0 = v.count / 5, k1 = v.count - v.count / 5
                    var ss = 0.0
                    for k in k0..<k1 { ss += (v[k] - lp[k]) * (v[k] - lp[k]) }
                    return sqrt(ss / Double(k1 - k0))
                }
                let va = vibStd(a), vb = vibStd(b)
                if va > 0.12 { ratios.append(vb / va) }
                // 起音滑音：开头 60 ms 相对于 60–120 ms 中位数的形状
                let g = Int(0.06 * frameRate)
                guard a.count > 3 * g else { continue }
                let ra = B2Support.median(Array(a[g..<(2 * g)])), rb = B2Support.median(Array(b[g..<(2 * g)]))
                let depth = abs(a[0] - ra)
                guard depth > 0.5 else { continue }
                glideCount += 1
                var e = 0.0
                for k in 0..<g { e += abs((a[k] - ra) - (b[k] - rb)) }
                glideErr.append(e / Double(g) / depth)
            }
            ratios.sort(); glideErr.sort()
            let med = ratios.isEmpty ? .nan : ratios[ratios.count / 2]
            let gmed = glideErr.isEmpty ? .nan : glideErr[glideErr.count / 2]
            B2Support.log("[R2] \(label)：有颤音的音 \(ratios.count) 个，颤音幅度 修后/原 中位 \(String(format: "%.2f", med))"
                + "（10%: \(String(format: "%.2f", ratios.isEmpty ? .nan : ratios[ratios.count / 10]))，90%: \(String(format: "%.2f", ratios.isEmpty ? .nan : ratios[ratios.count * 9 / 10]))）；"
                + "起音滑音 \(glideCount) 个，形状相对误差中位 \(String(format: "%.2f", gmed))")
        }
    }
}

enum PitchCorrectorProbe {
    static func lowpass(_ v: [Double], frameRate: Double) -> [Double] {
        // 简单的零相位滑动平均（约 0.4 s）
        let h = Int(0.2 * frameRate)
        var out = v
        for i in 0..<v.count {
            let a = max(0, i - h), b = min(v.count - 1, i + h)
            var s = 0.0
            for j in a...b { s += v[j] }
            out[i] = s / Double(b - a + 1)
        }
        return out
    }
}

extension R2_Harness {
    /// 与 PitchNet 结果（Vocal-refined2.wav）同口径对比：PitchDetector 重测，每个音中段中位数与调内目标的偏差
    func testCompareWithPitchNet() throws {
        guard ProcessInfo.processInfo.environment["R2_HARNESS"] == "1" else { throw XCTSkip("只在 R2_HARNESS=1 时运行") }
        guard let (x, fs) = B2Support.readMono(B2Support.workDir + "/Vocal.wav"),
              let (pn, _) = B2Support.readMono(B2Support.workDir + "/Vocal-refined2.wav") else { throw XCTSkip("没有素材") }
        let an = VocalAnalyzer.analyze(x, sampleRate: fs)
        func score(_ y: [Float], _ label: String) {
            let tr = PitchDetector.analyze(y, sampleRate: fs)
            var errs: [Double] = []
            var within10 = 0, over25 = 0
            for note in an.notes {
                let len = note.endFrame - note.startFrame
                let a = note.startFrame + len / 5, b = note.endFrame - len / 5
                var m: [Double] = []
                for i in a..<b where tr.isVoiced(i) && an.track.isVoiced(i) { m.append(PitchMath.hzToMidi(Double(tr.frequencies[i]))) }
                guard m.count >= 3 else { continue }
                let med = B2Support.median(m)
                let t = an.detectedKey.nearestScaleMidi(note.detectedMidi)
                let e = abs(med - t) * 100
                guard e < 300 else { continue }
                errs.append(e)
                if e <= 10 { within10 += 1 }
                if e > 25 { over25 += 1 }
            }
            let mean = errs.reduce(0, +) / Double(max(1, errs.count))
            B2Support.log("[R2] \(label)：\(errs.count) 个音，与调内目标平均偏差 \(String(format: "%.1f", mean)) 音分，≤10 音分 \(within10)，>25 音分 \(over25)")
        }
        score(x, "原声")
        score(Array(pn.prefix(x.count)), "PitchNet refined2")
        for (c, d) in [(0.55, 0.14), (0.85, 0.14), (1.0, 0.14), (1.0, 0.5)] {
            let s = PitchCorrectionSettings(key: an.detectedKey, centerAmount: c, driftAmount: d, breathReductionDb: 0)
            score(VocalTuner.render(x, sampleRate: fs, analysis: an, settings: s, edits: [:]), "我们 center \(c) drift \(d)")
        }
        let h = PitchCorrectionSettings(key: an.detectedKey, style: .hard, hardRetuneMs: 10, breathReductionDb: 0)
        score(VocalTuner.render(x, sampleRate: fs, analysis: an, settings: h, edits: [:]), "我们 电音")
    }
}

extension R2_Harness {
    /// 只写音符（给本机的比对脚本用）
    func testDumpNotes() throws {
        guard ProcessInfo.processInfo.environment["R2_HARNESS"] == "1" else { throw XCTSkip("只在 R2_HARNESS=1 时运行") }
        guard let (x, fs) = B2Support.readMono(B2Support.workDir + "/Vocal.wav") else { throw XCTSkip("没有素材") }
        let an = VocalAnalyzer.analyze(x, sampleRate: fs)
        let hop = an.track.hopSize
        let s = PitchCorrectionSettings(key: an.detectedKey)
        var notesJ: [[String: Any]] = []
        for note in an.notes {
            notesJ.append(["id": note.id, "start": Double(note.startFrame * hop) / fs, "end": Double(note.endFrame * hop) / fs,
                           "detected": note.detectedMidi, "target": PitchCorrector.noteTarget(note, settings: s, edit: nil)])
        }
        let json: [String: Any] = ["notes": notesJ, "f0": an.track.frequencies.map { Double($0) }, "hop": Double(hop) / fs]
        try? FileManager.default.createDirectory(atPath: Self.out, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: URL(fileURLWithPath: Self.out + "/notes.json"))
        B2Support.log("[R2] 音符 \(an.notes.count)，调性 \(an.detectedKey.displayName)")
    }
}
