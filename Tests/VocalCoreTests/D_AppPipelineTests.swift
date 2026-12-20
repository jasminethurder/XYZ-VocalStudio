import XCTest
import Foundation
@testable import VocalCore
import VocalDSP
import VocalPitch

// 【D】应用外壳依赖的整条流程（与 AppState 的导入 / 打开 / 修音 / 导出顺序一致），用真实素材验证接口约定：
// 读文件 → 建工程包 → 分析 → 调性 + 输入电平 + 默认预设 → 保存 → 修音 → 离线渲染 → 写文件 → 重新打开。
final class D_AppPipelineTests: XCTestCase {
    static let work = LocalTestAudio.workDir

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("D_AppPipelineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func load(_ name: String, seconds: Double) throws -> AudioData {
        let path = Self.work + name
        guard FileManager.default.fileExists(atPath: path) else { throw XCTSkip("没有测试素材 \(path)") }
        let a = try AudioFileIO.read(URL(fileURLWithPath: path))
        let n = min(a.frameCount, Int(seconds * a.sampleRate))
        return AudioData(channels: a.channels.map { Array($0.prefix(n)) }, sampleRate: a.sampleRate)
    }

    /// 和 AppState.autoTrim 相同的规则
    private func autoTrim(_ activeRMSDb: Double) -> Double {
        guard activeRMSDb.isFinite, activeRMSDb > -100 else { return 0 }
        return min(max(-20 - activeRMSDb, -24), 24)
    }

    private func assertFinite(_ x: [Float], _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let bad = x.reduce(0) { $0 + ($1.isFinite ? 0 : 1) }
        XCTAssertEqual(bad, 0, "\(what) 里有 NaN/Inf", file: file, line: line)
    }

    func testImportAnalyzeTuneRenderReopen() throws {
        let vocalRaw = try load("Vocal.wav", seconds: 20)
        let backingRaw = try load("rest.wav", seconds: 20)
        let vocal = AudioData(mono: vocalRaw.mono(), sampleRate: vocalRaw.sampleRate)
        let sr = vocal.sampleRate

        // 建工程包
        let url = tempDir.appendingPathComponent("测试工程.vocalstudio", isDirectory: true)
        let initial = Project(name: "测试工程", sampleRate: sr, hasBacking: true, separated: false,
                              sourceFileName: "Vocal.wav", presetID: PresetLibrary.defaultPresetID)
        let created = try ProjectPackage.create(at: url, project: initial, vocal: vocal, backing: backingRaw.stereo(), sourceFile: nil)
        XCTAssertEqual(created.vocal.channelCount, 1, "工程里的人声应为单声道")
        XCTAssertEqual(created.vocal.frameCount, vocal.frameCount)
        let backing = try XCTUnwrap(created.backing)
        XCTAssertEqual(backing.channelCount, 2, "伴奏应为立体声")
        XCTAssertEqual(backing.frameCount, vocal.frameCount, "伴奏应对齐到人声长度")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ProjectPackage.projectURL(in: url).path))

        // 分析
        let samples = created.vocal.channels[0]
        var lastProgress = -1.0
        let analysis = VocalAnalyzer.analyze(samples, sampleRate: sr) { p in lastProgress = max(lastProgress, p) }
        XCTAssertGreaterThan(analysis.track.frameCount, 0)
        XCTAssertGreaterThan(analysis.notes.count, 15, "20 秒人声应能切出不少音符")
        XCTAssertGreaterThanOrEqual(lastProgress, 0.9, "分析进度应报告到接近 100%")
        XCTAssertTrue(analysis.activeRMSDb.isFinite)
        try ProjectPackage.saveAnalysis(analysis, to: url)

        // 调性 / 输入电平 / 默认预设（预设要保留调性和输入电平）
        var project = created.project
        project.pitch.key = analysis.detectedKey
        let trim = autoTrim(analysis.activeRMSDb)
        project.mix.vocal.inputTrimDb = trim
        project.mix.backing.inputTrimDb = trim
        PresetLibrary.defaultPreset.apply(to: &project)
        XCTAssertEqual(project.pitch.key, analysis.detectedKey, "套预设后调性应保留")
        XCTAssertEqual(project.mix.vocal.inputTrimDb, trim, accuracy: 1e-9)
        XCTAssertEqual(project.mix.backing.inputTrimDb, trim, accuracy: 1e-9)
        XCTAssertEqual(project.presetID, PresetLibrary.defaultPresetID)

        // 手动改一个音 → 曲线和修音结果都要变
        let note = try XCTUnwrap(analysis.notes.first { $0.endFrame - $0.startFrame >= 20 })
        let curve0 = PitchCorrector.correctedMidiCurve(analysis: analysis, settings: project.pitch, edits: project.noteEdits)
        XCTAssertEqual(curve0.count, analysis.track.frameCount)
        let target = PitchCorrector.noteTarget(note, settings: project.pitch, edit: nil) + 1
        project.noteEdits[note.id] = NoteEdit(targetMidi: target)
        let curve1 = PitchCorrector.correctedMidiCurve(analysis: analysis, settings: project.pitch, edits: project.noteEdits)
        let mid = (note.startFrame + note.endFrame) / 2
        XCTAssertGreaterThan(Double(curve1[mid] - curve0[mid]), 0.5, "目标上移一个半音，曲线中间应明显上移")
        try ProjectPackage.save(project, to: url)

        let tuned = VocalTuner.render(samples, sampleRate: sr, analysis: analysis, settings: project.pitch, edits: project.noteEdits)
        XCTAssertEqual(tuned.count, samples.count, "修音后应与原声等长")
        assertFinite(tuned, "修音结果")

        // 离线渲染（完整混音）并写文件
        let result = MixRenderer.render(vocal: tuned, backing: backing, sampleRate: sr, settings: project.mix, content: .fullMix)
        XCTAssertEqual(result.audio.channelCount, 2)
        assertRenderLength(result.audio.frameCount, input: samples.count, settings: project.mix, content: .fullMix,
                           sampleRate: sr, "导出长度（人声长度 + 结尾尾巴）")
        for ch in result.audio.channels { assertFinite(ch, "渲染结果") }
        if project.mix.master.normalize {
            XCTAssertEqual(result.integratedLUFS, project.mix.master.targetLUFS, accuracy: 1.0, "响度应接近目标")
        }
        XCTAssertLessThanOrEqual(result.truePeakDb, project.mix.master.ceilingDbTP + 0.3)
        let out = tempDir.appendingPathComponent("导出.wav")
        try AudioFileIO.writeWAV(result.audio, to: out, bitDepth: .int24)
        let back = try AudioFileIO.read(out)
        XCTAssertEqual(back.frameCount, result.audio.frameCount)
        XCTAssertEqual(back.channelCount, 2)

        // 重新打开：设置、逐音修改、分析缓存都在
        let reopened = try ProjectPackage.load(url)
        XCTAssertEqual(reopened.project.pitch, project.pitch)
        XCTAssertEqual(reopened.project.mix, project.mix)
        XCTAssertEqual(reopened.project.noteEdits, project.noteEdits)
        XCTAssertEqual(reopened.vocal.frameCount, samples.count)
        XCTAssertEqual(reopened.backing?.frameCount, samples.count)
        let cached = try XCTUnwrap(reopened.analysis, "分析缓存应能读回")
        XCTAssertEqual(cached.notes, analysis.notes)
        XCTAssertEqual(cached.track.frameCount, analysis.track.frameCount)
    }

    func testOtherExportContentsAndLoudnessCompensation() throws {
        let vocalRaw = try load("Vocal.wav", seconds: 12)
        let backingRaw = try load("rest.wav", seconds: 12).stereo()
        let vocal = vocalRaw.mono()
        let sr = vocalRaw.sampleRate
        var project = Project(name: "x", sampleRate: sr, hasBacking: true)
        project.mix.vocal.inputTrimDb = 6
        project.mix.backing.inputTrimDb = 6
        PresetLibrary.defaultPreset.apply(to: &project)
        let mix = project.mix

        // 响度补偿与原声对齐增益（A/B 等响度）
        let makeup = MixRenderer.makeupGainDb(vocal: vocal, backing: backingRaw, sampleRate: sr, settings: mix)
        let bypass = MixRenderer.bypassGainDb(vocal: vocal, backing: backingRaw, sampleRate: sr, settings: mix, targetLUFS: mix.master.targetLUFS)
        XCTAssertTrue(makeup.isFinite && abs(makeup) < 40, "补偿增益应合理：\(makeup)")
        XCTAssertTrue(bypass.isFinite && abs(bypass) < 40, "原声对齐增益应合理：\(bypass)")

        for content in [ExportContent.vocalWithEffects, .tunedDryVocal, .backing] {
            let r = MixRenderer.render(vocal: vocal, backing: content == .tunedDryVocal ? nil : backingRaw, sampleRate: sr,
                                       settings: mix, content: content)
            assertRenderLength(r.audio.frameCount, input: vocal.count, settings: mix, content: content, sampleRate: sr, "\(content)")
            for ch in r.audio.channels { assertFinite(ch, "\(content)") }
            if content == .tunedDryVocal {
                let peak = r.audio.channels.flatMap { $0 }.reduce(Float(0)) { max($0, abs($1)) }
                XCTAssertLessThanOrEqual(peak, 0.92, "干声只做峰值保护（≤ -1 dBFS 左右）")
            }
        }

        // M4A 导出也能读回
        let r = MixRenderer.render(vocal: vocal, backing: backingRaw, sampleRate: sr, settings: mix, content: .fullMix)
        let m4a = tempDir.appendingPathComponent("导出.m4a")
        try AudioFileIO.writeM4A(r.audio, to: m4a, bitRate: 256_000)
        let back = try AudioFileIO.read(m4a)
        XCTAssertEqual(Double(back.frameCount), Double(r.audio.frameCount), accuracy: sr * 0.05, "M4A 读回长度应基本一致")
    }

    func testSeparateTracksWithDifferentLengthsAreAligned() throws {
        let sr = 44100.0
        let vocal = AudioData(mono: (0..<Int(sr * 3)).map { Float(sin(Double($0) * 0.05)) * 0.3 }, sampleRate: sr)
        let shortBacking = AudioData(channels: [[Float](repeating: 0.1, count: Int(sr * 2))], sampleRate: sr)
        let url = tempDir.appendingPathComponent("对齐.vocalstudio", isDirectory: true)
        let loaded = try ProjectPackage.create(at: url, project: Project(name: "对齐", sampleRate: sr, hasBacking: true),
                                               vocal: vocal, backing: shortBacking, sourceFile: nil)
        let b = try XCTUnwrap(loaded.backing)
        XCTAssertEqual(b.channelCount, 2, "单声道伴奏应转成立体声")
        XCTAssertEqual(b.frameCount, vocal.frameCount, "短伴奏应补零到人声长度")
        let reopened = try ProjectPackage.load(url)
        XCTAssertNil(reopened.analysis, "没保存分析时，打开后应重新分析")
        XCTAssertEqual(reopened.backing?.frameCount, vocal.frameCount)
    }

    func testUserPresetRoundTripKeepsKeyAndTrim() throws {
        var project = Project(name: "p", sampleRate: 44100, hasBacking: false)
        project.pitch.key = MusicalKey(tonic: 8, scale: .major)
        project.mix.vocal.inputTrimDb = -7.5
        project.mix.backing.inputTrimDb = -7.5
        for preset in PresetLibrary.builtIn {
            var p = project
            preset.apply(to: &p)
            XCTAssertEqual(p.pitch.key, project.pitch.key, "\(preset.name) 不应改调性")
            XCTAssertEqual(p.mix.vocal.inputTrimDb, -7.5, "\(preset.name) 不应改输入电平")
            XCTAssertEqual(p.presetID, preset.id)
            XCTAssertFalse(preset.summary.isEmpty, "\(preset.name) 应有一句话说明")
        }
        XCTAssertGreaterThanOrEqual(PresetLibrary.builtIn.count, 6, "至少 6 个内置预设")
        XCTAssertNotNil(PresetLibrary.builtIn.first { $0.id == PresetLibrary.defaultPresetID }, "默认预设应在内置预设里")
    }
}
