import Foundation
import VocalCore
import VocalDSP
import VocalPitch

// 子命令：analyze / tune / measure / presets / compare

enum Commands {
    // MARK: analyze

    static func analyze(_ raw: [String]) throws {
        let args = try Args(raw, valueOptions: [], flagOptions: ["notes"])
        guard args.positional.count == 1 else { throw CLIError("用法：vocalcli analyze <vocal.wav> [--notes]", usage: true) }
        let url = try requireFile(args.positional[0])
        let t0 = now()
        let audio = try AudioFileIO.read(url)
        let mono = audio.mono()
        let t1 = now()
        let a = VocalAnalyzer.analyze(mono, sampleRate: audio.sampleRate)
        let t2 = now()
        let track = a.track
        let voiced = track.frequencies.reduce(0) { $0 + ($1 > 0 ? 1 : 0) }
        print("文件：\(url.lastPathComponent)")
        print("时长：\(Fmt.f(audio.duration, 3)) s（\(audio.frameCount) 帧，\(Int(audio.sampleRate)) Hz，\(audio.channelCount) 声道）")
        print("分析帧数：\(track.frameCount)（hop \(track.hopSize)）")
        print("有声比例：\(Fmt.f(track.frameCount > 0 ? Double(voiced) / Double(track.frameCount) * 100 : 0, 1))%")
        print("音符数：\(a.notes.count)")
        print("调性：\(a.detectedKey.displayName)（tonic=\(a.detectedKey.tonic), \(a.detectedKey.scale.rawValue)）")
        print("换气数：\(a.breaths.count)")
        print("activeRMS：\(Fmt.db(a.activeRMSDb)) dBFS，峰值：\(Fmt.db(a.peakDb)) dBFS，自动输入电平：\(Fmt.f(Project.autoInputTrimDb(activeRMSDb: a.activeRMSDb))) dB")
        print("耗时：读取 \(Fmt.secs(t1 - t0))，分析 \(Fmt.secs(t2 - t1))")
        if args.has("notes") {
            for n in a.notes {
                let t = track.time(ofFrame: n.startFrame)
                let d = Double(n.endFrame - n.startFrame) * track.frameDuration
                print(String(format: "  #%3d  %7.3f s  %5.3f s  %@ (%.2f)", n.id, t, d, PitchMath.noteName(Int(n.detectedMidi.rounded())), n.detectedMidi))
            }
        }
    }

    // MARK: tune

    static func tune(_ raw: [String]) throws {
        let args = try Args(raw, valueOptions: ["center", "drift", "key", "style", "breath", "vibrato", "a4", "edit"], flagOptions: [])
        guard args.positional.count == 2 else {
            throw CLIError("用法：vocalcli tune <vocal.wav> <out.wav> [--center 0.55] [--drift 0.14] [--key auto|Ab:major] [--style natural|hard] [--edit 音符编号:目标MIDI …]", usage: true)
        }
        let inURL = try requireFile(args.positional[0])
        let outURL = fileURL(args.positional[1])
        let t0 = now()
        let audio = try AudioFileIO.read(inURL)
        let mono = audio.mono()
        let sr = audio.sampleRate
        let t1 = now()
        var analysis = VocalAnalyzer.analyze(mono, sampleRate: sr)
        let t2 = now()

        // 默认沿用默认预设（温润贴耳）的修音参数：居中 0.55、稳定 0.14
        var s = PresetLibrary.defaultPreset.pitch
        s.key = try args.options["key"].flatMap { try parseKey($0) } ?? analysis.detectedKey
        if let v = try args.double("center") { s.centerAmount = min(max(v, 0), 1) }
        if let v = try args.double("drift") { s.driftAmount = min(max(v, 0), 1) }
        if let v = try args.double("breath") { s.breathReductionDb = min(max(v, 0), 18) }
        if let v = try args.double("vibrato") { s.vibratoAmount = min(max(v, 0), 1.5) }
        if let v = try args.double("a4") { s.referenceA4 = min(max(v, 430), 450) }
        if let st = args.options["style"] {
            guard let style = TuneStyle(rawValue: st.lowercased()) else { throw CLIError("--style 只能是 natural / hard") }
            s.style = style
        }
        // 分析按 A4 = 440 切音符；A4 基准改成别的值时，和应用一样（AppState.alignAnalysisToA4）先把音符中心换到
        // 该基准上，这样 --edit 的目标和应用里拖到的半音格是同一个意思
        let a4 = s.referenceA4.isFinite && s.referenceA4 > 100 && s.referenceA4 < 1000 ? s.referenceA4 : 440
        let basisShift = 12 * log2(440 / a4)
        if abs(basisShift) > 1e-12 {
            for i in analysis.notes.indices { analysis.notes[i].detectedMidi += basisShift }
        }
        let edits = try parseNoteEdits(args.all("edit"), notes: analysis.notes)
        let tuned = VocalTuner.render(mono, sampleRate: sr, analysis: analysis, settings: s, edits: edits)
        let t3 = now()
        let format = AudioFileIO.exportFormat(forExtension: outURL.pathExtension)
        try AudioFileIO.write(AudioData(mono: tuned, sampleRate: sr), to: outURL, format: format)
        let t4 = now()

        // 修音前后：每个音符中段（去掉头尾 20%）的音高中位数与目标的偏差
        let afterTrack = PitchDetector.analyze(tuned, sampleRate: sr)
        let stats = TuneStats.compute(analysis: analysis, settings: s, edits: edits, before: analysis.track, after: afterTrack)
        print("调性：\(s.key.displayName)，风格：\(s.style.displayName)，居中 \(Fmt.f(s.centerAmount)) 稳定 \(Fmt.f(s.driftAmount))")
        print("音符数：\(analysis.notes.count)（参与统计 \(stats.count)）")
        print("修音前 音符中心与目标平均偏差：\(Fmt.f(stats.beforeCents, 1)) 音分")
        print("修音后 音符中心与目标平均偏差：\(Fmt.f(stats.afterCents, 1)) 音分")
        print("修音后 与预期中心（居中 \(Fmt.f(s.centerAmount))）的平均偏差：\(Fmt.f(stats.afterVsExpectedCents, 1)) 音分")
        if !edits.isEmpty {
            print("手动移调 \(edits.count) 个音（修音后实测 = 音符中段的音高中位数）：")
            var errSum = 0.0, errCount = 0
            for note in analysis.notes where edits[note.id] != nil {
                let target = edits[note.id]?.targetMidi ?? note.detectedMidi
                let measured = TuneStats.noteMedian(afterTrack, note, a4: a4)
                let mText: String
                if let m = measured {
                    let err = (m - target) * 100
                    errSum += abs(err); errCount += 1
                    mText = "修音后实测 \(Fmt.f(m))（\(PitchMath.noteName(Int(min(max(m, -1000), 1000).rounded())))），与目标差 \(String(format: "%+.1f", err)) 音分"
                } else {
                    mText = "修音后没测到稳定的音高"
                }
                let head = String(format: "  #%-4d %7.3f s  原 %6.2f（%@）→ 目标 %6.2f（%@）  ", note.id,
                                  analysis.track.time(ofFrame: note.startFrame), note.detectedMidi,
                                  PitchMath.noteName(Int(note.detectedMidi.rounded())), target,
                                  PitchMath.noteName(Int(target.rounded())))
                print(head + mText)
            }
            if errCount > 0 { print("手动移调的音：修音后与目标平均偏差 \(Fmt.f(errSum / Double(errCount), 1)) 音分") }
        }
        print("最大相邻样本差：原声 \(Fmt.f(TuneStats.maxStep(mono), 4))，修音后 \(Fmt.f(TuneStats.maxStep(tuned), 4))")
        print("输出：\(outURL.path)")
        print("耗时：读取 \(Fmt.secs(t1 - t0))，分析 \(Fmt.secs(t2 - t1))，修音渲染 \(Fmt.secs(t3 - t2))，写文件 \(Fmt.secs(t4 - t3))")
    }

    // MARK: measure

    static func measure(_ raw: [String]) throws {
        let args = try Args(raw, valueOptions: [], flagOptions: [])
        guard args.positional.count >= 1 else { throw CLIError("用法：vocalcli measure <file> [更多文件…]", usage: true) }
        for path in args.positional {
            let url = try requireFile(path)
            let t0 = now()
            let audio = try AudioFileIO.read(url)
            let lufs = LoudnessMeter.integratedLUFS(Array(audio.channels.prefix(2)), sampleRate: audio.sampleRate)
            let tp = LoudnessMeter.truePeakDb(audio.channels, sampleRate: audio.sampleRate)
            let sp = LoudnessMeter.samplePeakDb(audio.channels)
            let t1 = now()
            print("文件：\(url.lastPathComponent)")
            print("  综合响度：\(Fmt.db(lufs)) LUFS")
            print("  真峰值：\(Fmt.db(tp)) dBTP")
            print("  采样峰值：\(Fmt.db(sp)) dBFS")
            print("  时长：\(Fmt.f(audio.duration, 3)) s（\(audio.frameCount) 帧，\(Int(audio.sampleRate)) Hz，\(audio.channelCount) 声道）")
            print("  耗时：\(Fmt.secs(t1 - t0))")
        }
    }

    // MARK: presets

    static func presets(_ raw: [String]) throws {
        let args = try Args(raw, valueOptions: ["export"], flagOptions: [])
        // --export <id>：把预设以 JSON 打印出来（可以改了再用 --preset-file 读入）
        if let id = args.options["export"] {
            let p = try findPreset(id)
            let e = JSONEncoder()
            e.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try e.encode(p), as: UTF8.self))
            return
        }
        for p in PresetLibrary.all() {
            let m = p.mix
            print("\(p.id)\t\(p.name)\(p.isBuiltIn ? "" : "（我的预设）")\(p.id == PresetLibrary.defaultPresetID ? "（默认）" : "")")
            print("    \(p.summary)")
            var parts: [String] = []
            parts.append("修音 \(p.pitch.style.displayName) 居中 \(Fmt.f(p.pitch.centerAmount)) 稳定 \(Fmt.f(p.pitch.driftAmount))")
            if m.vocal.reverb.enabled { parts.append("混响 \(Fmt.f(m.vocal.reverb.decaySeconds)) s / \(Fmt.f(m.vocal.reverb.levelDb, 1)) dB") }
            // 手改的预设文件里可能有离谱的大数，Int(...) 会崩溃，所以用 Fmt
            if m.vocal.delay.enabled { parts.append("延迟 \(Fmt.f(m.vocal.delay.leftMs, 0))/\(Fmt.f(m.vocal.delay.rightMs, 0)) ms") }
            parts.append("目标 \(Fmt.f(m.master.targetLUFS, 1)) LUFS / \(Fmt.f(m.master.ceilingDbTP, 1)) dBTP")
            print("    " + parts.joined(separator: "，"))
        }
    }

    // MARK: compare

    static func compare(_ raw: [String]) throws {
        let args = try Args(raw, valueOptions: [], flagOptions: [])
        guard args.positional.count == 2 else { throw CLIError("用法：vocalcli compare <a.wav> <b.wav>", usage: true) }
        let a = try AudioFileIO.read(try requireFile(args.positional[0]))
        let b = try AudioFileIO.read(try requireFile(args.positional[1]))
        let r = Similarity.compare(a, b)
        print("长度：\(a.frameCount) / \(b.frameCount) 帧，采样率 \(Int(a.sampleRate)) / \(Int(b.sampleRate)) Hz")
        print("相关系数（单声道）：\(Fmt.f(r.correlation, 4))")
        for (i, c) in r.channelCorrelations.enumerated() { print("相关系数（声道 \(i + 1)）：\(Fmt.f(c, 4))") }
        print("信噪比（以 a 为参照，b 最佳缩放 \(Fmt.f(r.bestGain, 3))）：\(Fmt.f(r.snrDb, 1)) dB")
        print("电平差（b − a，RMS）：\(Fmt.f(r.levelDiffDb, 2)) dB")
    }
}

// MARK: - 修音统计

enum TuneStats {
    struct Result { var count: Int; var beforeCents: Double; var afterCents: Double; var afterVsExpectedCents: Double }

    /// analysis 的音符中心要已经换到 settings.referenceA4 的基准上（tune 命令里做过，与 AppState.alignAnalysisToA4 一致）
    static func compute(analysis: VocalAnalysis, settings: PitchCorrectionSettings, edits: [Int: NoteEdit] = [:],
                        before: PitchTrack, after: PitchTrack) -> Result {
        var n = 0
        var sb = 0.0, sa = 0.0, se = 0.0
        let a4 = settings.referenceA4.isFinite && settings.referenceA4 > 100 && settings.referenceA4 < 1000 ? settings.referenceA4 : 440
        for note in analysis.notes {
            guard let mb = noteMedian(before, note, a4: a4),
                  let ma = noteMedian(after, note, a4: a4) else { continue }
            let edit = edits[note.id]
            let target = PitchCorrector.noteTarget(note, settings: settings, edit: edit)
            // 期望中心：在“中段中位数”上按居中比例往目标拉（电音、手动指定目标时 = 完全对准）
            let amount = PitchCorrector.effectiveCenterAmount(settings: settings, edit: edit)
            let expected = mb + amount * (target - mb)
            sb += abs(mb - target) * 100
            sa += abs(ma - target) * 100
            se += abs(ma - expected) * 100
            n += 1
        }
        guard n > 0 else { return Result(count: 0, beforeCents: 0, afterCents: 0, afterVsExpectedCents: 0) }
        return Result(count: n, beforeCents: sb / Double(n), afterCents: sa / Double(n), afterVsExpectedCents: se / Double(n))
    }

    /// 音符中段（去掉头尾各 20%）有声帧的 MIDI 中位数
    static func noteMedian(_ track: PitchTrack, _ note: Note, a4: Double) -> Double? {
        let len = note.endFrame - note.startFrame
        guard len >= 3 else { return nil }
        let s = note.startFrame + len / 5
        let e = note.endFrame - len / 5
        var v: [Double] = []
        for i in s..<max(s + 1, e) where i < track.frameCount {
            if let m = track.midi(atFrame: i, referenceA4: a4) { v.append(m) }
        }
        guard v.count >= 2 else { return nil }
        v.sort()
        return v[v.count / 2]
    }

    static func maxStep(_ x: [Float]) -> Double {
        guard x.count > 1 else { return 0 }
        var m: Float = 0
        x.withUnsafeBufferPointer { p in
            for i in 1..<p.count { let d = abs(p[i] - p[i - 1]); if d > m { m = d } }
        }
        return Double(m)
    }
}

// MARK: - 相似度

enum Similarity {
    struct Result { var correlation: Double; var channelCorrelations: [Double]; var snrDb: Double; var bestGain: Double; var levelDiffDb: Double }

    static func compare(_ a: AudioData, _ b0: AudioData) -> Result {
        let b = b0.sampleRate == a.sampleRate ? b0 : b0.resampled(to: a.sampleRate)
        let ma = a.mono(), mb = b.mono()
        let n = min(ma.count, mb.count)
        let corr = correlation(ma, mb, n)
        var chans: [Double] = []
        if a.channelCount >= 2 && b.channelCount >= 2 {
            for c in 0..<2 { chans.append(correlation(a.channels[c], b.channels[c], min(a.channels[c].count, b.channels[c].count))) }
        }
        var saa = 0.0, sbb = 0.0, sab = 0.0
        for i in 0..<n { let x = Double(ma[i]), y = Double(mb[i]); saa += x * x; sbb += y * y; sab += x * y }
        let g = sbb > 0 ? sab / sbb : 0
        var err = 0.0
        for i in 0..<n { let d = Double(ma[i]) - g * Double(mb[i]); err += d * d }
        let snr = err > 0 ? 10 * log10(saa / err) : 200
        let lev = (saa > 0 && sbb > 0) ? 10 * log10(sbb / saa) : 0
        return Result(correlation: corr, channelCorrelations: chans, snrDb: snr, bestGain: g, levelDiffDb: lev)
    }

    static func correlation(_ x: [Float], _ y: [Float], _ n: Int) -> Double {
        guard n > 1 else { return 0 }
        var sx = 0.0, sy = 0.0
        for i in 0..<n { sx += Double(x[i]); sy += Double(y[i]) }
        let mx = sx / Double(n), my = sy / Double(n)
        var sxy = 0.0, sxx = 0.0, syy = 0.0
        for i in 0..<n {
            let dx = Double(x[i]) - mx, dy = Double(y[i]) - my
            sxy += dx * dy; sxx += dx * dx; syy += dy * dy
        }
        guard sxx > 0, syy > 0 else { return 0 }
        return sxy / sqrt(sxx * syy)
    }
}

extension Commands {
    // MARK: tone

    static func tone(_ raw: [String]) throws {
        let args = try Args(raw, valueOptions: ["tilt"], flagOptions: [])
        guard args.positional.count == 1 else { throw CLIError("用法：vocalcli tone <vocal.wav> [--tilt dB]", usage: true) }
        let audio = try AudioFileIO.read(try requireFile(args.positional[0]))
        var mono = audio.mono()
        if let tilt = try args.double("tilt") {
            let f = BiquadFilter(.highShelf(frequency: 4000, q: 0.707, gainDb: tilt, sampleRate: audio.sampleRate))
            mono.withUnsafeMutableBufferPointer { f.process($0.baseAddress!, frameCount: $0.count) }
        }
        let analysis = VocalAnalyzer.analyze(mono, sampleRate: audio.sampleRate)
        let l = ToneMatch.ltas(mono, sampleRate: audio.sampleRate, activeRMSDb: analysis.activeRMSDb)
        let comp = ToneMatch.compensation(forLTAS: l)
        print("LTAS（相对 400 Hz–4 kHz）：")
        print(l.map { String(format: "%.2f", $0) }.joined(separator: ", "))
        print("补偿（dB）：")
        for (i, c) in ToneMatch.centers.enumerated() {
            print(String(format: "  %7.0f Hz  LTAS %7.2f  校准 %7.2f  补偿 %+5.2f", c, l[i], ToneMatch.calibrationLTAS[i], comp[i]))
        }
        let eq = PresetLibrary.defaultPreset.mix.vocal.eq
        let adj = ToneMatch.adjustedEQ(eq, compensation: comp, sampleRate: audio.sampleRate)
        print("默认预设 EQ → 修正后：")
        for (a, b) in zip(eq.bands, adj.bands) {
            print(String(format: "  %@ %6.0f Hz  %+5.1f → %+5.1f dB", a.label, a.frequency, a.gainDb, b.gainDb))
        }
        print(ToneMatch.isNegligible(comp) ? "音色与校准录音接近，几乎不用修正" : "需要修正")
    }
}
