import XCTest
import VocalCore
import VocalDSP
@testable import VocalStudio

// V2（最后一轮验证）：合并后跨领域问题的回归测试
//   - PlaybackEngine 的秒 → 样本换算：NaN/∞/超大值不能崩溃（直接 Int(...) 会崩）
//   - 声像标签遇到 NaN 不崩溃
//   - 导出面板、导出完成弹窗里的响度/真峰值用“−”而不是连字符
//   - 时间刻度的负号也用“−”

@MainActor
final class V2_VerifyFixTests: XCTestCase {

    func testClampedFrameHandlesNonFiniteAndHugeValues() {
        let n = 44_100 * 10
        XCTAssertEqual(PlaybackEngine.clampedFrame(.nan, frameCount: n), 0)
        XCTAssertEqual(PlaybackEngine.clampedFrame(.infinity, frameCount: n), n)
        XCTAssertEqual(PlaybackEngine.clampedFrame(-.infinity, frameCount: n), 0)
        XCTAssertEqual(PlaybackEngine.clampedFrame(1e300, frameCount: n), n)
        XCTAssertEqual(PlaybackEngine.clampedFrame(-1e300, frameCount: n), 0)
        XCTAssertEqual(PlaybackEngine.clampedFrame(-5, frameCount: n), 0)
        XCTAssertEqual(PlaybackEngine.clampedFrame(1234.5, frameCount: n), 1235)
        XCTAssertEqual(PlaybackEngine.clampedFrame(1234.9, frameCount: n, rounding: .down), 1234)
        XCTAssertEqual(PlaybackEngine.clampedFrame(10, frameCount: 0), 0)
    }

    /// 直接调用播放引擎（绕过 AppState 的夹值）：seek / setLoop 收到 NaN、∞、超大秒数时不崩溃，位置留在合法范围内
    func testPlaybackSeekAndLoopWithNonFiniteTimes() {
        let sr = 44_100.0
        let vocal = [Float](repeating: 0, count: Int(sr) * 2)
        let e = PlaybackEngine()
        e.offlineForTesting = true
        e.load(original: vocal, tuned: vocal, backing: nil, sampleRate: sr)
        for t in [Double.nan, .infinity, -.infinity, 1e300, -1e300, 1e18] {
            e.seek(toTime: t)
            XCTAssertTrue((0...vocal.count).contains(e.currentFrame), "seek(\(t)) 后位置 \(e.currentFrame)")
            e.setLoop(enabled: true, start: t, end: 1)
            e.setLoop(enabled: true, start: 0, end: t)
        }
        e.seek(toTime: 1.5)
        XCTAssertEqual(e.currentFrame, Int(1.5 * sr))
    }

    func testPanLabelNonFinite() {
        XCTAssertEqual(InspectorPanSlider.label(.nan), "—")
        XCTAssertEqual(InspectorPanSlider.label(.infinity), "—")
        XCTAssertEqual(InspectorPanSlider.label(0), "居中")
        XCTAssertEqual(InspectorPanSlider.label(-0.3), "左 30")
        XCTAssertEqual(InspectorPanSlider.label(0.3), "右 30")
    }

    func testExportTextsUseRealMinusSign() {
        let master = MasterSettings(normalize: true, targetLUFS: -12, ceilingDbTP: -1.5, limiterEnabled: true)
        let a = ExportSheet.loudnessText(master: master, content: .fullMix)
        XCTAssertEqual(a.title, "响度：自动调到 −12 LUFS（偏响）")
        XCTAssertTrue(a.detail.hasPrefix("真峰值不超过 −1.5 dBTP"), a.detail)
        let dry = ExportSheet.loudnessText(master: master, content: .tunedDryVocal)
        XCTAssertTrue(dry.detail.contains("−1 dBFS"), dry.detail)
        var off = master
        off.normalize = false
        XCTAssertTrue(ExportSheet.loudnessText(master: off, content: .fullMix).detail.contains("真峰值不超过 −1.5 dBTP"))
        off.limiterEnabled = false
        XCTAssertTrue(ExportSheet.loudnessText(master: off, content: .vocalWithEffects).detail.contains("限幅器已关闭"))
        for c in ExportContent.allCases {
            let t = ExportSheet.loudnessText(master: master, content: c)
            XCTAssertFalse((t.title + t.detail).contains("-"), "\(c)：\(t)")
        }

        let r = ExportResult(url: URL(fileURLWithPath: "/tmp/a.wav"), content: .fullMix, format: .wav24,
                             integratedLUFS: -12.04, truePeakDb: -1.55, duration: 95)
        let summary = ContentView.exportSummary(r)
        XCTAssertTrue(summary.contains("综合响度 −12.0 LUFS，真峰值 −1.6 dBTP") || summary.contains("综合响度 −12.0 LUFS，真峰值 −1.5 dBTP"), summary)
        XCTAssertFalse(summary.split(separator: "\n").last!.contains("-"), summary)
    }

    func testNegativeTimeLabelUsesMinusSign() {
        XCTAssertEqual(PitchEditorMath.formatTime(-5, step: 1), "−0:05")
        XCTAssertEqual(PitchEditorMath.formatTime(65, step: 1), "1:05")
    }
}
