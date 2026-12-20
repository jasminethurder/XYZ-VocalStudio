import XCTest
import VocalPitch

/// 【R2】音符切分回归测试
final class R2_NoteSegmenterTests: XCTestCase {
    /// Vocal.wav 5.20–6.00 秒的真实音高（Hz，hop = 256 @ 44.1 kHz）：从无声进入一段约 150 ms、
    /// 从 F♯3 一路滑到 B3 的起音滑音，然后是 C4–D♭4 的音，再往上滑到 E♭4。
    /// 以前这段滑音被切成“6 帧碎片 + 滑音”两截，滑音想并到更近的碎片上又因为碎片太短而作罢，
    /// 最后两截拼成了一个只有滑音、没有稳定部分的小音块（中心约 57.96，会被自动修到 B♭3）。
    static let scoopHz: [Float] = [
        188.02, 191.37, 193.94, 198.51, 202.21, 205.16, 208.30, 211.08, 214.31, 217.44, 220.18, 222.64, 224.72, 227.37,
        229.55, 231.49, 233.64, 235.88, 237.91, 239.77, 241.35, 243.06, 244.92, 246.78, 248.81, 250.80, 253.09, 255.14,
        257.42, 259.23, 261.29, 262.73, 263.97, 264.96, 265.95, 266.68, 267.30, 267.79, 268.11, 268.12, 268.06, 267.61,
        267.38, 267.18, 267.15, 267.19, 267.37, 267.67, 267.98, 268.43, 268.87, 269.26, 269.91, 270.82, 272.04, 273.36,
        274.71, 275.82, 276.90, 277.98, 279.03, 279.95, 280.49, 280.82, 280.91, 280.88, 280.76, 280.66, 280.27, 279.65,
        278.93, 277.70, 276.48, 275.84, 275.84, 276.44, 276.89, 277.82, 278.40, 279.78, 282.82, 286.71, 295.26, 301.74,
        305.70, 308.33, 311.32, 313.91, 316.77, 319.47, 321.92, 323.41, 324.15, 324.67, 325.23, 325.37, 325.20, 324.72,
        323.69, 322.01, 320.13, 318.32, 316.94, 315.88, 315.62, 315.87, 316.13, 316.61, 316.85, 316.83, 316.76, 316.12,
        315.54, 315.05, 314.93, 315.80, 317.36, 318.27, 318.53, 318.13, 317.03, 313.49, 316.67,
    ]

    func testAttackScoopMergesIntoFollowingNote() {
        let pad = 50
        var f = [Float](repeating: 0, count: pad)
        f.append(contentsOf: Self.scoopHz)
        f.append(contentsOf: [Float](repeating: 0, count: pad))
        let track = PitchTrack(sampleRate: 44100, hopSize: 256, frequencies: f,
                               confidence: f.map { $0 > 0 ? 0.9 : 0 }, rmsDb: f.map { $0 > 0 ? -20 : -120 })
        let notes = NoteSegmenter.segment(track)
        let desc = notes.map { "[\($0.startFrame)-\($0.endFrame) \(String(format: "%.2f", $0.detectedMidi))]" }.joined(separator: " ")
        XCTAssertFalse(notes.isEmpty)
        // 第一个音从滑音开头开始，代表音高是后面的稳定部分（C4 附近），不是滑音本身
        XCTAssertEqual(notes.first?.startFrame, pad, "滑音应并进后一个音：\(desc)")
        XCTAssertGreaterThan(notes.first?.detectedMidi ?? 0, 59.8, "第一个音的中心应在稳定部分：\(desc)")
        // 不应出现中心落在滑音区间（F♯3–B♭3）里的音
        XCTAssertFalse(notes.contains { $0.detectedMidi < 59 }, "出现了只有滑音的音块：\(desc)")
        // 后面往 E♭4 的那个音仍然在
        XCTAssertTrue(notes.contains { abs($0.detectedMidi - 63.3) < 0.5 }, desc)
    }

    /// 整首 Vocal.wav：短（< 160 ms）、单向滑动超过 2 个半音、几乎没有稳定部分、又紧挨着别的音的“滑音音块”要很少
    func testFewGlideOnlyNotesOnRealVocal() throws {
        guard let (x, fs) = B2Support.readMono(B2Support.workDir + "/Vocal.wav") else { throw XCTSkip("没有素材") }
        let an = VocalAnalyzer.analyze(x, sampleRate: fs)
        let track = an.track
        let maxFrames = Int(0.16 * fs / Double(track.hopSize))
        var glideOnly: [String] = []
        for (k, n) in an.notes.enumerated() where n.endFrame - n.startFrame < maxFrames {
            let touching = (k > 0 && an.notes[k - 1].endFrame == n.startFrame)
                || (k + 1 < an.notes.count && an.notes[k + 1].startFrame == n.endFrame)
            guard touching else { continue }
            var v: [Double] = []
            for i in n.frameRange where track.isVoiced(i) { v.append(PitchMath.hzToMidi(Double(track.frequencies[i]))) }
            guard v.count >= 4, let lo = v.min(), let hi = v.max(), hi - lo >= 2 else { continue }
            let head = (v[0] + v[1]) / 2, tail = (v[v.count - 1] + v[v.count - 2]) / 2
            let stable = v.filter { abs($0 - n.detectedMidi) <= 0.35 }.count
            if abs(tail - head) >= 0.6 * (hi - lo) && Double(stable) / Double(v.count) < 0.5 {
                glideOnly.append(String(format: "%.2fs(%.1f→%.1f)", Double(n.startFrame) * track.frameDuration, head, tail))
            }
        }
        B2Support.log("[R2] 共 \(an.notes.count) 个音，只有滑音的短音块 \(glideOnly.count) 个：\(glideOnly.joined(separator: ", "))")
        XCTAssertLessThanOrEqual(glideOnly.count, 1)
        XCTAssertGreaterThanOrEqual(an.notes.count, 200)
        XCTAssertLessThanOrEqual(an.notes.count, 300)
    }
}
