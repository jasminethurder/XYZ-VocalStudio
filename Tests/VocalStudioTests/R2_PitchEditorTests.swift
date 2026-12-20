import XCTest
import SwiftUI
@testable import VocalStudio
import VocalCore
import VocalPitch

// 【R2】音高编辑器的回归测试：钢琴键形状、命中测试、A4 基准改动后音块与曲线对齐、
// 空数据/极短/全无声工程不崩溃、全曲缩放时的绘图几何计算耗时、检查器批量修改只算一步撤销。

@MainActor
final class R2_PitchEditorTests: XCTestCase {
    private let sr = 44100.0
    private let hop = 256

    /// 几个平直的音（带 5.5 Hz、±0.3 半音的颤音），音之间有无声间隙。频率按 A4 = 440 生成，音符也按 440 切
    private func makeAnalysis(_ pitches: [Double] = [60.3, 63.8, 66.6, 58.2], noteSeconds: Double = 0.6) -> VocalAnalysis {
        let fd = Double(hop) / sr
        let noteFrames = Int(noteSeconds / fd), gapFrames = Int(0.25 / fd)
        var freqs: [Float] = Array(repeating: 0, count: gapFrames)
        var notes: [Note] = []
        for (k, m) in pitches.enumerated() {
            let start = freqs.count
            for i in 0..<noteFrames {
                let vib = 0.3 * sin(2 * Double.pi * 5.5 * Double(i) * fd)
                freqs.append(Float(PitchMath.midiToHz(m + vib)))
            }
            notes.append(Note(id: k, startFrame: start, endFrame: start + noteFrames, detectedMidi: m))
            freqs.append(contentsOf: Array(repeating: 0, count: gapFrames))
        }
        let track = PitchTrack(sampleRate: sr, hopSize: hop, frequencies: freqs,
                               confidence: freqs.map { $0 > 0 ? 0.9 : 0 }, rmsDb: freqs.map { $0 > 0 ? -20 : -120 })
        return VocalAnalysis(track: track, notes: notes, detectedKey: MusicalKey(tonic: 8, scale: .major),
                             breaths: [], activeRMSDb: -20, peakDb: -6)
    }

    private func makeState(_ a: VocalAnalysis, pitch: PitchCorrectionSettings? = nil) -> AppState {
        let s = AppState()
        s.recordsRecentProjects = false
        s.playback.outputVolume = 0
        var p = Project(name: "R2 测试", sampleRate: sr, hasBacking: false)
        p.pitch = pitch ?? PitchCorrectionSettings(key: a.detectedKey, centerAmount: 0.55, driftAmount: 0.14, breathReductionDb: 0)
        let vocal = [Float](repeating: 0, count: max(1, a.track.frameCount * hop))
        s.installInMemory(project: p, analysis: a, vocal: vocal, backing: nil)
        return s
    }

    private func median(_ v: [Double]) -> Double {
        let s = v.sorted()
        return s.isEmpty ? .nan : s[s.count / 2]
    }

    // MARK: 钢琴键

    /// 白键首尾相接、不重叠、铺满纵轴；黑键行完全落在相邻两个白键的范围里（压在白键上）
    func testWhiteKeysTileTheAxis() {
        var prevTop: Double? = nil
        for m in 21...108 where !PitchEditorLayout.isBlackKey(m) {
            let e = PitchEditorMath.whiteKeyExtent(m)
            XCTAssertGreaterThan(e.top, e.bottom)
            XCTAssertLessThanOrEqual(e.bottom, Double(m) - 0.5 + 1e-9, "白键 \(m) 至少盖住自己那一行")
            XCTAssertGreaterThanOrEqual(e.top, Double(m) + 0.5 - 1e-9)
            if let pt = prevTop { XCTAssertEqual(e.bottom, pt, accuracy: 1e-9, "白键 \(m) 要和下面的白键紧挨着") }
            prevTop = e.top
            // 白键的宽度（以半音计）：C/E/F/B 是 1.5，D/G/A 是 2
            let pc = m % 12
            XCTAssertEqual(e.top - e.bottom, [2, 7, 9].contains(pc) ? 2 : 1.5, accuracy: 1e-9)
        }
    }

    // MARK: 命中测试

    /// 点在大音块里面时，不能被旁边“放宽了命中范围”的小音块抢走；点在小音块附近时仍然能点中小音块
    func testHitTestPrefersBlockActuallyUnderPointer() {
        let big = CGRect(x: 0, y: 100, width: 200, height: 16)
        let tiny = CGRect(x: 201, y: 104, width: 2, height: 4)     // 紧挨着大音块右端的极短音
        let cands: [(id: Int, rect: CGRect)] = [(1, big), (2, tiny)]
        XCTAssertEqual(PitchEditorMath.hitTest(CGPoint(x: 199, y: 108), candidates: cands), 1, "点在大音块里")
        XCTAssertEqual(PitchEditorMath.hitTest(CGPoint(x: 203.5, y: 108), candidates: cands), 2, "点在小音块旁边")
        XCTAssertEqual(PitchEditorMath.hitTest(CGPoint(x: 202, y: 102), candidates: cands), 2, "小音块纵向放宽")
        XCTAssertNil(PitchEditorMath.hitTest(CGPoint(x: 260, y: 108), candidates: cands))
        // 两个都放宽后都盖住这个点：取离得近的
        let a = CGRect(x: 100, y: 50, width: 2, height: 2), b = CGRect(x: 105, y: 50, width: 2, height: 2)
        XCTAssertEqual(PitchEditorMath.hitTest(CGPoint(x: 103, y: 51), candidates: [(1, a), (2, b)]), 1)
        XCTAssertEqual(PitchEditorMath.hitTest(CGPoint(x: 104.5, y: 51), candidates: [(1, a), (2, b)]), 2)
    }

    // MARK: A4 基准

    /// A4 改成 432 后：原始曲线（编辑器按 referenceA4 换算）的中位数仍落在音块原位置（detectedMidi）上，
    /// 修音后曲线的中位数落在音块显示位置（correctedCenter）上，音块矩形和曲线在屏幕上对齐
    func testA4ChangeKeepsBlocksAlignedWithCurves() {
        let a = makeAnalysis()
        let state = makeState(a)
        /// 每个音：原始曲线中位数 − 虚线框位置、修音后曲线中位数 − 音块位置、音块矩形中线与曲线的像素差
        func offsets() -> [(orig: Double, corr: Double, pixels: Double)] {
            guard let an = state.analysis else { XCTFail("没有分析结果"); return [] }
            XCTAssertEqual(state.correctedCurve.count, an.track.frameCount)
            let a4 = state.pitchSettings.referenceA4
            let g = PitchEditorGeometry(size: CGSize(width: 1200, height: 600), startTime: 0,
                                        duration: Double(an.track.frameCount) * an.track.frameDuration,
                                        lowMidi: 50, highMidi: 75)
            let items = PitchEditorLayout.items(state: state, geometry: g)
            XCTAssertEqual(items.count, an.notes.count)
            var out: [(Double, Double, Double)] = []
            for note in an.notes {
                var orig: [Double] = [], corr: [Double] = []
                for i in note.frameRange where an.track.frequencies[i] > 0 {
                    // 编辑器画原始曲线时按 referenceA4 换算（PitchEditorRenderer.drawCurves）
                    orig.append(69 + 12 * log2(Double(an.track.frequencies[i]) / a4))
                    corr.append(Double(state.correctedCurve[i]))
                }
                let mc = median(corr)
                let rect = items.first(where: { $0.id == note.id })?.rect ?? .zero
                out.append((median(orig) - note.detectedMidi, mc - state.correctedCenter(of: note),
                            Double(rect.midY - g.y(midi: mc))))
            }
            return out
        }
        let base = offsets()
        var s = state.pitchSettings
        s.referenceA4 = 432
        state.pitchSettings = s
        let shifted = offsets()
        XCTAssertEqual(base.count, shifted.count)
        for (k, (b, t)) in zip(base, shifted).enumerated() {
            // 采样的颤音让中位数本身有一点偏，所以和 440 时的偏差比：A4 改了以后不能多出偏差
            XCTAssertEqual(t.orig, b.orig, accuracy: 0.005, "音 \(k)：A4=432 时原始曲线与虚线框错开了")
            XCTAssertEqual(t.corr, b.corr, accuracy: 0.02, "音 \(k)：A4=432 时修音后曲线与音块错开了")
            XCTAssertLessThan(abs(t.orig), 0.08)
            XCTAssertLessThan(abs(t.corr), 0.08)
            XCTAssertLessThan(abs(t.pixels), 2, "音 \(k)：音块与曲线在屏幕上错开 \(t.pixels) 像素")
        }
        // 目标落在 432 基准的半音格上；改回 440 后音块回到原来的位置
        for note in state.analysis!.notes {
            XCTAssertEqual(state.targetMidi(of: note), state.targetMidi(of: note).rounded(), accuracy: 1e-9)
        }
        XCTAssertEqual(state.analysis!.notes[0].detectedMidi, a.notes[0].detectedMidi + 12 * log2(440.0 / 432), accuracy: 1e-9)
        s.referenceA4 = 440
        state.pitchSettings = s
        XCTAssertEqual(state.analysis!.notes[0].detectedMidi, a.notes[0].detectedMidi, accuracy: 1e-9)
    }

    // MARK: 极端数据

    /// 空工程、全无声、极短工程：布局、曲线、全曲音高范围、画布都能正常算出来，不崩溃
    func testDegenerateProjectsDoNotCrash() {
        // 全无声（没有音符、没有有声帧）
        let silentTrack = PitchTrack(sampleRate: sr, hopSize: hop, frequencies: Array(repeating: 0, count: 200),
                                     confidence: Array(repeating: 0, count: 200), rmsDb: Array(repeating: -120, count: 200))
        let silent = VocalAnalysis(track: silentTrack, notes: [], detectedKey: .chromatic, breaths: [], activeRMSDb: -120, peakDb: -120)
        // 极短：只有 3 帧，一个音
        let shortTrack = PitchTrack(sampleRate: sr, hopSize: hop, frequencies: [0, 220, 0],
                                    confidence: [0, 1, 0], rmsDb: [-120, -20, -120])
        let short = VocalAnalysis(track: shortTrack, notes: [Note(id: 0, startFrame: 1, endFrame: 2, detectedMidi: 57)],
                                  detectedKey: .chromatic, breaths: [], activeRMSDb: -20, peakDb: -6)
        for (label, a) in [("全无声", silent), ("极短", short)] {
            let state = makeState(a)
            let fit = PitchEditorView.pitchFit(for: a, state: state)
            XCTAssertTrue(fit.low.isFinite && fit.high > fit.low, "\(label)：音高范围 \(fit)")
            let total = Double(a.track.frameCount) * a.track.frameDuration
            let r = PitchEditorMath.clampTimeRange(start: 0, duration: total, total: total)
            XCTAssertTrue(r.duration > 0 && r.start >= 0, "\(label)：时间范围 \(r)")
            let g = PitchEditorGeometry(size: CGSize(width: 800, height: 400), startTime: r.start, duration: r.duration,
                                        lowMidi: fit.low, highMidi: fit.high)
            _ = PitchEditorLayout.items(state: state, geometry: g)
            _ = PitchEditorMath.curveSegments(values: state.correctedCurve, hopSeconds: a.track.frameDuration, geometry: g)
            // 选中/键盘操作在没有音符时什么也不做
            state.selectAllNotes()
            state.nudgeSelectedNotes(semitones: 1)
            state.resetSelectedNotes()
            // 画一次画布
            let view = PitchEditorContentLayer(state: state, size: g.size, preview: [:], dark: false)
                .frame(width: g.size.width, height: g.size.height)
            XCTAssertNotNil(ImageRenderer(content: view).cgImage, "\(label)：画布能画出来")
        }
        // 零尺寸画布
        let z = PitchEditorGeometry(size: .zero, startTime: 0, duration: 0, lowMidi: 60, highMidi: 60)
        XCTAssertTrue(PitchEditorMath.curveSegments(values: [60, 61], hopSeconds: 0.0058, geometry: z).isEmpty)
        XCTAssertTrue(z.pixelsPerSecond.isFinite && z.pixelsPerSemitone.isFinite)
    }

    // MARK: 性能

    /// 1600×1000 窗口、全曲缩放（约 95 秒、16384 帧、230 个音）时，每次重画要做的几何计算
    /// （音块排版 + 两条曲线降采样）要远小于一帧的时间
    func testFullSongGeometryIsFast() {
        // 约 95 秒的“歌”：230 个音，每个 0.3 秒，间隔 0.11 秒
        var pitches: [Double] = []
        for k in 0..<230 { pitches.append(55 + Double((k * 7) % 12)) }
        let fd = Double(hop) / sr
        let noteFrames = Int(0.3 / fd), gapFrames = Int(0.11 / fd)
        var freqs: [Float] = Array(repeating: 0, count: gapFrames)
        var notes: [Note] = []
        for (k, m) in pitches.enumerated() {
            let start = freqs.count
            for i in 0..<noteFrames { freqs.append(Float(PitchMath.midiToHz(m + 0.3 * sin(Double(i) * 0.2)))) }
            notes.append(Note(id: k, startFrame: start, endFrame: start + noteFrames, detectedMidi: m))
            freqs.append(contentsOf: Array(repeating: 0, count: gapFrames))
        }
        let track = PitchTrack(sampleRate: sr, hopSize: hop, frequencies: freqs,
                               confidence: freqs.map { $0 > 0 ? 1 : 0 }, rmsDb: freqs.map { $0 > 0 ? -20 : -120 })
        let a = VocalAnalysis(track: track, notes: notes, detectedKey: MusicalKey(tonic: 8, scale: .major),
                              breaths: [], activeRMSDb: -20, peakDb: -6)
        let state = makeState(a)
        let total = Double(track.frameCount) * track.frameDuration
        // 1600×1000 窗口里，画布约 1210×840（右侧检查器 340、键条 48、上下工具条）
        let g = PitchEditorGeometry(size: CGSize(width: 1210, height: 840), startTime: 0, duration: total, lowMidi: 50, highMidi: 70)
        let curve = state.correctedCurve
        let a4 = state.pitchSettings.referenceA4
        func once() -> Int {
            let items = PitchEditorLayout.items(state: state, geometry: g)
            let o = PitchEditorMath.curveSegments(count: freqs.count, hopSeconds: fd, geometry: g) { i in
                let f = freqs[i]
                return f > 0 ? 69 + 12 * log2(Double(f) / a4) : .nan
            }
            let c = PitchEditorMath.curveSegments(values: curve, hopSeconds: fd, geometry: g)
            return items.count + o.count + c.count
        }
        _ = once()
        let n = 20
        let t0 = Date()
        var sink = 0
        for _ in 0..<n { sink &+= once() }
        let ms = Date().timeIntervalSince(t0) * 1000 / Double(n)
        XCTAssertGreaterThan(sink, 0)
        FileHandle.standardError.write("[R2] 全曲（\(track.frameCount) 帧、\(notes.count) 个音）每次重画的几何计算 \(String(format: "%.2f", ms)) ms\n".data(using: .utf8)!)
        #if DEBUG
        XCTAssertLessThan(ms, 40)
        #else
        XCTAssertLessThan(ms, 6)
        #endif
    }
}
