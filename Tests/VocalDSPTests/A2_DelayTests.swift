import XCTest
import VocalDSP

final class A2_DelayTests: XCTestCase {
    let fs = 44100.0

    /// 回声时间与反馈衰减正确，输出 100% 湿声
    func testEchoTimesAndFeedback() {
        let d = StereoDelay(sampleRate: fs, maxBlockSize: 512)
        d.update(DelaySettings(enabled: true, leftMs: 100, rightMs: 150, feedback: 0.5, lowCutHz: 20, highCutHz: 20000, levelDb: 0, duckingDb: 0))
        var x = [Float](repeating: 0, count: Int(0.5 * fs))
        x[0] = 1
        let (l, r) = A2T.runDelay(d, x)
        XCTAssertLessThan(max(abs(l[0]), abs(r[0])), 1e-9, "输出应为纯湿声")
        func argmax(_ a: [Float], _ range: Range<Int>) -> Int { range.max { abs(a[$0]) < abs(a[$1]) }! }
        let l1 = argmax(l, 0..<6000), l2 = argmax(l, 6000..<11000)
        let r1 = argmax(r, 0..<8000)
        print("[A2] 延迟回声位置 L1=\(l1) L2=\(l2) R1=\(r1)，幅度 \(l[l1]) \(l[l2])")
        XCTAssertLessThan(abs(l1 - 4410), 4)
        XCTAssertLessThan(abs(l2 - 8820), 6)
        XCTAssertLessThan(abs(r1 - 6615), 4)
        // 两次回声的能量比 ≈ feedback²
        let e1 = l[(l1 - 200)..<(l1 + 200)].reduce(0) { $0 + $1 * $1 }
        let e2 = l[(l2 - 200)..<(l2 + 200)].reduce(0) { $0 + $1 * $1 }
        XCTAssertEqual(Double(sqrt(e2 / e1)), 0.5, accuracy: 0.05)
    }

    /// 反馈回路里的高切让回声越来越暗
    func testFeedbackFilteringDarkens() {
        let d = StereoDelay(sampleRate: fs, maxBlockSize: 512)
        d.update(DelaySettings(enabled: true, leftMs: 100, rightMs: 100, feedback: 0.8, lowCutHz: 300, highCutHz: 3000, levelDb: 0, duckingDb: 0))
        var x = [Float](repeating: 0, count: Int(0.6 * fs))
        x[0] = 1
        let (l, _) = A2T.runDelay(d, x)
        let echo1 = Array(l[4000..<8000]), echo4 = Array(l[17200..<21200])
        let hf1 = A2T.rms(A2T.highPass4(echo1, f: 4000)) / A2T.rms(echo1)
        let hf4 = A2T.rms(A2T.highPass4(echo4, f: 4000)) / max(A2T.rms(echo4), 1e-12)
        XCTAssertLessThan(hf4, hf1)
    }

    /// feedback 上限 0.85：给 5 也不会发散
    func testFeedbackCappedStable() {
        let d = StereoDelay(sampleRate: fs, maxBlockSize: 1024)
        d.update(DelaySettings(enabled: true, leftMs: 10, rightMs: 13, feedback: 5, lowCutHz: 20, highCutHz: 20000, levelDb: 0, duckingDb: 0))
        let x = A2T.noise(Int(30 * fs), amp: 0.5)
        let (l, r) = A2T.runDelay(d, x, block: 1024)
        XCTAssertTrue(A2T.allFinite(l) && A2T.allFinite(r))
        let a = A2T.rms(l[Int(10 * fs)..<Int(20 * fs)]), b = A2T.rms(l[Int(20 * fs)...])
        print(String(format: "[A2] 延迟 feedback=5（截到 0.85）：10–20 s RMS %.3f，20–30 s RMS %.3f", a, b))
        XCTAssertLessThan(b / a, 1.2)
        XCTAssertLessThan(b, 3)   // 0.85 的反馈：稳态增益约 1/(1−0.85)
    }

    /// 延迟时间大幅变化时没有咔哒声（交叉淡化）
    func testTimeChangesAreSmooth() {
        let total = Int(6 * fs)
        let x = A2T.sine(total, freq: 220, amp: 0.3)
        let d = StereoDelay(sampleRate: fs, maxBlockSize: 256)
        var s = DelaySettings(enabled: true, leftMs: 220, rightMs: 330, feedback: 0.6, lowCutHz: 100, highCutHz: 3000, levelDb: 0, duckingDb: 0)
        d.update(s)
        var l = [Float](repeating: 0, count: total), r = l
        var i = 0, step = 0
        while i < total {
            let n = min(256, total - i)
            if i > 0 && i % (256 * 13) == 0 {
                step += 1
                s.leftMs = [220, 700, 35, 1500, 5][step % 5]
                s.rightMs = [330, 90, 1200, 12, 600][step % 5]
                s.feedback = step % 2 == 0 ? 0.85 : 0.1
                s.highCutHz = step % 2 == 0 ? 3000 : 1500
                d.update(s)
            }
            x.withUnsafeBufferPointer { xp in
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        d.process(input: xp.baseAddress! + i, outL: lp.baseAddress! + i, outR: rp.baseAddress! + i, frameCount: n)
                    }
                }
            }
            i += n
        }
        XCTAssertTrue(A2T.allFinite(l) && A2T.allFinite(r))
        let p = max(A2T.peak(A2T.highPass4(l, f: 4000)[...]), A2T.peak(A2T.highPass4(r, f: 4000)[...]))
        print(String(format: "[A2] 延迟时间跳变：4 kHz 以上瞬态峰值 %.1f dBFS", 20 * log10(Double(max(p, 1e-12)))))
        XCTAssertLessThan(p, 0.01)
    }

    func testBlockSizeIndependentAndReset() {
        let x = A2T.noise(Int(1.5 * fs), amp: 0.3)
        var outs = [[Float]]()
        for block in [1, 64, 999] {
            let d = StereoDelay(sampleRate: fs, maxBlockSize: 1024)
            d.update(DelaySettings(enabled: true, leftMs: 217, rightMs: 326, feedback: 0.5, lowCutHz: 400, highCutHz: 5000, levelDb: -20, duckingDb: 6))
            let (l, r) = A2T.runDelay(d, x, block: block)
            outs.append(l + r)
        }
        for o in outs.dropFirst() {
            var m: Float = 0
            for i in 0..<o.count { m = max(m, abs(o[i] - outs[0][i])) }
            XCTAssertLessThan(m, 1e-7)
        }
        let d = StereoDelay(sampleRate: fs, maxBlockSize: 1024)
        _ = A2T.runDelay(d, x)
        d.reset()
        let (l, _) = A2T.runDelay(d, [Float](repeating: 0, count: 20000))
        XCTAssertEqual(A2T.peak(l[...]), 0)
    }
}
