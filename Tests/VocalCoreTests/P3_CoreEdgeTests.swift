import XCTest
import Foundation
@testable import VocalCore
import VocalDSP
import VocalPitch

// 【P3】VocalCore 边界情况回归：负数长度补齐、0 桶宽波形概览、空工程/越界设置的修音设置读回、
// 混音参数取极端值时整条渲染链不崩溃。

final class P3_CoreEdgeTests: XCTestCase {

    // MARK: AudioData

    func testPaddedToNegativeOrZeroDoesNotCrash() {
        let a = AudioData(channels: [[1, 2, 3], [4, 5, 6]], sampleRate: 44100)
        XCTAssertEqual(a.padded(to: -5).frameCount, 0)
        XCTAssertEqual(a.padded(to: 0).frameCount, 0)
        XCTAssertEqual(a.padded(to: 2).channels, [[1, 2], [4, 5]])
        XCTAssertEqual(a.padded(to: 5).channels, [[1, 2, 3, 0, 0], [4, 5, 6, 0, 0]])
        let empty = AudioData(channels: [[]], sampleRate: 44100)
        XCTAssertEqual(empty.padded(to: -1).frameCount, 0)
        XCTAssertEqual(empty.padded(to: 3).frameCount, 3)
    }

    // MARK: WaveformOverview

    func testWaveformOverviewWithBadBucketSizeDoesNotCrash() {
        let x = (0..<1000).map { Float(sin(Double($0) * 0.1)) }
        for b in [0, -1, -1000, 1, 100_000] {
            let o = WaveformOverview(samples: x, sampleRate: 44100, samplesPerBucket: b)
            XCTAssertGreaterThan(o.samplesPerBucket, 0, "桶宽 \(b)")
            XCTAssertFalse(o.mins.contains { !$0.isFinite } || o.maxs.contains { !$0.isFinite })
            XCTAssertEqual(o.mins.count, o.maxs.count)
        }
        let e = WaveformOverview(samples: [], sampleRate: 44100, samplesPerBucket: 0)
        XCTAssertEqual(e.bucketCount, 0)
    }

    // MARK: 修音设置夹到合法范围

    func testPitchSettingsSanitizedClampsEverything() {
        var p = PitchCorrectionSettings()
        p.referenceA4 = .nan
        p.centerAmount = .infinity
        p.driftAmount = -3
        p.vibratoAmount = 1e300
        p.transitionMs = -.infinity
        p.preserveAttackMs = .nan
        p.hardRetuneMs = 1e9
        p.breathReductionDb = -1
        let s = p.sanitized()
        XCTAssertEqual(s.referenceA4, 440)
        XCTAssertTrue((0...1).contains(s.centerAmount))
        XCTAssertEqual(s.driftAmount, 0)
        XCTAssertTrue((0...2).contains(s.vibratoAmount))
        XCTAssertTrue(s.transitionMs.isFinite && s.transitionMs >= 0)
        XCTAssertTrue(s.preserveAttackMs.isFinite)
        XCTAssertTrue(s.hardRetuneMs <= 1000)
        XCTAssertEqual(s.breathReductionDb, 0)
        // 正常设置原样不变
        XCTAssertEqual(PitchCorrectionSettings().sanitized(), PitchCorrectionSettings())
        for preset in PresetLibrary.builtIn {
            XCTAssertEqual(preset.pitch.sanitized(), preset.pitch, "内置预设 \(preset.id) 的修音设置被夹了")
        }
        // A4 边界：400、480 保留，越界夹回
        p = PitchCorrectionSettings(); p.referenceA4 = 400
        XCTAssertEqual(p.sanitized().referenceA4, 400)
        p.referenceA4 = 480
        XCTAssertEqual(p.sanitized().referenceA4, 480)
        p.referenceA4 = 10
        XCTAssertEqual(p.sanitized().referenceA4, 400)
        p.referenceA4 = 5000
        XCTAssertEqual(p.sanitized().referenceA4, 480)
    }

    /// 工程文件里存了 NaN / 越界值（旧版本或手改坏的）：读回来能用，打开时会被夹到合法范围（AppState.sanitizedPitch 再处理）
    func testProjectWithNaNSettingsRoundTripsThroughPackage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("P3-Core-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sr = 44100.0
        let vocal = AudioData(mono: (0..<Int(sr)).map { Float(0.3 * sin(Double($0) * 2 * .pi * 220 / sr)) }, sampleRate: sr)
        var project = Project(name: "坏设置", sampleRate: sr, hasBacking: false)
        project.pitch.centerAmount = .nan
        project.pitch.referenceA4 = .infinity
        project.noteEdits = [3: NoteEdit(targetMidi: .nan, centerAmount: 7, driftAmount: nil, bypass: false)]
        let url = dir.appendingPathComponent("坏设置.vocalstudio", isDirectory: true)
        _ = try ProjectPackage.create(at: url, project: project, vocal: vocal, backing: nil, sourceFile: nil)
        let loaded = try ProjectPackage.load(url)
        XCTAssertTrue(loaded.project.pitch.centerAmount.isNaN, "NaN 能原样存取（所以必须在打开/写入时夹住）")
        let s = loaded.project.pitch.sanitized()
        XCTAssertTrue(s.centerAmount.isFinite)
        XCTAssertEqual(s.referenceA4, 440)
        let e = loaded.project.noteEdits[3]?.sanitized()
        XCTAssertNil(e?.targetMidi)
        XCTAssertEqual(e?.centerAmount, 1)
    }

    // MARK: 混音参数取极端值：整条渲染链不崩溃、输出没有 NaN

    private static let mixNumbers: [(String, WritableKeyPath<MixSettings, Double>)] = [
        ("vocal.inputTrimDb", \.vocal.inputTrimDb), ("vocal.highPassHz", \.vocal.highPassHz),
        ("vocal.volumeDb", \.vocal.volumeDb), ("vocal.pan", \.vocal.pan),
        ("gate.thresholdDb", \.vocal.noiseGate.thresholdDb), ("gate.ratio", \.vocal.noiseGate.ratio),
        ("gate.rangeDb", \.vocal.noiseGate.rangeDb), ("gate.attackMs", \.vocal.noiseGate.attackMs),
        ("gate.holdMs", \.vocal.noiseGate.holdMs), ("gate.releaseMs", \.vocal.noiseGate.releaseMs),
        ("leveler.thresholdDb", \.vocal.leveler.thresholdDb), ("leveler.maxBoostDb", \.vocal.leveler.maxBoostDb),
        ("leveler.gateDb", \.vocal.leveler.gateDb),
        ("comp.thresholdDb", \.vocal.compressor.thresholdDb), ("comp.ratio", \.vocal.compressor.ratio),
        ("comp.attackMs", \.vocal.compressor.attackMs), ("comp.releaseMs", \.vocal.compressor.releaseMs),
        ("comp.kneeDb", \.vocal.compressor.kneeDb), ("comp.makeupDb", \.vocal.compressor.makeupDb),
        ("deEsser.frequency", \.vocal.deEsser.frequency), ("deEsser.thresholdDb", \.vocal.deEsser.thresholdDb),
        ("deEsser.maxReductionDb", \.vocal.deEsser.maxReductionDb),
        ("harsh.lowHz", \.vocal.harshness.lowHz), ("harsh.highHz", \.vocal.harshness.highHz),
        ("harsh.thresholdDb", \.vocal.harshness.thresholdDb), ("harsh.maxReductionDb", \.vocal.harshness.maxReductionDb),
        ("sat.drive", \.vocal.saturation.drive), ("sat.mix", \.vocal.saturation.mix),
        ("sat.lowHz", \.vocal.saturation.lowHz), ("sat.highHz", \.vocal.saturation.highHz),
        ("sat.warmth", \.vocal.saturation.warmth),
        ("room.preDelayMs", \.vocal.room.preDelayMs), ("room.decaySeconds", \.vocal.room.decaySeconds),
        ("room.size", \.vocal.room.size), ("room.levelDb", \.vocal.room.levelDb),
        ("reverb.preDelayMs", \.vocal.reverb.preDelayMs), ("reverb.decaySeconds", \.vocal.reverb.decaySeconds),
        ("reverb.highDecayRatio", \.vocal.reverb.highDecayRatio), ("reverb.size", \.vocal.reverb.size),
        ("reverb.diffusion", \.vocal.reverb.diffusion), ("reverb.lowCutHz", \.vocal.reverb.lowCutHz),
        ("reverb.highCutHz", \.vocal.reverb.highCutHz), ("reverb.width", \.vocal.reverb.width),
        ("reverb.levelDb", \.vocal.reverb.levelDb), ("reverb.duckingDb", \.vocal.reverb.duckingDb),
        ("delay.leftMs", \.vocal.delay.leftMs), ("delay.rightMs", \.vocal.delay.rightMs),
        ("delay.feedback", \.vocal.delay.feedback), ("delay.lowCutHz", \.vocal.delay.lowCutHz),
        ("delay.highCutHz", \.vocal.delay.highCutHz), ("delay.levelDb", \.vocal.delay.levelDb),
        ("delay.duckingDb", \.vocal.delay.duckingDb),
        ("backing.inputTrimDb", \.backing.inputTrimDb), ("backing.volumeDb", \.backing.volumeDb),
        ("backing.duckLowMidDb", \.backing.duckLowMidDb), ("backing.duckPresenceDb", \.backing.duckPresenceDb),
        ("backing.duckBroadbandDb", \.backing.duckBroadbandDb), ("backing.highShelfDb", \.backing.highShelfDb),
        ("master.targetLUFS", \.master.targetLUFS), ("master.ceilingDbTP", \.master.ceilingDbTP),
    ]

    /// 每个混音参数分别取极端的有限值（界面滑杆到不了，但手改的预设文件/旧工程里可能有），渲染一小段：
    /// 不崩溃、输出全是有限值。（NaN/∞ 在 AppState 写入时就被拒绝了，不会进到渲染）
    /// 为了测试快，大部分参数只跑一遍处理链（renderPass，不带尾巴和响度归一）；和尾巴长度有关的参数再走完整导出渲染。
    func testExtremeFiniteMixValuesRenderWithoutCrash() {
        let sr = 44100.0
        let n = Int(0.25 * sr)
        let vocal = (0..<n).map { i -> Float in
            let t = Double(i) / sr
            return Float(0.4 * sin(2 * .pi * 220 * t) * (0.6 + 0.4 * sin(2 * .pi * 3 * t)))
        }
        let backing = AudioData(channels: [vocal.map { $0 * 0.5 }, vocal.map { -$0 * 0.5 }], sampleRate: sr)
        var base = PresetLibrary.defaultPreset.mix
        // 把各个模块都打开，极端值才会真的走到对应的处理
        base.vocal.noiseGate.enabled = true
        base.vocal.leveler.enabled = true
        base.vocal.compressor.enabled = true
        base.vocal.deEsser.enabled = true
        base.vocal.harshness.enabled = true
        base.vocal.saturation.enabled = true
        base.vocal.room.enabled = true
        base.vocal.reverb.enabled = true
        base.vocal.delay.enabled = true
        base.backing.duckingEnabled = true
        var problems: [String] = []
        func bad(_ chans: [[Float]]) -> Bool { chans.contains { $0.contains { !$0.isFinite } } }
        func pass(_ m: MixSettings) -> [[Float]] {
            MixRenderer.renderPass(vocal: vocal, backing: backing, sampleRate: sr, settings: m, makeupDb: 0,
                                   vocalMuted: false, backingMuted: false, progress: nil)
        }
        for (name, kp) in Self.mixNumbers {
            for v in [1e300, -1e300, 0] {
                var m = base
                m[keyPath: kp] = v
                let out = pass(m)
                if bad(out) { problems.append("\(name) = \(v)：输出有 NaN/∞") }
                if (out.first?.count ?? 0) < n { problems.append("\(name) = \(v)：输出变短 \(out.first?.count ?? 0)") }
            }
        }
        // 决定导出尾巴长度的参数：走完整导出渲染（含尾巴、响度归一、限幅）
        let tailFields: [WritableKeyPath<MixSettings, Double>] = [\.vocal.reverb.decaySeconds, \.vocal.reverb.preDelayMs,
                                                                  \.vocal.room.decaySeconds, \.vocal.delay.leftMs,
                                                                  \.vocal.delay.feedback, \.master.targetLUFS, \.master.ceilingDbTP]
        for kp in tailFields {
            for v in [1e300, -1e300] {
                var m = base
                m[keyPath: kp] = v
                let r = MixRenderer.render(vocal: vocal, backing: backing, sampleRate: sr, settings: m, content: .fullMix)
                if bad(r.audio.channels) { problems.append("\(kp) = \(v)：导出有 NaN/∞") }
                if r.audio.frameCount < n || r.audio.duration > 120 { problems.append("\(kp) = \(v)：导出长度 \(r.audio.duration) s") }
                if !r.integratedLUFS.isFinite { problems.append("\(kp) = \(v)：响度 \(r.integratedLUFS)") }
            }
        }
        // EQ 频段
        for i in base.vocal.eq.bands.indices {
            for (field, v) in [("frequency", 1e300), ("frequency", -1e9), ("gainDb", 1e300), ("gainDb", -1e300), ("q", 0), ("q", 1e300)] {
                var m = base
                switch field {
                case "frequency": m.vocal.eq.bands[i].frequency = v
                case "gainDb": m.vocal.eq.bands[i].gainDb = v
                default: m.vocal.eq.bands[i].q = v
                }
                m.vocal.eq.bands[i].enabled = true
                if bad(pass(m)) { problems.append("EQ 第 \(i) 段 \(field) = \(v)：输出有 NaN/∞") }
            }
        }
        if !problems.isEmpty { print("P3 极端混音参数：\n" + problems.joined(separator: "\n")) }
        XCTAssertEqual(problems, [], "极端混音参数让输出出了问题（属于 VocalDSP/MixRenderer）")
    }
}
