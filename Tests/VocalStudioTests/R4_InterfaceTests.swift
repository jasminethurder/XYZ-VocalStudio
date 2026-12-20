import XCTest
import SwiftUI
import VocalCore
@testable import VocalStudio

// R4：界面层的回归测试（数值显示格式、拖动 = 一步撤销、概览循环区拖动、表头刻度、音色匹配小图文字不重叠、导出默认值等）

final class R4_ValueFormatTests: XCTestCase {
    func testUnitsHaveConsistentSpacing() {
        XCTAssertEqual(ValueFormat.string(90, unit: "Hz", decimals: 0), "90 Hz")
        XCTAssertEqual(ValueFormat.string(1750, unit: "Hz", decimals: 0), "1.75 kHz")
        XCTAssertEqual(ValueFormat.string(12000, unit: "Hz", decimals: 0), "12.0 kHz")
        XCTAssertEqual(ValueFormat.string(440, unit: "Hz", decimals: 1), "440.0 Hz")
        XCTAssertEqual(ValueFormat.string(-4, unit: " dB", decimals: 1), "−4.0 dB", "负号统一用“−”")
        XCTAssertEqual(ValueFormat.string(6.8, unit: " dB", decimals: 1, signed: true), "+6.8 dB", "可正可负的参数正数带“+”")
        XCTAssertEqual(ValueFormat.string(0, unit: " dB", decimals: 1, signed: true), "0.0 dB")
        XCTAssertEqual(ValueFormat.string(6, unit: "dB", decimals: 1), "6.0 dB", "单位前没写空格也要统一成带空格")
        XCTAssertEqual(ValueFormat.string(60, unit: "ms", decimals: 0), "60 ms")
        XCTAssertEqual(ValueFormat.string(0.45, unit: " s", decimals: 2), "0.45 s")
        XCTAssertEqual(ValueFormat.string(-12, unit: " LUFS", decimals: 1), "−12.0 LUFS")
        XCTAssertEqual(ValueFormat.string(-1.5, unit: " dBTP", decimals: 1), "−1.5 dBTP")
        XCTAssertEqual(ValueFormat.string(12, unit: "音分", decimals: 0), "12 音分")
        XCTAssertEqual(ValueFormat.string(55, unit: "%", decimals: 0), "55%")
        XCTAssertEqual(ValueFormat.string(2.2, unit: ":1", decimals: 1), "2.2:1")
        XCTAssertEqual(ValueFormat.string(0.8, unit: "", decimals: 2), "0.80")
        XCTAssertEqual(ValueFormat.string(-0.04, unit: " dB", decimals: 1), "0.0 dB", "不显示 −0.0")
        XCTAssertEqual(ValueFormat.string(-0.04, unit: " dB", decimals: 1, signed: true), "0.0 dB")
        // 频响曲线下方的标签和滑杆写法一致
        XCTAssertEqual(EQFormat.hz(90), "90 Hz")
        XCTAssertEqual(EQFormat.hz(84.5), "84.5 Hz")
        XCTAssertEqual(EQFormat.db(-4), ValueFormat.string(-4, unit: " dB", decimals: 1, signed: true))
        XCTAssertEqual(EQFormat.db(6.8), ValueFormat.string(6.8, unit: " dB", decimals: 1, signed: true))
    }

    func testTypedValuesAcceptUnitsAndKiloHertz() {
        XCTAssertEqual(ValueFormat.parse("1.5k", unit: "Hz"), 1500)
        XCTAssertEqual(ValueFormat.parse("2 kHz", unit: "Hz"), 2000)
        XCTAssertEqual(ValueFormat.parse("90 Hz", unit: "Hz"), 90)
        XCTAssertEqual(ValueFormat.parse("-3dB", unit: " dB"), -3)
        XCTAssertEqual(ValueFormat.parse("3,5", unit: " dB"), 3.5)
        XCTAssertEqual(ValueFormat.parse("−6", unit: " dB"), -6)
        XCTAssertEqual(ValueFormat.parse("55%", unit: "%"), 55)
        XCTAssertNil(ValueFormat.parse("abc", unit: ""))
        XCTAssertNil(ValueFormat.parse("", unit: " dB"))
    }
}

final class R4_EditGestureTests: XCTestCase {
    /// 一次拖动（中间停顿超过 0.6 秒的自动合并窗口）也只算一步撤销
    @MainActor func testSliderDragIsOneUndoStep() {
        let s = AppState()
        DemoProject.install(s)
        XCTAssertFalse(s.canUndo)
        let original = s.mixSettings.vocal.volumeDb
        let actions = EditGestureActions(begin: { s.beginEditGesture() }, end: { s.endEditGesture() })

        actions.changed(true)
        for step in 1...3 {
            s.mixSettings.vocal.volumeDb = original + Double(step)
            Thread.sleep(forTimeInterval: 0.65)
        }
        actions.changed(false)
        XCTAssertFalse(s.isInEditGesture)

        s.undo()
        XCTAssertEqual(s.mixSettings.vocal.volumeDb, original, accuracy: 1e-9, "一步撤销就回到拖动之前")
        XCTAssertFalse(s.canUndo, "整个拖动只应该占一步撤销")
    }

    /// 对照：不包在手势里、间隔超过合并窗口的修改是分开的几步（证明上面的测试确实测到了手势分组）
    @MainActor func testSeparateEditsWithoutGestureAreSeparateSteps() {
        let s = AppState()
        DemoProject.install(s)
        let original = s.mixSettings.vocal.volumeDb
        s.mixSettings.vocal.volumeDb = original + 1
        Thread.sleep(forTimeInterval: 0.65)
        s.mixSettings.vocal.volumeDb = original + 2
        s.undo()
        XCTAssertEqual(s.mixSettings.vocal.volumeDb, original + 1, accuracy: 1e-9)
        XCTAssertTrue(s.canUndo)
    }

    /// 默认的环境值（没有注入时）什么也不做，不会崩
    func testDefaultActionsAreNoOps() {
        let a = EditGestureActions()
        a.changed(true)
        a.changed(false)
    }
}

final class R4_OverviewLoopTests: XCTestCase {
    // 宽 1000 pt、时长 100 秒：1 秒 = 10 pt；循环区 30–50 秒 = 300–500 pt；编辑区 0–10 秒
    private func mode(_ x: CGFloat, _ y: CGFloat, loop: (Double, Double) = (30, 50), option: Bool = false) -> OverviewHit.Mode {
        OverviewHit.mode(at: CGPoint(x: x, y: y), width: 1000, duration: 100, rulerHeight: 16,
                         visibleStart: 0, visibleDuration: 10, loopStart: loop.0, loopEnd: loop.1, option: option)
    }

    func testRulerHitModes() {
        XCTAssertEqual(mode(400, 8), .loopMove, "在刻度条上点循环条中间 = 整体移动")
        XCTAssertEqual(mode(302, 8), .loopStart)
        XCTAssertEqual(mode(497, 8), .loopEnd)
        XCTAssertEqual(mode(700, 8), .loopNew, "循环区外 = 新建循环区")
        XCTAssertEqual(mode(400, 8, loop: (0, 0)), .loopNew, "没有循环区时只能新建")
        XCTAssertEqual(mode(400, 40, option: true), .loopMove, "按住 ⌥ 在波形区也能拖循环区")
    }

    func testWaveformHitModesUnchanged() {
        XCTAssertEqual(mode(50, 40), .moveFrame)
        XCTAssertEqual(mode(1, 40), .resizeLeft)
        XCTAssertEqual(mode(99, 40), .resizeRight)
        XCTAssertEqual(mode(400, 40), .scrub, "波形区里点循环区不影响原来的跳转")
    }

    func testTinyLoopPicksNearestEdge() {
        // 循环区只有 0.5 秒（5 pt），两端抓取范围重叠时按离哪端近来选
        XCTAssertEqual(mode(299, 8, loop: (30, 30.5)), .loopStart)
        XCTAssertEqual(mode(306, 8, loop: (30, 30.5)), .loopEnd)
    }

    func testLoopDragMath() {
        var r = OverviewHit.movedLoop(start: 30, end: 50, by: 15, duration: 100)
        XCTAssertEqual(r.0, 45, accuracy: 1e-9); XCTAssertEqual(r.1, 65, accuracy: 1e-9)
        r = OverviewHit.movedLoop(start: 30, end: 50, by: 80, duration: 100)
        XCTAssertEqual(r.0, 80, accuracy: 1e-9); XCTAssertEqual(r.1, 100, accuracy: 1e-9, "移到头不超出歌曲结尾，长度不变")
        r = OverviewHit.movedLoop(start: 30, end: 50, by: -80, duration: 100)
        XCTAssertEqual(r.0, 0, accuracy: 1e-9); XCTAssertEqual(r.1, 20, accuracy: 1e-9)
        r = OverviewHit.loopWithStart(60, end: 50)
        XCTAssertEqual(r.0, 50 - OverviewHit.minLoop, accuracy: 1e-9, "左端拖过右端时保留最短长度")
        r = OverviewHit.loopWithEnd(10, start: 30, duration: 100)
        XCTAssertEqual(r.1, 30 + OverviewHit.minLoop, accuracy: 1e-9)
        r = OverviewHit.loopWithEnd(200, start: 30, duration: 100)
        XCTAssertEqual(r.1, 100, accuracy: 1e-9)
    }

    /// 拖动循环区后 AppState 里的循环区和开关正确
    @MainActor func testMovingLoopUpdatesState() {
        let s = AppState()
        DemoProject.install(s)
        s.setLoop(start: 4, end: 8)
        s.setLoopEnabled(false)
        let r = OverviewHit.movedLoop(start: s.transport.loopStart, end: s.transport.loopEnd, by: 3, duration: s.transport.duration)
        s.setLoop(start: r.0, end: r.1)
        XCTAssertEqual(s.transport.loopStart, 7, accuracy: 1e-9)
        XCTAssertEqual(s.transport.loopEnd, 11, accuracy: 1e-9)
        XCTAssertTrue(s.transport.loopEnabled, "拖动循环区就是想循环，自动打开")
    }
}

final class R4_LayoutTests: XCTestCase {
    func testMeterScaleLabelsNeverCollide() {
        for w in stride(from: CGFloat(110), through: 320, by: 10) {
            let marks = PeakMeterScale.visibleMarks(width: w)
            XCTAssertTrue(marks.contains(0), "宽 \(w)：0 dB 刻度一定要有")
            XCTAssertTrue(marks.contains(-60), "宽 \(w)：左端 -60 一定要有")
            let xs = marks.map { CGFloat(($0 + 60) / 60) * w }.sorted()
            for (a, b) in zip(xs, xs.dropFirst()) {
                XCTAssertGreaterThanOrEqual(b - a, PeakMeterScale.minSpacing - 0.01, "宽 \(w) 时刻度 \(marks) 挤在一起")
            }
        }
        XCTAssertEqual(PeakMeterScale.visibleMarks(width: 260), [0, -6, -12, -20, -40, -60], "宽的时候全部显示")
    }

    func testToneMatchCurveLabelsDoNotOverlap() {
        for size in [CGSize(width: 270, height: 60), CGSize(width: 300, height: 54), CGSize(width: 220, height: 60),
                     CGSize(width: 400, height: 60)] {
            let lay = ToneMatchCurve.layout(size: size)
            let frames = lay.labels.map { ToneMatchCurve.estimatedFrame($0.text, at: $0.at, anchor: $0.anchor) }
            for i in frames.indices {
                XCTAssertGreaterThanOrEqual(frames[i].minX, -0.5, "\(lay.labels[i].text) 超出左边")
                XCTAssertLessThanOrEqual(frames[i].maxX, size.width + 0.5, "\(lay.labels[i].text) 超出右边")
                XCTAssertLessThanOrEqual(frames[i].maxY, size.height + 0.5, "\(lay.labels[i].text) 超出下边")
                XCTAssertFalse(frames[i].intersects(lay.plot.insetBy(dx: 1, dy: 1)), "\(lay.labels[i].text) 压在曲线区上")
                for j in frames.indices where j > i {
                    XCTAssertFalse(frames[i].intersects(frames[j]),
                                   "\(size)：刻度“\(lay.labels[i].text)”和“\(lay.labels[j].text)”重叠")
                }
            }
        }
    }
}

final class R4_DefaultsTests: XCTestCase {
    func testExportDefaultsAreFullMixWav24() {
        XCTAssertEqual(ExportSheet.defaultContent, .fullMix)
        XCTAssertEqual(ExportSheet.defaultFormat, .wav24)
        XCTAssertEqual(ExportSheet.effectiveContent(.backing, hasBacking: false), .fullMix, "没有伴奏时不能导出“只要伴奏”")
        XCTAssertEqual(ExportSheet.effectiveContent(.backing, hasBacking: true), .backing)
        XCTAssertEqual(ExportSheet.effectiveContent(.vocalWithEffects, hasBacking: false), .vocalWithEffects)
    }

    func testTuneStatusShownOnlyOnce() {
        // 音高编辑器自己有“正在更新修音…”提示；播放条只在看不到编辑器时显示，两处不会同时出现
        XCTAssertFalse(TransportBar.showsTuneStatus(isRendering: true, centerView: .pitchEditor))
        XCTAssertTrue(TransportBar.showsTuneStatus(isRendering: true, centerView: .eqCurve))
        XCTAssertFalse(TransportBar.showsTuneStatus(isRendering: false, centerView: .eqCurve))
    }

    func testEveryBuiltInPresetHasASummaryForThePicker() {
        for p in PresetLibrary.builtIn {
            XCTAssertFalse(p.summary.trimmingCharacters(in: .whitespaces).isEmpty, "预设“\(p.name)”在预设面板里没有说明")
        }
    }

    func testWelcomeExplainsTheWholeFlow() {
        let titles = WelcomeSteps.steps.map(\.title).joined(separator: " ")
        for word in ["拖入", "修音", "音色", "混响", "导出"] {
            XCTAssertTrue(titles.contains(word), "欢迎页三步说明缺少“\(word)”")
        }
    }
}
