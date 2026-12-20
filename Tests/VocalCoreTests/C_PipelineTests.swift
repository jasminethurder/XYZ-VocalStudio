import XCTest
@testable import VocalCore
import VocalDSP
import VocalPitch

/// 用真实素材的一小段跑完整流程：建工程 → 分析 → 自动设置 + 预设 → 修音 → 渲染 → 导出 → 再打开
final class C_PipelineTests: XCTestCase {
    let work = LocalTestAudio.workDir

    func testEndToEndExcerpt() throws {
        let vURL = URL(fileURLWithPath: work + "vocals.wav")
        let bURL = URL(fileURLWithPath: work + "rest.wav")
        guard FileManager.default.fileExists(atPath: vURL.path), FileManager.default.fileExists(atPath: bURL.path) else {
            throw XCTSkip("没有测试素材")
        }
        let probe = (0..<88200).map { Float(0.1 * sin(2 * .pi * 1000 * Double($0) / 44100)) }
        if LoudnessMeter.integratedLUFS([probe, probe], sampleRate: 44100) < -100 { throw XCTSkip("VocalDSP 还没实现") }

        let vFull = try AudioFileIO.read(vURL)
        let bFull = try AudioFileIO.read(bURL)
        let sr = vFull.sampleRate
        // 副歌附近 10 秒
        let start = Int(72 * sr), n = Int(10 * sr)
        let vocal = AudioData(channels: vFull.channels.map { Array($0[start..<(start + n)]) }, sampleRate: sr)
        let backing = AudioData(channels: bFull.channels.map { Array($0[start..<(start + n)]) }, sampleRate: sr)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("C_PipelineTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pkg = ProjectPackage.uniqueLocation(in: dir, name: "副歌片段")
        let loaded = try ProjectPackage.create(at: pkg, project: Project(name: "副歌片段", sampleRate: sr, hasBacking: true, separated: true),
                                               vocal: vocal, backing: backing, sourceFile: nil)
        let mono = loaded.vocal.channels[0]
        let analysis = VocalAnalyzer.analyze(mono, sampleRate: sr)
        try ProjectPackage.saveAnalysis(analysis, to: pkg)

        var project = loaded.project
        project.applyAutoSettings(from: analysis)
        XCTAssertEqual(project.mix.vocal.inputTrimDb, -20 - analysis.activeRMSDb, accuracy: 1e-9)
        PresetLibrary.defaultPreset.apply(to: &project)
        try ProjectPackage.save(project, to: pkg)

        let tuned = VocalTuner.render(mono, sampleRate: sr, analysis: analysis, settings: project.pitch, edits: project.noteEdits)
        XCTAssertEqual(tuned.count, mono.count)
        let result = MixRenderer.render(vocal: tuned, backing: loaded.backing, sampleRate: sr, settings: project.mix)
        assertRenderLength(result.audio.frameCount, input: n, settings: project.mix, content: .fullMix, sampleRate: sr)
        XCTAssertEqual(result.integratedLUFS, -12, accuracy: 0.6, "综合响度")
        XCTAssertLessThanOrEqual(result.truePeakDb, -1.4, "真峰值")
        for ch in result.audio.channels { XCTAssertTrue(ch.allSatisfy(\.isFinite)) }

        let out = dir.appendingPathComponent("导出/副歌.wav")
        try AudioFileIO.write(result.audio, to: out, format: .wav24)
        let back = try AudioFileIO.read(out)
        XCTAssertEqual(LoudnessMeter.integratedLUFS(back.channels, sampleRate: sr), result.integratedLUFS, accuracy: 0.02)

        let reopened = try ProjectPackage.load(pkg)
        XCTAssertEqual(reopened.project.presetID, PresetLibrary.defaultPresetID)
        XCTAssertEqual(reopened.project.mix, project.mix)
        XCTAssertEqual(reopened.project.pitch, project.pitch)
        XCTAssertNotNil(reopened.analysis, "分析缓存应能读回")
        XCTAssertEqual(reopened.analysis?.notes.count, analysis.notes.count)
    }
}
