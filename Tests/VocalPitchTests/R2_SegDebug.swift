import XCTest
@testable import VocalPitch

final class R2_SegDebug: XCTestCase {
    func testDebugPieces() throws {
        guard ProcessInfo.processInfo.environment["R2_HARNESS"] == "1" else { throw XCTSkip("只在 R2_HARNESS=1 时运行") }
        guard let (x, fs) = B2Support.readMono(B2Support.workDir + "/Vocal.wav") else { throw XCTSkip("没有素材") }
        let track = PitchDetector.analyze(x, sampleRate: fs)
        let n = track.frameCount
        let p = NoteSegmenter.Params(frameDuration: track.frameDuration)
        var raw = [Double](repeating: .nan, count: n)
        for i in 0..<n where track.frequencies[i] > 0 { raw[i] = PitchMath.hzToMidi(Double(track.frequencies[i])) }
        let med = NoteSegmenter.medianFilter5(raw)
        let segments = NoteSegmenter.voicedSegments(med, maxGap: p.gapFrames)
        let fd = track.frameDuration
        let windows: [(Double, Double)] = [(55.7, 56.7)]
        for (si, seg) in segments.enumerated() {
            let t0 = Double(seg.start) * fd, t1 = Double(seg.end) * fd
            guard windows.contains(where: { t0 < $0.1 && t1 > $0.0 }) else { continue }
            let r = NoteSegmenter.interpolatedSegment(med, seg.start, seg.end)
            let edge = min(r.count, p.refWindow)
            let lp = NoteSegmenter.median(r[0..<edge]), rp = NoteSegmenter.median(r[(r.count - edge)..<r.count])
            let s = NoteSegmenter.movingAverage(r, half: p.halfWindow, leftPad: lp, rightPad: rp)
            let m = NoteSegmenter.runningMedian(r, half: p.medianHalf, leftPad: lp, rightPad: rp)
            let cuts = NoteSegmenter.findCuts(r: r, s: s, m: m, p: p)
            B2Support.log("[R2] 段 \(si) \(String(format: "%.3f-%.3f", t0, t1)) 切点 \(cuts.map { String(format: "%.3f", Double(seg.start + $0) * fd) })")
            var bounds = [0] + cuts + [r.count]
            for k in 0..<(bounds.count - 1) {
                let a = seg.start + bounds[k], b = seg.start + bounds[k + 1]
                let pm = NoteSegmenter.medianPitch(med, a, b)
                let st = NoteSegmenter.stability(med, a, b, center: pm)
                let gl = NoteSegmenter.isGlide(med, a, b, center: pm)
                let ends = NoteSegmenter.glideEnds(med, a, b)
                B2Support.log("    片段 \(String(format: "%.3f-%.3f", Double(a) * fd, Double(b) * fd)) 长 \(b - a) 帧 音高 \(String(format: "%.2f", pm)) 稳定 \(String(format: "%.2f", st)) 滑音 \(gl) 头 \(String(format: "%.2f", ends.head)) 尾 \(String(format: "%.2f", ends.tail))")
            }
            bounds.removeAll()
        }
        B2Support.log("[R2] glideMax \(p.glideMaxFrames) minNote \(p.minNoteFrames)")
    }
}
