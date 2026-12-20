import XCTest
import Foundation
@testable import VocalStudio
import VocalCore
import VocalDSP
import VocalPitch

// 【剪辑】时间轴剪辑在应用层的测试：
// - 播放引擎：剪辑后试听 = 导出（逐样本），删掉的部分不会被播放，放完最后一段就停，循环区避开删掉的部分，音频线程不分配内存
// - AppState：拆分/删除/只保留/恢复、撤销重做（一次拖边 = 一步）、自动保存进工程、旧工程打开是整段、导出和响度按成品走
// - 剪辑轨命中测试

@MainActor
final class T_TimelinePlaybackTests: XCTestCase {
    let sr = R1Sig.sr

    func relDb(_ a: [Float], _ aOffset: Int, _ b: [Float], count: Int) -> Double {
        var maxErr: Float = 0, peak: Float = 0
        for i in 0..<count {
            maxErr = max(maxErr, abs(a[aOffset + i] - b[i]))
            peak = max(peak, abs(b[i]))
        }
        return 20 * log10(Double(max(maxErr, 1e-12)) / Double(max(peak, 1e-12)))
    }

    func preset(_ id: String) -> MixSettings {
        var s = (PresetLibrary.preset(id: id) ?? PresetLibrary.defaultPreset).mix
        s.vocal.inputTrimDb = 6
        s.backing.inputTrimDb = 6
        return s
    }

    /// 剪掉开头、中间一段（另有一处只拆分）后：试听和导出逐样本一致（开头淡入、接缝交叉淡化、结尾淡出和混响尾巴都一样）
    func testPlaybackMatchesExportWithClips() throws {
        let vocal = R1Sig.vocalLike(seconds: 9, lead: 0)
        let backing = R1Sig.backingLike(seconds: 9, lead: 0)
        let clips = [TimelineClip(start: 0.5, end: 3.0), TimelineClip(start: 4.2, end: 6.0), TimelineClip(start: 6.0, end: 8.1)]
        let segs = TimelineEdit.segments(clips, sampleRate: sr, frameCount: vocal.count)
        XCTAssertEqual(segs.count, 2)
        let kept = TimelineEdit.outputLength(segs)
        let edited = TimelineEdit.apply(vocal: vocal, backing: backing, clips: clips, sampleRate: sr)
        for id in ["warm-intimate", "ktv-hall"] {
            let s = preset(id)
            let export = MixRenderer.render(vocal: edited.vocal, backing: edited.backing, sampleRate: sr, settings: s, content: .fullMix)
            XCTAssertGreaterThanOrEqual(export.audio.frameCount, kept)
            for block in [512, 471] {
                let e = R1Play.engine(vocal: vocal, backing: backing, settings: s, makeupDb: export.makeupGainDb)
                e.setSegments(segs)
                let lat = e.latencyFrames
                try e.play()
                let out = R1Play.pull(e, frames: export.audio.frameCount + lat, block: block)
                let dL = relDb(out.l, lat, export.audio.channels[0], count: kept)
                let dR = relDb(out.r, lat, export.audio.channels[1], count: kept)
                print("剪辑 试听 vs 导出（\(id)，\(block) 帧块）：L \(String(format: "%.1f", dL)) dB，R \(String(format: "%.1f", dR)) dB")
                XCTAssertLessThan(max(dL, dR), -60, "\(id) / \(block)：剪辑后试听与导出不一致")
                let tail = export.audio.frameCount - kept
                if tail > 8 {
                    let half = tail / 2
                    let tl = Array(export.audio.channels[0][kept..<(kept + half)])
                    XCTAssertLessThan(relDb(out.l, lat + kept, tl, count: half), -60, "\(id)：剪辑后结尾的混响尾巴与导出不一致")
                }
            }
        }
    }

    /// 删掉的部分里的声音一点也不会被播放；放完最后一个片段就停（报告播放到末尾）
    func testDeletedRegionIsSkippedAndPlaybackEndsAfterLastClip() throws {
        let n = Int(6 * sr)
        // 只有被删掉的 3.05–4.15 秒里有很响的声音（离接缝超过 10 ms 的交叉淡化范围）
        var vocal = [Float](repeating: 0, count: n)
        for i in Int(3.05 * sr)..<Int(4.15 * sr) { vocal[i] = 0.5 * Float(sin(2 * .pi * 1000 * Double(i) / sr)) }
        let clips = [TimelineClip(start: 0.2, end: 3.0), TimelineClip(start: 4.2, end: 5.5)]
        let segs = TimelineEdit.segments(clips, sampleRate: sr, frameCount: n)
        let kept = TimelineEdit.outputLength(segs)
        let e = R1Play.engine(vocal: vocal, backing: nil, settings: R1Sig.transparentSettings())
        e.setSegments(segs)
        try e.play()
        let out = R1Play.pull(e, frames: kept + Int(0.5 * sr))
        let peak = out.l.reduce(Float(0)) { max($0, abs($1)) }
        XCTAssertLessThan(peak, 1e-4, "删掉的部分被播放出来了")
        let r = e.poll()
        XCTAssertTrue(r.reachedEnd, "放完最后一个片段应该停下")
        XCTAssertEqual(e.currentFrame, segs.last!.end, "停在最后一个片段的结尾")
    }

    /// 从删掉的部分里开始播放：直接从下一个片段开头放
    func testSeekIntoGapStartsAtNextClip() throws {
        let n = Int(4 * sr)
        let vocal = R1Sig.sine(n, 440, 0.3)
        let clips = [TimelineClip(start: 0, end: 1), TimelineClip(start: 2, end: 4)]
        let segs = TimelineEdit.segments(clips, sampleRate: sr, frameCount: n)
        let e = R1Play.engine(vocal: vocal, backing: nil, settings: R1Sig.transparentSettings())
        e.setSegments(segs)
        e.seek(toTime: 1.5)
        try e.play()
        _ = R1Play.pull(e, frames: 2048)
        XCTAssertEqual(e.currentFrame, Int(2 * sr) + 2048, accuracy: 2, "应该从第二段开头开始放")
    }

    /// 循环区的两头落在删掉的部分里时收到保留的部分上
    func testEffectiveLoopAvoidsDeletedRegions() {
        let segs = [TimelineSegment(start: 1000, end: 5000), TimelineSegment(start: 8000, end: 12000)]
        XCTAssertTrue(PlaybackEngine.effectiveLoop(start: 500, end: 6000, segments: segs) == (1000, 5000))
        XCTAssertTrue(PlaybackEngine.effectiveLoop(start: 6000, end: 9000, segments: segs) == (8000, 9000))
        XCTAssertTrue(PlaybackEngine.effectiveLoop(start: 2000, end: 11000, segments: segs) == (2000, 11000))
        let empty = PlaybackEngine.effectiveLoop(start: 5500, end: 7500, segments: segs)
        XCTAssertEqual(empty.0, empty.1, "循环区全在删掉的部分里：不循环")
        XCTAssertTrue(PlaybackEngine.effectiveLoop(start: 10, end: 20, segments: []) == (10, 20))
    }

    /// 跨接缝播放时音频线程不分配、不释放内存
    func testRenderingAcrossJoinsIsRealtimeSafe() throws {
        let vocal = R1Sig.vocalLike(seconds: 4, lead: 0)
        let backing = R1Sig.backingLike(seconds: 4, lead: 0)
        let clips = [TimelineClip(start: 0, end: 0.5), TimelineClip(start: 1.0, end: 1.6), TimelineClip(start: 2.5, end: 4)]
        let e = R1Play.engine(vocal: vocal, backing: backing, settings: preset("warm-intimate"))
        e.setSegments(TimelineEdit.segments(clips, sampleRate: sr, frameCount: vocal.count))
        try e.play()
        _ = R1Play.pull(e, frames: 4096)     // 先热身
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        defer { l.deallocate(); r.deallocate() }
        guard let stats = R1AllocCounter.measure({
            for _ in 0..<300 { e.renderForTesting(frameCount: 512, left: l, right: r) }
        }) else { throw XCTSkip("拿不到 malloc_logger") }
        r1AssertRealtimeSafe(stats, "跨接缝播放")
    }
}

/// 剪辑轨命中测试
final class T_ClipHitTests: XCTestCase {
    func testHitEdgesClipsAndGaps() {
        let clips = [TimelineClip(start: 0, end: 4), TimelineClip(start: 4, end: 6), TimelineClip(start: 8, end: 10)]
        let w: CGFloat = 1000, d = 10.0     // 100 pt / 秒
        XCTAssertEqual(ClipHit.hit(x: 200, width: w, duration: d, clips: clips), .clip(0))
        XCTAssertEqual(ClipHit.hit(x: 700, width: w, duration: d, clips: clips), .gap(7))
        // 相邻两段共用的边界：鼠标在左边 = 左段的右边缘，在右边 = 右段的左边缘
        XCTAssertEqual(ClipHit.hit(x: 397, width: w, duration: d, clips: clips), .rightEdge(0))
        XCTAssertEqual(ClipHit.hit(x: 403, width: w, duration: d, clips: clips), .leftEdge(1))
        XCTAssertEqual(ClipHit.hit(x: 400, width: w, duration: d, clips: clips), .leftEdge(1))
        // 旁边是空隙的边缘：两侧都能抓
        XCTAssertEqual(ClipHit.hit(x: 604, width: w, duration: d, clips: clips), .rightEdge(1))
        XCTAssertEqual(ClipHit.hit(x: 796, width: w, duration: d, clips: clips), .leftEdge(2))
        XCTAssertEqual(ClipHit.hit(x: 1000, width: w, duration: d, clips: clips), .rightEdge(2))
        XCTAssertEqual(ClipHit.hit(x: 10, width: 0, duration: d, clips: clips), .none)
    }
}

/// AppState 层的剪辑
final class T_TimelineAppStateTests: R3TestCase {

    @MainActor
    private func loaded(seconds: Double = 5, backing: Bool = false) async throws -> AppState {
        let state = R3.makeState(dir: tmp)
        let v = try vocalClip(seconds: seconds)
        let url = try writeWAV(v, "剪辑.wav")
        if backing {
            let b: AudioData = FileManager.default.fileExists(atPath: R3.work + "rest.wav")
                ? try R3.clip("rest.wav", from: 30, seconds: seconds) : R3.synthVocal(seconds: seconds).stereo()
            let bURL = try writeWAV(b, "剪辑伴奏.wav")
            state.importSeparateTracks(vocalURL: url, backingURL: bURL)
            let ok = await R3.wait(300) { (state.project != nil && state.busy == nil) || state.errorMessage != nil }
            XCTAssertTrue(ok)
        } else {
            let ok = await R3.importAndWait(state, url)
            XCTAssertTrue(ok)
        }
        XCTAssertNil(state.errorMessage)
        _ = await R3.waitTune(state)
        return state
    }

    /// 拆分、删除、撤销、重做，最后自动保存进工程，重新打开还在
    @MainActor
    func testSplitDeleteUndoRedoAndSave() async throws {
        let state = try await loaded()
        let d = state.recordingDuration
        XCTAssertFalse(state.isTimelineEdited)
        XCTAssertEqual(state.timelineClips, [TimelineClip(start: 0, end: d)])
        XCTAssertTrue(state.playback.segments.isEmpty)

        XCTAssertTrue(state.splitClip(at: 1.5))
        XCTAssertEqual(state.selectedClipIndices, [1], "拆分后选中后一半，方便直接删掉")
        XCTAssertTrue(state.splitClip(at: 3.5))
        XCTAssertEqual(state.timelineClips.count, 3)
        XCTAssertFalse(state.timelineRemovesAudio, "只拆分没删东西")
        XCTAssertTrue(state.playback.segments.isEmpty, "只拆分：播放还是整段连续")
        XCTAssertFalse(state.splitClip(at: 3.55), "离片段开头不到 0.1 秒不能拆")

        state.selectClip(1)
        state.deleteSelectedClips()
        XCTAssertEqual(state.timelineClips, [TimelineClip(start: 0, end: 1.5), TimelineClip(start: 3.5, end: d)])
        XCTAssertEqual(state.keptDuration, d - 2, accuracy: 1e-9)
        XCTAssertEqual(state.playback.segments.count, 2, "删掉中间后播放分两段")
        XCTAssertTrue(state.selectedClipIndices.isEmpty)
        let edited = state.project?.clips

        state.undo()
        XCTAssertEqual(state.timelineClips.count, 3, "撤销删除")
        XCTAssertTrue(state.playback.segments.isEmpty)
        state.undo()
        XCTAssertEqual(state.timelineClips.count, 2, "撤销第二次拆分")
        state.undo()
        XCTAssertNil(state.project?.clips, "撤销第一次拆分 = 整段")
        XCTAssertFalse(state.isTimelineEdited)
        state.redo(); state.redo(); state.redo()
        XCTAssertEqual(state.project?.clips, edited, "重做回到删除后的样子")
        XCTAssertEqual(state.playback.segments.count, 2)

        // 恢复删掉的部分 / 恢复整段
        state.restoreGap(at: 2.5)
        XCTAssertFalse(state.timelineRemovesAudio)
        state.undo()
        XCTAssertEqual(state.project?.clips, edited)

        // 保存（自动保存走的是同一个函数）→ 关闭 → 重新打开
        let url = try XCTUnwrap(state.projectURL)
        XCTAssertTrue(state.hasUnsavedChanges)
        state.saveProject()
        let json = try String(contentsOf: ProjectPackage.projectURL(in: url), encoding: .utf8)
        XCTAssertTrue(json.contains("\"clips\""))
        state.closeProject()
        let ok = await R3.openAndWait(state, url)
        XCTAssertTrue(ok)
        XCTAssertEqual(state.project?.clips, edited)
        XCTAssertEqual(state.playback.segments.count, 2, "重新打开后播放也按剪辑走")
        XCTAssertEqual(state.transport.currentTime, 0, accuracy: 1e-9, "第一个片段从 0 开始，播放头不动")
        XCTAssertFalse(state.canUndo, "重新打开后没有撤销历史")
        state.closeProject()
    }

    /// 拖片段边缘：一次拖动只算一步撤销；只保留一段；至少要留一个片段
    @MainActor
    func testDragEdgeIsOneUndoStepAndKeepOnly() async throws {
        let state = try await loaded(seconds: 4)
        XCTAssertTrue(state.splitClip(at: 2))
        let afterSplit = state.project?.clips
        state.beginEditGesture()
        for t in stride(from: 0.1, through: 0.9, by: 0.1) { state.setClipBounds(0, start: t) }
        state.endEditGesture()
        XCTAssertEqual(state.timelineClips.first?.start ?? 0, 0.9, accuracy: 1e-9)
        state.undo()
        XCTAssertEqual(state.project?.clips, afterSplit, "一次拖动应该一步撤销")

        // 只保留第二段（只发布其中一段）
        state.selectClip(1)
        state.keepOnlySelectedClips()
        XCTAssertEqual(state.timelineClips.count, 1)
        XCTAssertEqual(state.keptStart, 2, accuracy: 1e-9)
        XCTAssertEqual(state.transport.currentTime, 2, accuracy: 1e-6, "停着的时候播放头移到保留片段的开头")
        // 只剩一个：不能删
        state.selectClip(0)
        XCTAssertFalse(state.canDeleteSelectedClips)
        state.deleteSelectedClips()
        XCTAssertEqual(state.timelineClips.count, 1)
        XCTAssertNotNil(state.errorMessage, "删最后一个片段时提示")
        state.errorMessage = nil
        state.noticeText = nil
        // 选音符和选片段互斥（Delete 只作用于一种）
        if let note = state.analysis?.notes.first {
            state.selectedNoteIDs = [note.id]
            XCTAssertTrue(state.selectedClipIndices.isEmpty)
            state.selectClip(0)
            XCTAssertTrue(state.selectedNoteIDs.isEmpty)
        }
        state.restoreAllClips()
        XCTAssertFalse(state.isTimelineEdited)
        state.closeProject()
    }

    /// 导出四种内容都只用保留的片段；响度补偿按成品测
    @MainActor
    func testExportAndLoudnessUseEditedTimeline() async throws {
        let state = try await loaded(seconds: 4, backing: true)
        let sr = try XCTUnwrap(state.project?.sampleRate)
        XCTAssertTrue(state.splitClip(at: 1.0))
        XCTAssertTrue(state.splitClip(at: 2.5))
        state.deleteClips([1])
        let segs = TimelineEdit.segments(state.project?.clips, sampleRate: sr, frameCount: state.vocalOriginal.count)
        let kept = TimelineEdit.outputLength(segs)
        XCTAssertEqual(Double(kept), (state.recordingDuration - 1.5) * sr, accuracy: 2)

        // 响度补偿 = 按剪辑后的成品算
        _ = await R3.wait(60) { !state.isMeasuringLoudness }
        let mix = state.mixSettings
        let e = TimelineEdit.apply(vocal: state.vocalTuned, backing: state.backing, clips: state.project?.clips, sampleRate: sr)
        let expected = MixRenderer.makeupGainDb(vocal: e.vocal, backing: e.backing, sampleRate: sr, settings: mix)
        XCTAssertEqual(state.makeupGainDb, expected, accuracy: 0.05, "响度补偿应按剪辑后的成品测")

        let outDir = tmp.appendingPathComponent("剪辑导出", isDirectory: true)
        for content in ExportContent.allCases {
            let url = outDir.appendingPathComponent("\(content.rawValue).wav")
            state.exportResult = nil
            state.export(to: url, format: .wav32f, content: content)
            let done = await R3.wait(300) { state.busy == nil && (state.exportResult != nil || state.errorMessage != nil) }
            XCTAssertTrue(done)
            XCTAssertNil(state.errorMessage)
            let back = try AudioFileIO.read(url)
            // 干声和伴奏与成品严格等长；带效果的结尾多留混响/延迟尾巴（≤ MixRenderer.tailSeconds）
            if content == .tunedDryVocal || content == .backing {
                XCTAssertEqual(back.frameCount, kept, "导出 \(content) 长度")
            } else {
                XCTAssertGreaterThanOrEqual(back.frameCount, kept, "导出 \(content) 长度")
                XCTAssertLessThanOrEqual(back.frameCount, kept + Int((MixRenderer.tailSeconds(for: mix) * sr).rounded(.up)) + 1)
            }
            XCTAssertFalse(back.channels.contains { $0.contains { !$0.isFinite } })
            // 成品开头、结尾淡入淡出：第一个样本接近 0
            XCTAssertLessThan(abs(back.channels[0][0]), 0.01, "\(content)：开头应淡入")
        }
        state.closeProject()
    }

    /// 旧工程（project.json 里没有 clips）打开是整段；被改坏的片段在打开时整理好
    @MainActor
    func testOldAndMessyProjectsOpen() async throws {
        let state = try await loaded(seconds: 3)
        let url = try XCTUnwrap(state.projectURL)
        state.closeProject()
        let json = try String(contentsOf: ProjectPackage.projectURL(in: url), encoding: .utf8)
        XCTAssertFalse(json.contains("\"clips\""))
        var ok = await R3.openAndWait(state, url)
        XCTAssertTrue(ok)
        XCTAssertFalse(state.isTimelineEdited)
        XCTAssertEqual(state.keptDuration, state.recordingDuration, accuracy: 1e-9)
        XCTAssertTrue(state.playback.segments.isEmpty)
        let d = state.recordingDuration
        state.closeProject()

        // 手改坏的片段：重叠、越界、倒过来
        var p = try ProjectPackage.load(url).project
        p.clips = [TimelineClip(start: 2.0, end: 99), TimelineClip(start: 0.5, end: 1.2), TimelineClip(start: 1.0, end: 1.5),
                   TimelineClip(start: 2.5, end: 2.2)]
        try ProjectPackage.save(p, to: url)
        ok = await R3.openAndWait(state, url)
        XCTAssertTrue(ok)
        XCTAssertNil(state.errorMessage)
        XCTAssertEqual(state.timelineClips, [TimelineClip(start: 0.5, end: 1.2), TimelineClip(start: 1.2, end: 1.5),
                                             TimelineClip(start: 2.0, end: d)])
        XCTAssertEqual(state.transport.currentTime, 0.5, accuracy: 1e-6, "打开时播放头放在第一个片段开头")
        state.closeProject()
    }
}
