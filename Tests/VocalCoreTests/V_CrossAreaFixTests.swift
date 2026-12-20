import XCTest
@testable import VocalCore
import VocalDSP
import VocalPitch

// 【验证轮】合并后处理“跨领域问题”时补的回归测试：
// - 伴奏比人声长时不截掉尾奏（工程长度取较长的，人声补静音）
// - 音色匹配：EQ 全平（原声自然）时不做补偿；补偿后的增益夹在 EQ 的 ±18 dB（不再在 ±12 dB 被削掉）

final class V_CrossAreaFixTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("V_CrossAreaFixTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func sine(_ n: Int, _ hz: Double, _ sr: Double, amp: Float = 0.3) -> [Float] {
        (0..<n).map { amp * Float(sin(2 * .pi * hz * Double($0) / sr)) }
    }

    func testLongerBackingKeepsItsOutro() throws {
        let sr = 44100.0
        let vocal = AudioData(mono: sine(30_000, 440, sr), sampleRate: sr)
        let backingL = sine(50_000, 300, sr, amp: 0.2)
        let backing = AudioData(channels: [backingL, backingL], sampleRate: sr)
        let url = dir.appendingPathComponent("long-backing.vocalstudio", isDirectory: true)
        let p = Project(name: "伴奏更长", sampleRate: sr, hasBacking: true)
        let created = try ProjectPackage.create(at: url, project: p, vocal: vocal, backing: backing, sourceFile: nil)
        XCTAssertEqual(created.vocal.frameCount, 50_000, "人声要补静音到伴奏的长度")
        XCTAssertEqual(created.backing?.frameCount, 50_000)
        XCTAssertEqual(Array(created.vocal.channels[0].prefix(30_000)), vocal.channels[0], "原来的人声不变")
        XCTAssertTrue(created.vocal.channels[0].suffix(20_000).allSatisfy { $0 == 0 }, "补的是静音")
        XCTAssertEqual(created.backing?.channels[0], backingL, "伴奏的尾奏完整保留")

        let loaded = try ProjectPackage.load(url)
        XCTAssertEqual(loaded.vocal.frameCount, 50_000)
        XCTAssertEqual(loaded.backing?.frameCount, 50_000)
    }

    func testShorterBackingStillPaddedToVocal() throws {
        let sr = 44100.0
        let vocal = AudioData(mono: sine(30_000, 440, sr), sampleRate: sr)
        let backing = AudioData(mono: sine(10_000, 300, sr, amp: 0.2), sampleRate: sr)
        let url = dir.appendingPathComponent("short-backing.vocalstudio", isDirectory: true)
        let created = try ProjectPackage.create(at: url, project: Project(name: "伴奏更短", sampleRate: sr, hasBacking: true),
                                                vocal: vocal, backing: backing, sourceFile: nil)
        XCTAssertEqual(created.vocal.frameCount, 30_000)
        XCTAssertEqual(created.backing?.frameCount, 30_000)
    }

    func testToneMatchLeavesFlatEQAlone() throws {
        let natural = try XCTUnwrap(PresetLibrary.preset(id: "natural"))
        XCTAssertTrue(ToneMatch.isFlat(natural.mix.vocal.eq))
        let comp = ToneMatch.centers.map { $0 > 3000 ? 4.0 : -1.0 }
        XCTAssertEqual(ToneMatch.adjustedEQ(natural.mix.vocal.eq, compensation: comp, sampleRate: 44100), natural.mix.vocal.eq)

        // 套“原声自然”时，音色匹配开着也不改 EQ
        var project = Project(name: "t", sampleRate: 44100, hasBacking: false)
        project.toneMatch = ToneMatchState(enabled: true, compensationDb: comp)
        natural.apply(to: &project)
        XCTAssertEqual(project.mix.vocal.eq, natural.mix.vocal.eq)

        // 其余预设照常补偿
        let warm = try XCTUnwrap(PresetLibrary.preset(id: "warm-intimate"))
        XCTAssertFalse(ToneMatch.isFlat(warm.mix.vocal.eq))
        XCTAssertNotEqual(ToneMatch.adjustedEQ(warm.mix.vocal.eq, compensation: comp, sampleRate: 44100), warm.mix.vocal.eq)
    }

    func testToneMatchIsNotClippedAt12dB() throws {
        // 偏暗的麦克风：高频需要多补。清透抒情的空气感本来就是 12 dB，之前一点都补不上
        let clear = try XCTUnwrap(PresetLibrary.preset(id: "clear-ballad"))
        let comp = ToneMatch.compensation(forLTAS: zip(ToneMatch.calibrationLTAS, ToneMatch.centers).map { $1 > 3000 ? $0 - 6 : $0 })
        let adj = ToneMatch.adjustedEQ(clear.mix.vocal.eq, compensation: comp, sampleRate: 44100)
        let airBefore = clear.mix.vocal.eq.bands[5].gainDb
        let airAfter = adj.bands[5].gainDb
        XCTAssertGreaterThan(airAfter, airBefore + 1, "空气感要能补上去：\(airBefore) → \(airAfter)")
        for b in adj.bands { XCTAssertLessThanOrEqual(abs(b.gainDb), ToneMatch.gainLimitDb) }
    }
}
