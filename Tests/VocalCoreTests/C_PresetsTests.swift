import XCTest
@testable import VocalCore
import VocalDSP
import VocalPitch

final class C_PresetsTests: XCTestCase {
    func testBuiltInPresetsBasics() {
        let all = PresetLibrary.builtIn
        XCTAssertGreaterThanOrEqual(all.count, 7)
        XCTAssertEqual(Set(all.map(\.id)).count, all.count, "id 必须唯一")
        XCTAssertEqual(Set(all.map(\.name)).count, all.count, "名字也不要重复")
        for id in ["warm-intimate", "pop-smooth", "clear-ballad", "close-clear", "natural", "ktv-hall", "hard-tune"] {
            XCTAssertNotNil(all.first { $0.id == id }, "缺少预设 \(id)")
        }
        XCTAssertEqual(PresetLibrary.defaultPreset.id, "warm-intimate")
        XCTAssertEqual(PresetLibrary.defaultPreset.name, "温润贴耳")
        XCTAssertEqual(all.first?.id, PresetLibrary.defaultPresetID, "默认预设排第一")
        // 每次取到的内置预设完全相同（EQ 频段 id 固定）
        XCTAssertEqual(PresetLibrary.builtIn, all)
    }

    func testPresetValuesAreSane() {
        for p in PresetLibrary.builtIn {
            let ctx = p.id
            XCTAssertTrue(p.isBuiltIn, ctx)
            XCTAssertGreaterThan(p.summary.count, 10, ctx)
            XCTAssertFalse(p.name.isEmpty, ctx)
            let v = p.mix.vocal
            XCTAssertEqual(v.inputTrimDb, 0, "预设不带输入电平：\(ctx)")
            XCTAssertEqual(p.mix.backing.inputTrimDb, 0, ctx)
            XCTAssertTrue((20...300).contains(v.highPassHz), ctx)
            XCTAssertEqual(v.eq.bands.count, 6, ctx)
            XCTAssertLessThanOrEqual(v.eq.bands.count, EQSettings.maxBands, ctx)
            // 6 段的中文用途名：都有、不重复；名字要和这一段实际做的事一致（P1：9 kHz 在提亮就不能叫“齿音区”）
            let labels = v.eq.bands.map(\.label)
            XCTAssertTrue(labels.allSatisfy { !$0.isEmpty }, ctx)
            XCTAssertEqual(Set(labels).count, 6, ctx)
            XCTAssertEqual(labels.first, "低频", ctx)
            XCTAssertEqual(labels.last, "空气感", ctx)
            for b in v.eq.bands where b.kind == .peak && b.gainDb > 0 {
                XCTAssertFalse(b.label.contains("齿音") || b.label.contains("刺耳") || b.label.contains("闷"),
                               "\(ctx)：\(b.label) 在提升 \(b.gainDb) dB，名字会让人以为在加齿音/刺耳/闷")
            }
            if v.eq.bands.allSatisfy({ $0.gainDb == 0 }) {
                XCTAssertEqual(labels, EQSettings.defaultBands.map(\.label), "全平的 EQ 用默认名字：\(ctx)")
            }
            XCTAssertEqual(Set(v.eq.bands.map(\.id)).count, 6, ctx)
            for b in v.eq.bands {
                XCTAssertTrue((20...20000).contains(b.frequency), ctx)
                XCTAssertTrue((-18...18).contains(b.gainDb), ctx)
                XCTAssertTrue((0.1...10).contains(b.q), ctx)
            }
            // 阈值按 inputTrim 后约 -20 dBFS 的歌唱电平设计
            if v.compressor.enabled {
                XCTAssertTrue((-24 ... -18).contains(v.compressor.thresholdDb), "压缩阈值 \(ctx)")
                XCTAssertTrue((1...6).contains(v.compressor.ratio), ctx)
            }
            if v.deEsser.enabled {
                // 齿音控制在 EQ 提亮之前，看到的是原声偏暗的高频，阈值比 -28 更低才抓得到（见 Presets.swift 说明）
                XCTAssertTrue((-38 ... -26).contains(v.deEsser.thresholdDb), "齿音阈值 \(ctx)")
                XCTAssertTrue((3000...10000).contains(v.deEsser.frequency), ctx)
                XCTAssertTrue((0...12).contains(v.deEsser.maxReductionDb), ctx)
            }
            XCTAssertTrue((-60...12).contains(v.volumeDb), ctx)
            if v.harshness.enabled {
                XCTAssertLessThan(v.harshness.lowHz, v.harshness.highHz, ctx)
                XCTAssertTrue((0...8).contains(v.harshness.maxReductionDb), ctx)
            }
            if v.leveler.enabled {
                XCTAssertTrue((0...8).contains(v.leveler.maxBoostDb), ctx)
                XCTAssertLessThan(v.leveler.gateDb, v.leveler.thresholdDb, ctx)
            }
            for r in [v.room, v.reverb] {
                XCTAssertTrue((0.1...8).contains(r.decaySeconds), ctx)
                XCTAssertTrue((0.1...1).contains(r.highDecayRatio), ctx)
                XCTAssertTrue((-60...0).contains(r.levelDb), ctx)
            }
            XCTAssertTrue((0...0.85).contains(v.delay.feedback), ctx)
            let m = p.mix.master
            XCTAssertTrue(m.normalize, ctx)
            XCTAssertEqual(m.targetLUFS, -12, ctx)
            XCTAssertTrue((-3 ... -0.1).contains(m.ceilingDbTP), ctx)
            XCTAssertLessThanOrEqual(m.ceilingDbTP, -1.4, "真峰值留余量 \(ctx)")
            XCTAssertTrue(m.limiterEnabled, ctx)
            XCTAssertTrue((0...1).contains(p.pitch.centerAmount), ctx)
            XCTAssertTrue((0...1).contains(p.pitch.driftAmount), ctx)
        }
    }

    /// 各预设的设计要点。P1：这里原来锁死了很多具体数值（低切 84±6、混响高频比 0.55±0.03、换气减弱 4±0.5 …），
    /// 每次按真实录音重新校准都要改测试。现在只检查“设计意图”：在合理范围内、方向和预设名字一致；具体数值以 Presets.swift 的校准说明为准。
    func testSpecificPresetDesign() throws {
        let warm = try XCTUnwrap(PresetLibrary.preset(id: "warm-intimate"))
        let wv = warm.mix.vocal
        XCTAssertTrue((70...110).contains(wv.highPassHz), "温润贴耳低切只切掉低频杂音：\(wv.highPassHz)")
        XCTAssertTrue((40...90).contains(wv.reverb.preDelayMs), "温润贴耳主混响预延迟（参照 62 ms）：\(wv.reverb.preDelayMs)")
        XCTAssertTrue((0.8...1.6).contains(wv.reverb.decaySeconds), "温润贴耳混响短（参照约 1.15 s）：\(wv.reverb.decaySeconds)")
        XCTAssertTrue((0.4...0.7).contains(wv.reverb.highDecayRatio), "温润贴耳混响偏暗（参照约 0.55）：\(wv.reverb.highDecayRatio)")
        XCTAssertGreaterThanOrEqual(wv.deEsser.maxReductionDb, 4.5)
        XCTAssertTrue(warm.mix.backing.duckingEnabled, "伴奏随演唱让位")
        XCTAssertTrue((0.5...3).contains(warm.mix.backing.duckLowMidDb), "低中频让位约 1.25 dB：\(warm.mix.backing.duckLowMidDb)")
        XCTAssertTrue((0.5...3).contains(warm.mix.backing.duckPresenceDb), "人声频段让位约 1.95 dB：\(warm.mix.backing.duckPresenceDb)")
        XCTAssertGreaterThan(warm.mix.backing.duckPresenceDb, warm.mix.backing.duckLowMidDb, "人声频段让得比低中频多")
        XCTAssertTrue((0.4...0.7).contains(warm.pitch.centerAmount), "修音适中（约 0.55）：\(warm.pitch.centerAmount)")
        XCTAssertTrue((0.05...0.3).contains(warm.pitch.driftAmount), "音高稳定轻一点（约 0.14）：\(warm.pitch.driftAmount)")
        XCTAssertTrue((4...10).contains(warm.pitch.breathReductionDb), "换气声收一些但不去掉：\(warm.pitch.breathReductionDb)")
        XCTAssertLessThanOrEqual(warm.mix.master.ceilingDbTP, -1.4)

        let pop = try XCTUnwrap(PresetLibrary.preset(id: "pop-smooth"))
        let pv = pop.mix.vocal
        XCTAssertTrue(pv.delay.enabled)
        XCTAssertEqual(pv.delay.leftMs, 217, accuracy: 25, "参照成品的立体声延迟 217/326 ms")
        XCTAssertEqual(pv.delay.rightMs, 326, accuracy: 35)
        XCTAssertGreaterThan(pv.delay.rightMs, pv.delay.leftMs)
        XCTAssertTrue(pv.room.enabled)
        XCTAssertTrue((1.4...2.2).contains(pv.reverb.decaySeconds), "流行柔润混响比温润贴耳长（参照 1.78 s）：\(pv.reverb.decaySeconds)")
        XCTAssertGreaterThan(pv.reverb.decaySeconds, wv.reverb.decaySeconds)
        XCTAssertGreaterThan(pv.reverb.duckingDb, 0)
        XCTAssertTrue((1...3).contains(pv.leveler.maxBoostDb), "轻声提升最多约 1.9 dB：\(pv.leveler.maxBoostDb)")
        XCTAssertEqual(pop.pitch.breathReductionDb, warm.pitch.breathReductionDb, accuracy: 1)

        let natural = try XCTUnwrap(PresetLibrary.preset(id: "natural"))
        XCTAssertLessThan(natural.pitch.centerAmount, warm.pitch.centerAmount)
        XCTAssertLessThanOrEqual(natural.pitch.driftAmount, 0.05)
        XCTAssertFalse(natural.mix.vocal.reverb.enabled)
        XCTAssertTrue(natural.mix.vocal.eq.bands.allSatisfy { $0.gainDb == 0 })

        let ktv = try XCTUnwrap(PresetLibrary.preset(id: "ktv-hall"))
        XCTAssertGreaterThan(ktv.pitch.centerAmount, warm.pitch.centerAmount, "KTV 修音更强")
        XCTAssertGreaterThan(ktv.mix.vocal.reverb.decaySeconds, 2)

        let hard = try XCTUnwrap(PresetLibrary.preset(id: "hard-tune"))
        XCTAssertEqual(hard.pitch.style, .hard)
        XCTAssertTrue((5...20).contains(hard.pitch.hardRetuneMs), "电音：音高很快贴到音阶上：\(hard.pitch.hardRetuneMs)")

        let clear = try XCTUnwrap(PresetLibrary.preset(id: "clear-ballad"))
        XCTAssertTrue((1.8...2.8).contains(clear.mix.vocal.reverb.decaySeconds), "清透抒情混响约 2.2 s：\(clear.mix.vocal.reverb.decaySeconds)")
        XCTAssertGreaterThan(clear.mix.vocal.eq.bands[5].gainDb, warm.mix.vocal.eq.bands[5].gainDb + 1.5, "清透抒情空气感更多")
        XCTAssertGreaterThan(clear.pitch.centerAmount, warm.pitch.centerAmount)

        let close = try XCTUnwrap(PresetLibrary.preset(id: "close-clear"))
        XCTAssertLessThan(close.mix.vocal.reverb.levelDb, warm.mix.vocal.reverb.levelDb, "贴耳清晰混响更少")
        XCTAssertGreaterThan(close.mix.vocal.eq.bands[3].gainDb, warm.mix.vocal.eq.bands[3].gainDb, "贴耳清晰 2–4 kHz 不收太多")
    }

    func testApplyPreservesProjectSpecificValues() throws {
        var project = Project(name: "p", sampleRate: 44100, hasBacking: true)
        project.pitch.key = MusicalKey(tonic: 8, scale: .major)
        project.pitch.referenceA4 = 442
        project.mix.vocal.inputTrimDb = 7.25
        project.mix.backing.inputTrimDb = 7.25
        project.noteEdits = [5: NoteEdit(targetMidi: 60), 9: NoteEdit(bypass: true)]
        project.mix.vocal.volumeDb = 9   // 会被预设覆盖

        for preset in PresetLibrary.builtIn {
            var p = project
            preset.apply(to: &p)
            XCTAssertEqual(p.pitch.key, MusicalKey(tonic: 8, scale: .major), preset.id)
            XCTAssertEqual(p.pitch.referenceA4, 442, preset.id)
            XCTAssertEqual(p.mix.vocal.inputTrimDb, 7.25, preset.id)
            XCTAssertEqual(p.mix.backing.inputTrimDb, 7.25, preset.id)
            XCTAssertEqual(p.noteEdits, project.noteEdits, preset.id)
            XCTAssertEqual(p.presetID, preset.id)
            XCTAssertEqual(p.mix.vocal.volumeDb, preset.mix.vocal.volumeDb, preset.id)
            XCTAssertEqual(p.mix.vocal.eq, preset.mix.vocal.eq, preset.id)
            XCTAssertEqual(p.pitch.centerAmount, preset.pitch.centerAmount, preset.id)
            XCTAssertEqual(p.mix.master, preset.mix.master, preset.id)
        }
    }

    func testCodableRoundTrip() throws {
        let enc = JSONEncoder()
        let dec = JSONDecoder()
        for p in PresetLibrary.builtIn {
            let back = try dec.decode(Preset.self, from: enc.encode(p))
            XCTAssertEqual(back, p)
        }
    }

    func testUserPresetsRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("C_PresetsTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(PresetLibrary.userPresets(in: dir), [], "文件夹不存在时返回空")

        var project = Project(name: "p", sampleRate: 44100, hasBacking: true)
        PresetLibrary.defaultPreset.apply(to: &project)
        project.mix.vocal.inputTrimDb = 6
        project.mix.vocal.reverb.levelDb = -17
        project.pitch.key = MusicalKey(tonic: 8, scale: .major)
        let made = PresetLibrary.makeUserPreset(name: "  我的温润  ", from: project)
        XCTAssertTrue(made.id.hasPrefix("user-"))
        XCTAssertFalse(made.isBuiltIn)
        XCTAssertEqual(made.name, "我的温润")
        XCTAssertEqual(made.mix.vocal.inputTrimDb, 0, "输入电平不进预设")
        XCTAssertEqual(made.mix.vocal.reverb.levelDb, -17)

        let saved = try PresetLibrary.saveUserPreset(made, in: dir)
        XCTAssertEqual(saved, made)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(made.id).json").path))

        // 空 id 或与内置重名的 id：自动生成新 id
        var anon = PresetLibrary.defaultPreset
        anon.name = "A 预设"
        let s2 = try PresetLibrary.saveUserPreset(anon, in: dir)
        XCTAssertTrue(s2.id.hasPrefix("user-"))
        XCTAssertFalse(s2.isBuiltIn)
        var empty = made
        empty.id = ""
        empty.name = ""
        let s3 = try PresetLibrary.saveUserPreset(empty, in: dir)
        XCTAssertTrue(s3.id.hasPrefix("user-"))
        XCTAssertEqual(s3.name, "我的预设")

        // 坏文件跳过
        try Data("nope".utf8).write(to: dir.appendingPathComponent("broken.json"))

        let list = PresetLibrary.userPresets(in: dir)
        XCTAssertEqual(list.count, 3)
        XCTAssertEqual(list.map(\.name), ["A 预设", "我的温润", "我的预设"].sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        XCTAssertEqual(list.first { $0.id == made.id }, made)
        XCTAssertTrue(list.allSatisfy { !$0.isBuiltIn })

        // 覆盖保存（同 id 更新）
        var edited = made
        edited.summary = "改过"
        try PresetLibrary.saveUserPreset(edited, in: dir)
        XCTAssertEqual(PresetLibrary.userPresets(in: dir).first { $0.id == made.id }?.summary, "改过")

        try PresetLibrary.deleteUserPreset(id: made.id, in: dir)
        XCTAssertNil(PresetLibrary.userPresets(in: dir).first { $0.id == made.id })
        // 删除不存在的 / 内置的：什么也不做
        XCTAssertNoThrow(try PresetLibrary.deleteUserPreset(id: "user-nope", in: dir))
        XCTAssertNoThrow(try PresetLibrary.deleteUserPreset(id: "warm-intimate", in: dir))
        XCTAssertNoThrow(try PresetLibrary.deleteUserPreset(id: "../evil", in: dir))
    }
}
