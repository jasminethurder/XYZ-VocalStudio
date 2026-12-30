import Foundation
import VocalCore
import VocalDSP
import VocalPitch

// 子命令：separate / render / process / inspect

enum PipelineCommands {
    // MARK: separate

    static func separate(_ raw: [String]) async throws {
        let args = try Args(raw, valueOptions: ["reference"], flagOptions: ["fast", "best"])
        guard args.positional.count == 2 else {
            throw CLIError("用法：vocalcli separate <mix> <outdir> [--fast] [--reference 参照人声.wav]", usage: true)
        }
        let inURL = try requireFile(args.positional[0])
        let outDir = fileURL(args.positional[1])
        guard let runtime = SeparationEngine.locateRuntime() else { throw SeparationError.runtimeNotFound }
        print("分离引擎：\(runtime.pythonPath)")
        print("模型：\(runtime.modelPath)")
        let quality: SeparationQuality = args.has("fast") ? .fast : .best
        print("质量：\(quality.displayName)（shifts=\(quality.shifts)）")

        let t0 = now()
        let mix = try AudioFileIO.read(inURL)
        let t1 = now()
        let result = try await runSeparation(mix, runtime: runtime, quality: quality)
        let t2 = now()
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let vURL = outDir.appendingPathComponent("vocals.wav")
        let bURL = outDir.appendingPathComponent("backing.wav")
        try AudioFileIO.writeWAV(result.vocals, to: vURL, bitDepth: .float32)
        try AudioFileIO.writeWAV(result.backing, to: bURL, bitDepth: .float32)
        let t3 = now()

        // 校验：人声 + 伴奏 是否精确还原原混音
        let st = mix.stereo()
        var maxErr: Float = 0
        for c in 0..<2 {
            for i in 0..<st.frameCount {
                let e = abs(result.vocals.channels[c][i] + result.backing.channels[c][i] - st.channels[c][i])
                if e > maxErr { maxErr = e }
            }
        }
        print("设备：\(result.device)")
        print("人声：\(vURL.path)")
        print("伴奏：\(bURL.path)")
        print("还原误差（人声+伴奏−原混音，最大）：\(Fmt.db(gainToDb(Double(maxErr)))) dBFS")
        print("耗时：读取 \(Fmt.secs(t1 - t0))，分离 \(Fmt.secs(t2 - t1))（音频 \(Fmt.f(mix.duration, 1)) s，\(Fmt.f(mix.duration / max(t2 - t1, 0.001), 2)) 倍速），写文件 \(Fmt.secs(t3 - t2))")
        if let ref = args.options["reference"] {
            let refAudio = try AudioFileIO.read(try requireFile(ref))
            let r = Similarity.compare(refAudio, result.vocals)
            print("与参照人声的相关系数：\(Fmt.f(r.correlation, 4))，信噪比 \(Fmt.f(r.snrDb, 1)) dB")
        }
    }

    struct SeparationOutput { var vocals: AudioData; var backing: AudioData; var device: String }

    static func runSeparation(_ mix: AudioData, runtime: SeparationRuntime, quality: SeparationQuality) async throws -> SeparationOutput {
        let printer = ProgressPrinter("分离进度", step: 0.05)
        let device = DeviceBox()
        let (v, b) = try await SeparationEngine.separate(mix, runtime: runtime, quality: quality,
                                                         progress: { printer.update($0) },
                                                         log: { line in
                                                             if line.hasPrefix("DEVICE ") { device.set(String(line.dropFirst(7))) }
                                                         })
        return SeparationOutput(vocals: v, backing: b, device: device.get())
    }

    final class DeviceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = "未知"
        func set(_ v: String) { lock.lock(); value = v; lock.unlock() }
        func get() -> String { lock.lock(); defer { lock.unlock() }; return value }
    }

    // MARK: render

    static func render(_ raw: [String]) throws {
        let args = try Args(raw, valueOptions: ["vocal", "backing", "preset", "preset-file", "content", "format", "keep"], flagOptions: ["no-tune", "no-tone-match"])
        guard args.positional.count == 1, let vocalPath = args.options["vocal"] else {
            throw CLIError("用法：vocalcli render --vocal <v.wav> [--backing <b.wav>] [--preset id] [--content full|vocal|dry|backing] [--keep 0:10-1:05,1:20-2:30] [--no-tune] <out.wav|out.m4a>", usage: true)
        }
        let outURL = fileURL(args.positional[0])
        let format = try parseFormat(args.options["format"], url: outURL)
        let content = try args.options["content"].map(parseContent) ?? .fullMix
        let preset = try findPreset(args.options["preset"], file: args.options["preset-file"])

        let t0 = now()
        let vocalAudio = try AudioFileIO.read(try requireFile(vocalPath)).upsampledForProcessing()
        let sr = vocalAudio.sampleRate
        var vocal = vocalAudio.mono()
        var backing: AudioData?
        if let bp = args.options["backing"] {
            // 与工程包一致：伴奏比人声长时给人声补静音，不截掉伴奏的尾奏
            let b = try AudioFileIO.read(try requireFile(bp)).stereo().resampled(to: sr)
            if b.frameCount > vocal.count { vocal += [Float](repeating: 0, count: b.frameCount - vocal.count) }
            backing = b.padded(to: vocal.count)
        }
        // 剪辑：只导出这些片段（原始录音里的时间），和应用里的拆分/删除一样（分析、修音仍按整首做）
        var clips: [TimelineClip]?
        if let k = args.options["keep"] {
            guard let ranges = TimelineEdit.parseRanges(k) else {
                throw CLIError("--keep 的格式不对：\(k)（例：--keep 0:10-1:05,1:20-2:30，单位秒或 分:秒）")
            }
            let total = Double(vocal.count) / sr
            // 整理时会丢掉录音以外的部分；一段都不剩时整理结果是 nil（= 整段），这里要报错而不是导出整段
            guard ranges.contains(where: { min($0.end, total) - max($0.start, 0) >= TimelineEdit.minClipSeconds }) else {
                throw CLIError("--keep 的范围不在录音里（录音长 \(Fmt.f(total, 1)) 秒）")
            }
            clips = TimelineEdit.normalized(ranges, duration: total)
        }
        let t1 = now()
        let analysis = VocalAnalyzer.analyze(vocal, sampleRate: sr)
        let t2 = now()
        var project = Project(name: outURL.deletingPathExtension().lastPathComponent, sampleRate: sr, hasBacking: backing != nil)
        project.applyAutoSettings(from: analysis)
        project.measureToneMatch(vocal: vocal, analysis: analysis)
        if args.has("no-tone-match") { project.toneMatch?.enabled = false }
        preset.apply(to: &project)
        project.balanceImportedTracks(vocal: vocal, backing: backing, analysis: analysis)

        let tuned: [Float]
        if args.has("no-tune") || (!project.pitch.enabled && project.timing?.enabled != true) {
            tuned = vocal
        } else {
            tuned = VocalTuner.render(vocal, sampleRate: sr, analysis: analysis, settings: project.pitch, edits: project.noteEdits, timing: project.timing)
        }
        let t3 = now()
        let edited = TimelineEdit.apply(vocal: tuned, backing: backing, clips: clips, sampleRate: sr)
        var renderVocal = edited.vocal
        let totalSeconds = Double(vocal.count) / sr
        if content == .tunedDryVocal && TimelineEdit.removesAudio(clips, duration: totalSeconds) { TimelineEdit.fadeEdges(&renderVocal) }
        let result = MixRenderer.render(vocal: renderVocal, backing: edited.backing, sampleRate: sr, settings: project.mix, content: content)
        let t4 = now()
        try AudioFileIO.write(result.audio, to: outURL, format: format)
        let t5 = now()

        print("预设：\(preset.name)（\(preset.id)），内容：\(content.displayName)")
        print("调性：\(project.pitch.key.displayName)，音符 \(analysis.notes.count) 个，输入电平 \(Fmt.f(project.mix.vocal.inputTrimDb)) dB")
        if let clips {
            let list = clips.map { "\(Fmt.f($0.start, 2))–\(Fmt.f($0.end, 2))" }.joined(separator: "，")
            print("剪辑：保留 \(clips.count) 段（\(list) 秒），成品 \(Fmt.f(TimelineEdit.keptDuration(clips, duration: totalSeconds), 2)) 秒（原 \(Fmt.f(totalSeconds, 2)) 秒）")
        }
        printResult(result, out: outURL, format: format)
        print("耗时：读取 \(Fmt.secs(t1 - t0))，分析 \(Fmt.secs(t2 - t1))，修音 \(Fmt.secs(t3 - t2))，混音渲染 \(Fmt.secs(t4 - t3))，写文件 \(Fmt.secs(t5 - t4))，合计 \(Fmt.secs(t5 - t0))")
    }

    static func printResult(_ r: RenderResult, out: URL, format: ExportFormat) {
        print("综合响度：\(Fmt.db(r.integratedLUFS)) LUFS")
        print("真峰值：\(Fmt.db(r.truePeakDb)) dBTP")
        print("响度补偿增益：\(Fmt.f(r.makeupGainDb)) dB")
        print("输出：\(out.path)（\(format.displayName)）")
    }

    // MARK: process

    static func process(_ raw: [String]) async throws {
        let args = try Args(raw, valueOptions: ["preset", "preset-file", "format"], flagOptions: ["fast", "vocal-only", "no-tone-match"])
        guard args.positional.count == 2 else {
            throw CLIError("用法：vocalcli process <mix> <outdir> [--preset id] [--fast] [--format wav24|wav16|wav32f|m4a] [--vocal-only]", usage: true)
        }
        let inURL = try requireFile(args.positional[0])
        let outDir = fileURL(args.positional[1])
        let preset = try findPreset(args.options["preset"], file: args.options["preset-file"])
        let quality: SeparationQuality = args.has("fast") ? .fast : .best
        let vocalOnly = args.has("vocal-only")
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let baseName = inURL.deletingPathExtension().lastPathComponent

        let t0 = now()
        let mix = try AudioFileIO.read(inURL).upsampledForProcessing()
        let sr = mix.sampleRate
        let t1 = now()
        print("读取：\(inURL.lastPathComponent)，\(Fmt.f(mix.duration, 3)) s，\(mix.frameCount) 帧，\(Int(sr)) Hz，\(mix.channelCount) 声道")

        // 1. 分离
        var vocals = mix
        var backing: AudioData?
        var device = "（不分离）"
        if !vocalOnly {
            guard let runtime = SeparationEngine.locateRuntime() else { throw SeparationError.runtimeNotFound }
            print("开始分离（\(quality.displayName)）…")
            let sep = try await runSeparation(mix, runtime: runtime, quality: quality)
            vocals = sep.vocals
            backing = sep.backing
            device = sep.device
        }
        let t2 = now()

        // 2. 建工程包
        let pkgURL = ProjectPackage.uniqueLocation(in: outDir, name: baseName)
        let project0 = Project(name: baseName, sampleRate: sr, hasBacking: backing != nil, separated: !vocalOnly,
                               sourceFileName: inURL.lastPathComponent)
        let loaded = try ProjectPackage.create(at: pkgURL, project: project0, vocal: vocals, backing: backing, sourceFile: inURL)
        let t3 = now()

        // 3. 分析（存缓存）
        let vocal = loaded.vocal.channels[0]
        let analysis = VocalAnalyzer.analyze(vocal, sampleRate: sr)
        try ProjectPackage.saveAnalysis(analysis, to: pkgURL)
        let t4 = now()

        // 4. 自动设置 + 预设
        var project = loaded.project
        project.applyAutoSettings(from: analysis)
        project.measureToneMatch(vocal: vocal, analysis: analysis)
        if args.has("no-tone-match") { project.toneMatch?.enabled = false }
        preset.apply(to: &project)
        project.modifiedAt = Date()
        try ProjectPackage.save(project, to: pkgURL)

        // 5. 修音
        let tuned = project.pitch.enabled || project.timing?.enabled == true
            ? VocalTuner.render(vocal, sampleRate: sr, analysis: analysis, settings: project.pitch, edits: project.noteEdits, timing: project.timing)
            : vocal
        let t5 = now()

        // 6. 混音渲染 + 导出
        let format = try parseFormat(args.options["format"] ?? "wav24", url: outDir)
        let printer = ProgressPrinter("渲染进度", step: 0.25)
        let result = MixRenderer.render(vocal: tuned, backing: loaded.backing, sampleRate: sr, settings: project.mix,
                                        content: .fullMix, progress: { printer.update($0) })
        let t6 = now()
        // 预设名（“我的预设”可以随便起名）里可能有 / 或 :，不能直接当文件名
        let safePreset = preset.name.map { "/:\\".contains($0) ? "-" : String($0) }.joined()
        let outURL = outDir.appendingPathComponent("\(baseName)-\(safePreset).\(format.fileExtension)")
        try AudioFileIO.write(result.audio, to: outURL, format: format)
        let t7 = now()

        print("分离设备：\(device)")
        print("调性：\(project.pitch.key.displayName)，音符 \(analysis.notes.count) 个，换气 \(analysis.breaths.count) 处，输入电平 \(Fmt.f(project.mix.vocal.inputTrimDb)) dB")
        print("预设：\(preset.name)（\(preset.id)）")
        printResult(result, out: outURL, format: format)
        print("耗时：读取 \(Fmt.secs(t1 - t0))，分离 \(Fmt.secs(t2 - t1))，建工程 \(Fmt.secs(t3 - t2))，分析 \(Fmt.secs(t4 - t3))，修音 \(Fmt.secs(t5 - t4))，混音 \(Fmt.secs(t6 - t5))，写文件 \(Fmt.secs(t7 - t6))，合计 \(Fmt.secs(t7 - t0))")
        print("工程包：\(pkgURL.path)")
    }

    // MARK: inspect（调试：各环节电平/增益衰减统计，用来校准预设）

    static func inspect(_ raw: [String]) throws {
        let args = try Args(raw, valueOptions: ["vocal", "backing", "preset", "preset-file", "trim", "dump-dry"], flagOptions: ["no-tune", "no-tone-match"])
        guard let vocalPath = args.options["vocal"] else {
            throw CLIError("用法：vocalcli inspect --vocal <v.wav> [--backing <b.wav>] [--preset id] [--trim dB]", usage: true)
        }
        let preset = try findPreset(args.options["preset"], file: args.options["preset-file"])
        let vocalAudio = try AudioFileIO.read(try requireFile(vocalPath))
        let sr = vocalAudio.sampleRate
        let vocal = vocalAudio.mono()
        var backing: AudioData?
        if let bp = args.options["backing"] {
            backing = try AudioFileIO.read(try requireFile(bp)).alignedStereo(sampleRate: sr, frames: vocal.count)
        }
        let analysis = VocalAnalyzer.analyze(vocal, sampleRate: sr)
        var project = Project(name: "inspect", sampleRate: sr, hasBacking: backing != nil)
        project.applyAutoSettings(from: analysis)
        project.measureToneMatch(vocal: vocal, analysis: analysis)
        if args.has("no-tone-match") { project.toneMatch?.enabled = false }
        if let t = try args.double("trim") { project.mix.vocal.inputTrimDb = t; project.mix.backing.inputTrimDb = t }
        preset.apply(to: &project)
        if args.options["trim"] == nil {
            project.balanceImportedTracks(vocal: vocal, backing: backing, analysis: analysis)
        }
        var settings = project.mix
        settings.master.limiterEnabled = false

        print("预设：\(preset.name)，activeRMS \(Fmt.db(analysis.activeRMSDb)) dBFS，输入电平 \(Fmt.f(settings.vocal.inputTrimDb)) dB")
        let meterStats = MeterStats.collect(vocal: vocal, backing: backing, sampleRate: sr, settings: settings)
        print(meterStats.description)

        // 分轨响度（补偿增益 0、限幅关闭）
        let full = MixRenderer.renderPass(vocal: vocal, backing: backing, sampleRate: sr, settings: settings, makeupDb: 0,
                                          vocalMuted: false, backingMuted: false, progress: nil)
        let vOnly = MixRenderer.renderPass(vocal: vocal, backing: backing, sampleRate: sr, settings: settings, makeupDb: 0,
                                           vocalMuted: false, backingMuted: true, progress: nil)
        let lf = LoudnessMeter.integratedLUFS(full, sampleRate: sr)
        let lv = LoudnessMeter.integratedLUFS(vOnly, sampleRate: sr)
        print("整体（补偿前）：\(Fmt.db(lf)) LUFS；人声（含效果）：\(Fmt.db(lv)) LUFS")
        if backing != nil {
            let bOnly = MixRenderer.renderPass(vocal: vocal, backing: backing, sampleRate: sr, settings: settings, makeupDb: 0,
                                               vocalMuted: true, backingMuted: false, progress: nil)
            let lb = LoudnessMeter.integratedLUFS(bOnly, sampleRate: sr)
            print("伴奏：\(Fmt.db(lb)) LUFS；人声 − 伴奏：\(Fmt.f(lv - lb)) LU")
        }
        // 干/湿：关掉三个空间效果再渲染一次人声，差值就是湿声
        var dry = settings
        dry.vocal.room.enabled = false
        dry.vocal.reverb.enabled = false
        dry.vocal.delay.enabled = false
        let vDry = MixRenderer.renderPass(vocal: vocal, backing: nil, sampleRate: sr, settings: dry, makeupDb: 0,
                                          vocalMuted: false, backingMuted: true, progress: nil)
        let vWet = MixRenderer.renderPass(vocal: vocal, backing: nil, sampleRate: sr, settings: settings, makeupDb: 0,
                                          vocalMuted: false, backingMuted: true, progress: nil)
        if let dump = args.options["dump-dry"] {
            try AudioFileIO.writeWAV(AudioData(mono: vDry[0], sampleRate: sr), to: fileURL(dump), bitDepth: .float32)
        }
        var wetEnergy = 0.0, dryEnergy = 0.0
        for c in 0..<2 {
            for i in 0..<vDry[c].count {
                let d = Double(vDry[c][i]); let w = Double(vWet[c][i]) - d
                dryEnergy += d * d; wetEnergy += w * w
            }
        }
        print("人声干声：\(Fmt.db(LoudnessMeter.integratedLUFS(vDry, sampleRate: sr))) LUFS；湿声/干声（RMS）：\(Fmt.f(10 * log10(max(wetEnergy, 1e-20) / max(dryEnergy, 1e-20)), 1)) dB")
    }
}

/// 逐块渲染时读取表头，统计各处理器的增益衰减（只统计人声在唱的块）
enum MeterStats {
    struct Series {
        var values: [Double] = []
        mutating func add(_ v: Float) { values.append(Double(v)) }
        func summary(_ name: String) -> String {
            guard !values.isEmpty else { return "\(name)：无" }
            let s = values.sorted()
            let mean = s.reduce(0, +) / Double(s.count)
            let p90 = s[min(s.count - 1, Int(Double(s.count) * 0.9))]
            let p99 = s[min(s.count - 1, Int(Double(s.count) * 0.99))]
            let over1 = Double(s.filter { $0 > 1 }.count) / Double(s.count) * 100
            return "\(name)：平均 \(Fmt.f(mean)) / P90 \(Fmt.f(p90)) / P99 \(Fmt.f(p99)) / 最大 \(Fmt.f(s.last!)) dB，超过 1 dB 的时间 \(Fmt.f(over1, 1))%"
        }
    }

    struct Stats: CustomStringConvertible {
        var blocks = 0
        var activeBlocks = 0
        var leveler = Series(), comp = Series(), deEss = Series(), harsh = Series()
        var description: String {
            ["演唱块 \(activeBlocks)/\(blocks)",
             leveler.summary("  轻声提升"), comp.summary("  压缩"), deEss.summary("  齿音"), harsh.summary("  刺耳")]
                .joined(separator: "\n")
        }
    }

    static func collect(vocal: [Float], backing: AudioData?, sampleRate: Double, settings: MixSettings) -> Stats {
        let block = 256
        let engine = MixEngine(sampleRate: sampleRate, maxBlockSize: block)
        engine.setSettings(settings)
        engine.setMakeupGainDb(0)
        engine.reset()
        var st = Stats()
        let n = vocal.count
        var outL = [Float](repeating: 0, count: block)
        var outR = [Float](repeating: 0, count: block)
        let bl = backing?.channels[0] ?? []
        let br = backing?.channels[1] ?? []
        vocal.withUnsafeBufferPointer { v in
            bl.withUnsafeBufferPointer { l in
                br.withUnsafeBufferPointer { r in
                    var pos = 0
                    while pos + block <= n {
                        engine.process(vocal: v.baseAddress! + pos,
                                       backingL: l.isEmpty ? nil : l.baseAddress! + pos,
                                       backingR: r.isEmpty ? nil : r.baseAddress! + pos,
                                       outL: &outL, outR: &outR, frameCount: block)
                        pos += block
                        let m = engine.meters()
                        st.blocks += 1
                        if m.vocalActivity > 0.5 {
                            st.activeBlocks += 1
                            st.leveler.add(m.levelerBoostDb)
                            st.comp.add(m.compressorGRDb)
                            st.deEss.add(m.deEsserGRDb)
                            st.harsh.add(m.harshnessGRDb)
                        }
                    }
                }
            }
        }
        return st
    }
}
