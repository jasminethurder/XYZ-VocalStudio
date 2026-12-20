import XCTest
import SwiftUI
import AppKit
import VocalCore
import VocalDSP
@testable import VocalStudio

// P2：最后一轮界面收尾的回归测试
//   - 动态页新加的“底噪压低”：每个控件都绑到 state.mixSettings.vocal.noiseGate，一次拖动 = 一步撤销
//   - 负号统一用“−”（表头刻度、响度读数、目标响度按钮、压缩曲线说明、空间页合计、说明文字）
//   - 让位等 dB 参数只显示一位小数
//   - 忙碌面板：背后压暗、卡片清楚（浅色/深色）

// MARK: - 底噪压低控件

final class P2_NoiseGateControlTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("P2-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tmp { try? FileManager.default.removeItem(at: tmp) }
    }

    /// 不碰用户目录的 AppState + 内存里的演示工程
    @MainActor private func makeState() -> AppState {
        let s = R3.makeState(dir: tmp)
        DemoProject.install(s)
        return s
    }

    /// 参数表和 NoiseGateSettings 的注释一致：范围、默认值都在范围内、每个字段都有控件
    @MainActor func testParamTableCoversEveryFieldWithDocumentedRanges() {
        let expected: [(WritableKeyPath<NoiseGateSettings, Double>, ClosedRange<Double>)] = [
            (\.thresholdDb, -75 ... -30), (\.rangeDb, 0...24), (\.holdMs, 0...300),
            (\.releaseMs, 20...1000), (\.ratio, 1...4), (\.attackMs, 0.5...20),
        ]
        let all = NoiseGateSection.allParams
        XCTAssertEqual(all.count, expected.count, "六个数值参数都要有控件")
        XCTAssertEqual(Set(all.map(\.title)).count, all.count, "标题不能重复（ForEach 用标题当 id）")
        let d = NoiseGateSettings()
        for (kp, range) in expected {
            guard let p = all.first(where: { $0.keyPath == kp }) else { XCTFail("缺少 \(kp) 的控件"); continue }
            XCTAssertEqual(p.range, range, "“\(p.title)”的范围")
            XCTAssertTrue(p.range.contains(d[keyPath: kp]), "“\(p.title)”的默认值在范围内")
            XCTAssertFalse(p.help.isEmpty, "“\(p.title)”要有一句白话说明")
            if p.logarithmic { XCTAssertGreaterThan(p.range.lowerBound, 0, "对数滑杆下限要大于 0") }
            if p.unit.trimmingCharacters(in: .whitespaces) == "dB" {
                XCTAssertEqual(p.decimals, 1, "dB 统一一位小数")
            }
        }
        // 一直露出来的是阈值和最多压低；保持/释放/比例收在“更多”里
        XCTAssertEqual(NoiseGateSection.mainParams.map(\.keyPath), [\NoiseGateSettings.thresholdDb, \NoiseGateSettings.rangeDb])
        let more = NoiseGateSection.moreParams.map(\.keyPath)
        for kp in [\NoiseGateSettings.holdMs, \NoiseGateSettings.releaseMs, \NoiseGateSettings.ratio] {
            XCTAssertTrue(more.contains(kp), "\(kp) 应该在“更多”里")
        }
        XCTAssertEqual(NoiseGateSection.meterMaxDb, 24, "表的满格 = 最多压低的上限")
        XCTAssertTrue(NoiseGateSection.hint.contains("字尾"), "说明里要提醒阈值太高会吃字尾")
    }

    /// 开关和每个滑杆改值后，state.mixSettings.vocal.noiseGate 跟着变，其他字段不受影响；反过来 state 改了控件也跟着变
    @MainActor func testBindingsWriteThroughToMixSettings() {
        let s = makeState()
        let section = NoiseGateSection(state: s)
        // 内置预设里一般是开着的；关掉、再打开，两个方向都要写进去
        section.enabledBinding.wrappedValue = false
        XCTAssertFalse(s.mixSettings.vocal.noiseGate.enabled)
        section.enabledBinding.wrappedValue = true
        XCTAssertTrue(s.mixSettings.vocal.noiseGate.enabled)
        XCTAssertTrue(section.enabledBinding.wrappedValue)

        for p in NoiseGateSection.allParams {
            let before = s.mixSettings
            let target = p.range.lowerBound + (p.range.upperBound - p.range.lowerBound) * 0.37
            section.binding(p).wrappedValue = target
            XCTAssertEqual(s.mixSettings.vocal.noiseGate[keyPath: p.keyPath], target, accuracy: 1e-9, "“\(p.title)”写进去了")
            // 只改了这一个字段
            var expected = before
            expected.vocal.noiseGate[keyPath: p.keyPath] = target
            XCTAssertEqual(s.mixSettings, expected, "“\(p.title)”不应改动别的参数")
            // 反方向：别处（撤销、套预设）改了 state，控件读到的是新值
            s.mixSettings.vocal.noiseGate[keyPath: p.keyPath] = p.range.upperBound
            XCTAssertEqual(section.binding(p).wrappedValue, p.range.upperBound, accuracy: 1e-9)
        }
        s.closeProject()
    }

    /// 一次拖动（中途停顿超过 0.6 秒的自动合并窗口）只算一步撤销；开关也能撤销
    @MainActor func testDragIsOneUndoStepAndToggleIsUndoable() {
        let s = makeState()
        let section = NoiseGateSection(state: s)
        XCTAssertFalse(s.canUndo)
        let wasOn = s.mixSettings.vocal.noiseGate.enabled

        section.enabledBinding.wrappedValue = !wasOn
        Thread.sleep(forTimeInterval: 0.65)

        let p = NoiseGateSection.mainParams[0]
        let original = s.mixSettings.vocal.noiseGate.thresholdDb
        // 和 ParamSlider 一样：拖动开始/松手时通过环境里的 editGesture 通知 AppState
        let gesture = EditGestureActions(begin: { s.beginEditGesture() }, end: { s.endEditGesture() })
        gesture.changed(true)
        for step in 1...3 {
            section.binding(p).wrappedValue = original - Double(step) * 4
            Thread.sleep(forTimeInterval: 0.65)
        }
        gesture.changed(false)
        XCTAssertFalse(s.isInEditGesture)
        XCTAssertEqual(s.mixSettings.vocal.noiseGate.thresholdDb, original - 12, accuracy: 1e-9)

        s.undo()
        XCTAssertEqual(s.mixSettings.vocal.noiseGate.thresholdDb, original, accuracy: 1e-9, "一步撤销回到拖动之前")
        XCTAssertEqual(s.mixSettings.vocal.noiseGate.enabled, !wasOn, "拖动之前拨过的开关还在")
        s.undo()
        XCTAssertEqual(s.mixSettings.vocal.noiseGate.enabled, wasOn, "再撤销一步，开关回到原样")
        XCTAssertFalse(s.canUndo, "开关一步 + 拖动一步，一共两步")
        s.redo(); s.redo()
        XCTAssertEqual(s.mixSettings.vocal.noiseGate.enabled, !wasOn)
        XCTAssertEqual(s.mixSettings.vocal.noiseGate.thresholdDb, original - 12, accuracy: 1e-9)
        s.closeProject()
    }

    /// “更多”收起时的当前值摘要
    @MainActor func testMoreSummary() {
        XCTAssertEqual(NoiseGateSection.moreSummary(NoiseGateSettings()), "保持 80 ms · 释放 200 ms · 比例 2.0:1")
        var g = NoiseGateSettings()
        g.holdMs = 120; g.releaseMs = 350; g.ratio = 3
        XCTAssertEqual(NoiseGateSection.moreSummary(g), "保持 120 ms · 释放 350 ms · 比例 3.0:1")
    }

    /// 整个动态页（底噪压低在最上面、“更多”展开、表头有衰减）能画出来，浅色深色都不崩
    @MainActor func testDynamicsPageRenders() {
        let s = makeState()
        s.mixSettings.vocal.noiseGate.enabled = true
        var meters = MixMeters()
        meters.noiseGateGRDb = 9.4
        for scheme in [ColorScheme.light, .dark] {
            let view = InspectorDynamicsPage(state: s)
                .environment(\.inspectorPreviewMeters, meters)
                .environment(\.moreDisclosureExpandedByDefault, true)
                .environment(\.colorScheme, scheme)
                .frame(width: 316)
                .padding(12)
            let r = ImageRenderer(content: view)
            r.scale = 1
            let img = r.cgImage
            XCTAssertNotNil(img, "\(scheme) 下动态页画不出来")
            if let img { XCTAssertGreaterThan(img.height, 600, "动态页应该有五个段落，高度不会这么小") }
        }
        s.closeProject()
    }
}

// MARK: - 负号统一用“−”

final class P2_MinusSignTests: XCTestCase {
    /// 字符串里不能有“-数字”这种用连字符表示的负数
    private func assertNoHyphenMinus(_ s: String, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(s.range(of: #"(?<![A-Za-z0-9%])-\d"#, options: .regularExpression),
                     "\(what)：“\(s)”里的负号应该是“−”", file: file, line: line)
    }

    func testNumberHelper() {
        XCTAssertEqual(ValueFormat.number(-60, decimals: 0), "−60")
        XCTAssertEqual(ValueFormat.number(-11.64, decimals: 1), "−11.6")
        XCTAssertEqual(ValueFormat.number(0, decimals: 0), "0")
        XCTAssertEqual(ValueFormat.number(-0.04, decimals: 1), "0.0", "不显示 −0.0")
        XCTAssertEqual(ValueFormat.number(3, decimals: 1, signed: true), "+3.0")
    }

    func testMeterScaleAndReadouts() {
        XCTAssertEqual(MeterText.scale(-60), "−60")
        XCTAssertEqual(MeterText.scale(-6), "−6")
        XCTAssertEqual(MeterText.scale(0), "0")
        for w in stride(from: CGFloat(110), through: 320, by: 30) {
            for db in PeakMeterScale.visibleMarks(width: w) {
                assertNoHyphenMinus(MeterText.scale(db), "表头刻度")
            }
        }
        XCTAssertEqual(MeterText.peak(-3.24), "−3.2")
        XCTAssertEqual(MeterText.peak(-120), "—", "没有信号显示破折号")
        XCTAssertEqual(MeterText.peak(.nan), "—")
        XCTAssertEqual(MeterText.lufs(-11.6), "−11.6")
        XCTAssertEqual(MeterText.lufs(-90), "—")
        XCTAssertEqual(MeterText.lufs(.infinity), "—")
        XCTAssertEqual(MeterText.reduction(3.2), "−3.2")
        XCTAssertEqual(MeterText.reduction(0.01), "0.0")
        XCTAssertEqual(MeterText.reduction(.nan), "0.0")
    }

    @MainActor func testLoudnessButtons() {
        XCTAssertEqual(InspectorMixPage.loudnessChoices.map { InspectorMixPage.loudnessLabel($0.lufs) }, ["−16", "−14", "−12", "−9"])
        XCTAssertEqual(InspectorMixPage.loudnessHelp(-14, name: "流媒体"), "目标响度 −14 LUFS（流媒体）")
        XCTAssertEqual(InspectorMixPage.customLoudnessLabel(-13.5), "−13.5")
    }

    @MainActor func testInspectorTexts() {
        XCTAssertEqual(CompressorCurveView.caption(CompressorSettings(thresholdDb: -18, ratio: 1.5)), "阈值 −18 dB · 比例 1.5:1")
        XCTAssertEqual(InspectorGRRow.text(3.24, sign: "−"), "−3.2 dB")
        XCTAssertEqual(InspectorGRRow.text(1.4, sign: "+"), "+1.4 dB")
        XCTAssertEqual(InspectorGRRow.text(0.01, sign: "−"), "0.0 dB")
        XCTAssertEqual(InspectorGRRow.text(.nan, sign: "−"), "0.0 dB")

        var v = VocalChainSettings()
        v.room.enabled = true; v.room.levelDb = -26
        v.reverb.enabled = true; v.reverb.levelDb = -23
        v.delay.enabled = true; v.delay.levelDb = -30
        let summary = InspectorSpacePage.summaryText(v)
        XCTAssertTrue(summary.hasPrefix("房间 −26 dB · 混响 −23 dB · 延迟 −30 dB，合计约比干声低 "), summary)
        assertNoHyphenMinus(summary, "空间页合计")
        v.room.enabled = false; v.reverb.enabled = false; v.delay.enabled = false
        XCTAssertEqual(InspectorSpacePage.summaryText(v), "现在完全没有空间效果（干声）。")

        for tab in InspectorTab.allCases { assertNoHyphenMinus(InspectorPageHeader.text(for: tab), "页说明") }
        assertNoHyphenMinus(NoiseGateSection.hint, "底噪压低说明")
        for p in NoiseGateSection.allParams { assertNoHyphenMinus(p.help, "底噪压低“\(p.title)”说明") }
    }

    /// 源码检查：P2 负责的界面文件里，用户看得到的字符串（说明文字、悬停提示、小贴士）不再用“-数字”写负数；
    /// dB 参数不显示两位小数（让位原来是 1.25 dB 这种两位）
    func testSourceStringsUseTrueMinusSign() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dir = root.appendingPathComponent("Sources/VocalStudio", isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { n in
            n.hasPrefix("Inspector") || ["MetersView.swift", "BusyOverlay.swift", "Components.swift",
                                         "TransportBar.swift", "HeaderBar.swift"].contains(n)
        }
        XCTAssertGreaterThanOrEqual(names.count, 12, "找到的文件太少：\(names)")
        let literal = try NSRegularExpression(pattern: #""(?:[^"\\]|\\.)*""#)
        let hyphenNumber = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9%])-\d"#)
        let twoDecimalDb = try NSRegularExpression(pattern: #"unit:\s*" ?dB",\s*decimals:\s*[2-9]"#)
        var problems: [String] = []
        for name in names.sorted() {
            let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
            for (i, line) in text.components(separatedBy: "\n").enumerated() {
                let ns = line as NSString
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                let lits = literal.matches(in: line, range: NSRange(location: 0, length: ns.length))
                // 行尾注释从哪里开始（不在字符串里的第一个 “//”）
                var commentStart = ns.length
                var searchFrom = 0
                while searchFrom < ns.length {
                    let r = ns.range(of: "//", options: [], range: NSRange(location: searchFrom, length: ns.length - searchFrom))
                    if r.location == NSNotFound { break }
                    if !lits.contains(where: { NSLocationInRange(r.location, $0.range) }) { commentStart = r.location; break }
                    searchFrom = r.location + 2
                }
                for m in lits where m.range.location < commentStart {
                    let s = ns.substring(with: m.range)
                    if hyphenNumber.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil {
                        problems.append("\(name):\(i + 1) \(s)")
                    }
                }
                if twoDecimalDb.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) != nil {
                    problems.append("\(name):\(i + 1) dB 显示了两位小数")
                }
            }
        }
        XCTAssertTrue(problems.isEmpty, "这些地方还在用“-”写负数或显示两位小数：\n" + problems.joined(separator: "\n"))
    }
}

// MARK: - 忙碌面板

final class P2_BusyOverlayTests: XCTestCase {
    func testDimmingIsStrongerInDarkMode() {
        let light = BusyOverlay.dimOpacity(dark: false), dark = BusyOverlay.dimOpacity(dark: true)
        XCTAssertGreaterThan(light, 0.2, "浅色下要看得出背后被压暗")
        XCTAssertGreaterThan(dark, light, "深色界面本来就暗，要压得更多")
        XCTAssertLessThan(dark, 0.75, "也不能黑到看不见后面")
    }

    func testIndeterminateBarStaysInsideTrack() {
        var last = BusyIndeterminateBar.position(at: 0)
        for i in 1...400 {
            let t = Double(i) * 0.01
            let p = BusyIndeterminateBar.position(at: t)
            XCTAssertTrue((0...1).contains(p), "t=\(t) 时滑块跑出了进度条")
            XCTAssertLessThan(abs(p - last), 0.05, "滑块不能跳")
            last = p
        }
    }

    /// 画出来检查：遮罩把背后压暗，卡片比背后亮得多（浅色、深色都是）
    @MainActor func testCardStandsOutFromDimmedBackground() throws {
        let size = CGSize(width: 640, height: 420)
        for (scheme, bg) in [(ColorScheme.light, 0.93), (.dark, 0.12)] {
            let busy = BusyState(title: "正在分离人声和伴奏…", detail: "一首歌大约 1–3 分钟", progress: 0.4, cancellable: true)
            let view = ZStack {
                Color(white: bg)
                BusyOverlay(busy: busy, onCancel: {})
            }
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, scheme)
            let r = ImageRenderer(content: view)
            r.scale = 1
            let img = try XCTUnwrap(r.cgImage, "\(scheme) 下画不出来")
            let corner = try luminance(img, x: 8, y: 8)
            // 卡片 420 宽、居中；左边 22 pt 的内边距里只有卡片底色
            let card = try luminance(img, x: Int(size.width / 2) - 200, y: Int(size.height / 2))
            let expectedCorner = bg * (1 - BusyOverlay.dimOpacity(dark: scheme == .dark))
            XCTAssertEqual(corner, expectedCorner, accuracy: 0.06, "\(scheme)：背后应该被压暗")
            XCTAssertLessThan(corner, bg - 0.05, "\(scheme)：背后应该比原来暗")
            XCTAssertGreaterThan(card - corner, scheme == .dark ? 0.09 : 0.25, "\(scheme)：卡片要和压暗的背景分得开（卡片 \(card)，背景 \(corner)）")
        }
    }

    /// 读一个像素的亮度（0...1）
    private func luminance(_ img: CGImage, x: Int, y: Int) throws -> Double {
        var px = [UInt8](repeating: 0, count: 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            // 把要读的像素移到 (0,0)：CGContext 原点在左下
            ctx.draw(img, in: CGRect(x: -x, y: -(img.height - 1 - y), width: img.width, height: img.height))
            return true
        }
        guard ok else { throw XCTSkip("建不了位图") }
        return (0.2126 * Double(px[0]) + 0.7152 * Double(px[1]) + 0.0722 * Double(px[2])) / 255
    }
}
