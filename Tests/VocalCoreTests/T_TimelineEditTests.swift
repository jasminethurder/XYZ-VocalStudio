import XCTest
@testable import VocalCore
import VocalDSP

// 【剪辑】时间轴剪辑（TimelineEdit）：片段整理、编辑操作、样本层面的拼接与对齐、导出长度、工程文件兼容。

final class T_TimelineEditTests: XCTestCase {
    let sr = 44100.0

    func clip(_ a: Double, _ b: Double) -> TimelineClip { TimelineClip(start: a, end: b) }

    // MARK: 片段整理

    func testNormalizedTreatsWholeAndEmptyAsNoEdit() {
        XCTAssertNil(TimelineEdit.normalized(nil, duration: 10))
        XCTAssertNil(TimelineEdit.normalized([], duration: 10))
        XCTAssertNil(TimelineEdit.normalized([clip(0, 10)], duration: 10), "覆盖整段的一个片段 = 没有剪辑")
        XCTAssertNil(TimelineEdit.normalized([clip(-1, 12)], duration: 10), "越界的整段也算没剪辑")
        XCTAssertEqual(TimelineEdit.clips(nil, duration: 10), [clip(0, 10)])
        XCTAssertFalse(TimelineEdit.removesAudio(nil, duration: 10))
        XCTAssertEqual(TimelineEdit.keptDuration(nil, duration: 10), 10)
    }

    func testNormalizedSortsClampsAndRemovesOverlap() {
        let raw = [clip(6, 12), clip(1, 3), clip(2, 4), clip(.nan, 5), clip(8, 8)]
        let n = TimelineEdit.normalized(raw, duration: 10)
        XCTAssertEqual(n, [clip(1, 3), clip(3, 4), clip(6, 10)])
        // 只拆分、没删东西：不算删掉了录音
        let split = [clip(0, 4), clip(4, 10)]
        XCTAssertEqual(TimelineEdit.normalized(split, duration: 10), split)
        XCTAssertFalse(TimelineEdit.removesAudio(split, duration: 10))
        XCTAssertEqual(TimelineEdit.gaps([clip(1, 3), clip(6, 9)], duration: 10), [clip(0, 1), clip(3, 6), clip(9, 10)])
    }

    // MARK: 编辑操作

    func testSplitDeleteKeepRestore() throws {
        let d = 20.0
        // 拆分：两边至少 0.1 秒
        XCTAssertNil(TimelineEdit.splitting(nil, at: 0.05, duration: d))
        XCTAssertNil(TimelineEdit.splitting(nil, at: d - 0.05, duration: d))
        var c = try XCTUnwrap(TimelineEdit.splitting(nil, at: 5, duration: d))
        XCTAssertEqual(c, [clip(0, 5), clip(5, 20)])
        c = try XCTUnwrap(TimelineEdit.splitting(c, at: 12, duration: d))
        XCTAssertEqual(c, [clip(0, 5), clip(5, 12), clip(12, 20)])
        // 删掉中间一段（像去掉间奏）
        let deleted = try XCTUnwrap(TimelineEdit.deleting(c, indices: [1], duration: d))
        XCTAssertEqual(deleted, [clip(0, 5), clip(12, 20)])
        XCTAssertEqual(TimelineEdit.keptDuration(deleted, duration: d), 13, accuracy: 1e-9)
        XCTAssertEqual(TimelineEdit.gaps(deleted, duration: d), [clip(5, 12)])
        // 删掉的部分里不能拆分
        XCTAssertNil(TimelineEdit.splitting(deleted, at: 8, duration: d))
        // 至少要留一个
        XCTAssertNil(TimelineEdit.deleting(c, indices: [0, 1, 2], duration: d))
        // 只保留一段（只发布一个片段）
        XCTAssertEqual(TimelineEdit.keepingOnly(c, indices: [1], duration: d), [clip(5, 12)])
        XCTAssertNil(TimelineEdit.keepingOnly(c, indices: [0, 1, 2], duration: d), "全都保留 = 没有变化")
        // 恢复删掉的部分：和两边无缝接上（拼接后与原录音完全一样）
        let restored = try XCTUnwrap(TimelineEdit.restoringGap(deleted, at: 8, duration: d))
        XCTAssertEqual(restored, [clip(0, 5), clip(5, 12), clip(12, 20)])
        XCTAssertFalse(TimelineEdit.removesAudio(restored, duration: d))
        // 原始时间 → 成品时间
        XCTAssertEqual(TimelineEdit.outputTime(13, clips: deleted, duration: d), 6, accuracy: 1e-9)
        XCTAssertEqual(TimelineEdit.outputTime(8, clips: deleted, duration: d), 5, accuracy: 1e-9, "删掉的部分映射到下一段开头")
    }

    func testSettingBoundsIsClampedByNeighbours() throws {
        let d = 20.0
        let c = [clip(2, 5), clip(8, 12), clip(12, 18)]
        // 左边不能越过上一段的结尾，右边不能越过下一段的开头
        XCTAssertEqual(TimelineEdit.settingBounds(c, index: 1, start: 3, duration: d)?[1], clip(5, 12))
        XCTAssertEqual(TimelineEdit.settingBounds(c, index: 1, end: 15, duration: d)?[1], clip(8, 12))
        // 片段至少 0.1 秒
        let short = try XCTUnwrap(TimelineEdit.settingBounds(c, index: 0, start: 7, duration: d))
        XCTAssertEqual(short[0].start, 5 - TimelineEdit.minClipSeconds, accuracy: 1e-9)
        // 不超出录音
        XCTAssertEqual(TimelineEdit.settingBounds(c, index: 2, end: 99, duration: d)?[2], clip(12, 20))
        XCTAssertEqual(TimelineEdit.settingBounds(c, index: 0, start: -5, duration: d)?[0], clip(0, 5))
    }

    func testParseRanges() {
        XCTAssertEqual(TimelineEdit.parseRanges("10-60"), [clip(10, 60)])
        XCTAssertEqual(TimelineEdit.parseRanges("0:10-1:05.5,1:20-2:30"), [clip(10, 65.5), clip(80, 150)])
        XCTAssertNil(TimelineEdit.parseRanges("60-10"))
        XCTAssertNil(TimelineEdit.parseRanges("abc"))
        XCTAssertNil(TimelineEdit.parseRanges("1.5:20-30"))
    }

    // MARK: 样本层面

    func testSegmentsMergeAdjacentClipsAndComputeJoins() {
        let n = Int(10 * sr)
        // 只拆分：合成一个整段，没有接缝
        let split = TimelineEdit.segments([clip(0, 4), clip(4, 10)], sampleRate: sr, frameCount: n)
        XCTAssertEqual(split, [TimelineSegment(start: 0, end: n)])
        XCTAssertTrue(TimelineEdit.isIdentity(split, frameCount: n))
        // 删掉中间：两段，接缝交叉淡化 20 ms（每边 10 ms）
        let segs = TimelineEdit.segments([clip(1, 3), clip(5, 6), clip(6, 8)], sampleRate: sr, frameCount: n)
        XCTAssertEqual(segs.count, 2)
        XCTAssertEqual(segs[0].start, 44100)
        XCTAssertEqual(segs[0].end, 132300)
        XCTAssertEqual(segs[1].start, 220500)
        XCTAssertEqual(segs[1].end, 352800)
        XCTAssertEqual(segs[0].joinOut, 441)
        XCTAssertEqual(segs[1].joinIn, 441)
        XCTAssertEqual(segs[1].joinOut, 0)
        XCTAssertEqual(segs[1].outputStart, segs[0].length)
        XCTAssertEqual(TimelineEdit.outputLength(segs), 88200 + 132300)
    }

    /// 人声和伴奏用同一套段落拼接：成品里每个位置取的都是原始录音的同一个时刻（除了 20 ms 接缝），对齐不会错位
    func testFlattenKeepsVocalAndBackingAligned() {
        let n = Int(8 * sr)
        // 用“样本编号”当信号，拼接后直接看出每个输出样本来自原始录音的哪个位置
        let ramp = (0..<n).map { Float($0) }
        let backing = AudioData(channels: [ramp.map { $0 + 0.25 }, ramp.map { $0 + 0.5 }], sampleRate: sr)
        let clips = [clip(0.5, 2.5), clip(4, 6.2)]
        let r = TimelineEdit.apply(vocal: ramp, backing: backing, clips: clips, sampleRate: sr)
        let segs = TimelineEdit.segments(clips, sampleRate: sr, frameCount: n)
        let total = TimelineEdit.outputLength(segs)
        XCTAssertEqual(r.vocal.count, total)
        XCTAssertEqual(r.backing?.frameCount, total)
        XCTAssertEqual(total, Int(2.0 * sr) + Int(2.2 * sr))
        for seg in segs {
            let a = seg.start + seg.joinIn, b = seg.end - seg.joinOut
            for p in stride(from: a, to: b, by: 997) {
                let o = seg.outputStart + (p - seg.start)
                XCTAssertEqual(r.vocal[o], Float(p))
                XCTAssertEqual(r.backing!.channels[0][o], Float(p) + 0.25)
                XCTAssertEqual(r.backing!.channels[1][o], Float(p) + 0.5)
            }
        }
        // 只拆分不删：原样返回
        let same = TimelineEdit.apply(vocal: ramp, backing: backing, clips: [clip(0, 3), clip(3, 8)], sampleRate: sr)
        XCTAssertEqual(same.vocal, ramp)
        XCTAssertEqual(same.backing, backing)
    }

    /// 删掉中间一段后，接缝处不出现跳变（咔哒声）
    func testJoinCrossfadeHasNoClick() {
        let n = Int(4 * sr)
        // 两个不同频率、相位不连续的正弦：直接拼接必然有台阶
        let x = (0..<n).map { i -> Float in
            let t = Double(i) / sr
            return t < 2 ? 0.5 * Float(sin(2 * .pi * 220 * t)) : 0.5 * Float(sin(2 * .pi * 330 * t + 1.3))
        }
        let clips = [clip(0, 1.2345), clip(2.71, 4)]
        let out = TimelineEdit.flatten(x, segments: TimelineEdit.segments(clips, sampleRate: sr, frameCount: n))
        var maxStep: Float = 0
        for i in 1..<out.count { maxStep = max(maxStep, abs(out[i] - out[i - 1])) }
        // 330 Hz、0.5 振幅的正弦，相邻样本最大差 ≈ 0.5·2π·330/44100 ≈ 0.0235
        XCTAssertLessThan(maxStep, 0.03, "接缝处有跳变")
        XCTAssertFalse(out.contains { !$0.isFinite })
    }

    // MARK: 导出

    func testExportLengthsFollowEdit() {
        let n = Int(6 * sr)
        let vocal = (0..<n).map { i in 0.2 * Float(sin(2 * .pi * 220 * Double(i) / sr)) }
        let backing = AudioData(channels: [vocal.map { $0 * 0.5 }, vocal.map { $0 * 0.4 }], sampleRate: sr)
        let clips = [clip(0.4, 1.9), clip(3.0, 5.1)]
        let kept = TimelineEdit.outputLength(TimelineEdit.segments(clips, sampleRate: sr, frameCount: n))
        XCTAssertEqual(kept, Int(1.5 * sr) + Int((2.1 * sr).rounded()))
        var settings = (PresetLibrary.preset(id: "pop-smooth") ?? PresetLibrary.defaultPreset).mix
        settings.master.normalize = false
        let edited = TimelineEdit.apply(vocal: vocal, backing: backing, clips: clips, sampleRate: sr)
        for content in ExportContent.allCases {
            var v = edited.vocal
            if content == .tunedDryVocal { TimelineEdit.fadeEdges(&v) }
            let r = MixRenderer.render(vocal: v, backing: content == .tunedDryVocal ? nil : edited.backing,
                                       sampleRate: sr, settings: settings, content: content)
            assertRenderLength(r.audio.frameCount, input: kept, settings: settings, content: content, sampleRate: sr, "剪辑后 \(content)")
            XCTAssertFalse(r.audio.channels.flatMap { $0 }.contains { !$0.isFinite })
        }
        // 修音干声：剪过的开头和结尾淡入淡出（第一个和最后一个样本接近 0）
        var dry = edited.vocal
        TimelineEdit.fadeEdges(&dry)
        XCTAssertLessThan(abs(dry[0]), 0.002)
        XCTAssertLessThan(abs(dry[dry.count - 1]), 0.002)
    }

    // MARK: 工程文件

    func testProjectSavesClipsAndOldProjectsLoadAsWhole() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("T_TimelineEdit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("剪辑.vocalstudio", isDirectory: true)
        let n = Int(3 * sr)
        let vocal = AudioData(mono: (0..<n).map { i in 0.2 * Float(sin(2 * .pi * 300 * Double(i) / sr)) }, sampleRate: sr)
        var project = Project(name: "剪辑", sampleRate: sr, hasBacking: false)
        _ = try ProjectPackage.create(at: url, project: project, vocal: vocal, backing: nil, sourceFile: nil)

        // 旧工程：project.json 里没有 clips 字段
        let json = try String(contentsOf: ProjectPackage.projectURL(in: url), encoding: .utf8)
        XCTAssertFalse(json.contains("\"clips\""), "没剪辑时不写 clips 字段（和旧版本的文件一样）")
        XCTAssertNil(try ProjectPackage.load(url).project.clips)

        project.clips = [clip(0.5, 1.25), clip(2, 2.75)]
        try ProjectPackage.save(project, to: url)
        let loaded = try ProjectPackage.load(url)
        XCTAssertEqual(loaded.project.clips, project.clips)
        // 原始音频不动（非破坏）
        XCTAssertEqual(loaded.vocal.frameCount, n)
    }

    // MARK: 真实录音（本机素材，没有就跳过）

    /// 真实的人声 + 伴奏：去掉中间一段（像去掉间奏）后完整混音的长度正确、接缝处没有比原录音更大的跳变
    func testRealRecordingCutHasNoClick() throws {
        let vPath = LocalTestAudio.workDir + "vocals.wav", bPath = LocalTestAudio.workDir + "rest.wav"
        guard FileManager.default.fileExists(atPath: vPath), FileManager.default.fileExists(atPath: bPath) else {
            throw XCTSkip("没有测试素材 \(vPath)")
        }
        let v = try AudioFileIO.read(URL(fileURLWithPath: vPath))
        let b = try AudioFileIO.read(URL(fileURLWithPath: bPath))
        let rate = v.sampleRate
        // 只取前 40 秒，删掉 12.3–27.8 秒，再裁掉开头 1.7 秒
        let n = min(v.frameCount, Int(40 * rate))
        let vocal = Array(v.mono().prefix(n))
        let backing = b.stereo().padded(to: n)
        let clips = [clip(1.7, 12.3), clip(27.8, 40)]
        let edited = TimelineEdit.apply(vocal: vocal, backing: backing, clips: clips, sampleRate: rate)
        let kept = TimelineEdit.outputLength(TimelineEdit.segments(clips, sampleRate: rate, frameCount: n))
        XCTAssertEqual(edited.vocal.count, kept)
        XCTAssertEqual(kept, Int((10.6 * rate).rounded()) + Int((12.2 * rate).rounded()), accuracy: 2)

        func maxStep(_ x: [Float]) -> Float {
            var m: Float = 0
            for i in 1..<x.count { m = max(m, abs(x[i] - x[i - 1])) }
            return m
        }
        // 接缝前后 50 ms 的最大跳变，不应超过原伴奏自己的最大跳变
        let joinOut = Int((10.6 * rate).rounded())
        let w = Int(0.05 * rate)
        let around = Array(edited.backing!.channels[0][(joinOut - w)..<(joinOut + w)])
        XCTAssertLessThanOrEqual(maxStep(around), maxStep(backing.channels[0]) + 1e-4, "接缝处出现了原录音里没有的跳变")
        let settings = PresetLibrary.defaultPreset.mix
        let r = MixRenderer.render(vocal: edited.vocal, backing: edited.backing, sampleRate: rate, settings: settings, content: .fullMix)
        assertRenderLength(r.audio.frameCount, input: kept, settings: settings, content: .fullMix, sampleRate: rate, "真实录音剪辑")
        print("剪辑（真实录音）：成品 \(String(format: "%.2f", Double(kept) / rate)) 秒，\(String(format: "%.2f", r.integratedLUFS)) LUFS，真峰值 \(String(format: "%.2f", r.truePeakDb)) dBTP")
        XCTAssertLessThanOrEqual(r.truePeakDb, settings.master.ceilingDbTP + 0.1)
    }
}
