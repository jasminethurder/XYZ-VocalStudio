import XCTest
import Foundation
@testable import VocalStudio
import VocalCore
import VocalDSP
import VocalPitch

// 【P3】随机压力测试：用一段真实人声建工程，用固定随机种子做几百步随机操作
// （改修音/混音参数含边界值和越界值、拖动音符、选中/恢复、切预设、音色匹配、撤销/重做、A4、重新识别调性、
//  保存/关闭/重新打开、导出小文件、播放头/循环/可视范围），每一步后检查不变量：
//  - 不崩溃、没有弹出错误；
//  - correctedCurve 长度 = 分析帧数，有声帧都是有限值、无声帧是 NaN，并且等于按当前设置重新算的曲线；
//  - 修音/混音设置、逐音修改都在合法范围（没有 NaN 存进工程）；修音缓冲与人声等长、没有 NaN；
//  - 撤销后的状态是以前出现过的某个状态，撤销 k 步再重做 k 步回到原状态；
//  - 保存后重新打开，设置、逐音修改、预设、音色匹配开关都和内存里一致。
// 最后等后台修音完成：修音缓冲长度与人声一致、没有 NaN，并且就是按最后一次修改渲染出来的结果。

/// 固定种子的随机数（SplitMix64），保证每次跑的操作序列一样，失败可以复现
struct P3RNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum P3 {
    static let work = LocalTestAudio.workDir

    /// 读真实素材的一段（秒），没有素材时跳过
    static func clip(_ name: String, from start: Double, seconds: Double) throws -> AudioData {
        let path = work + name
        guard FileManager.default.fileExists(atPath: path) else { throw XCTSkip("没有测试素材 \(path)") }
        let a = try AudioFileIO.read(URL(fileURLWithPath: path))
        let s = min(a.frameCount, Int(start * a.sampleRate))
        let n = min(a.frameCount - s, Int(seconds * a.sampleRate))
        return AudioData(channels: a.channels.map { Array($0[s..<(s + n)]) }, sampleRate: a.sampleRate)
    }

    /// 不碰用户目录的 AppState：工程、我的预设都放在临时目录；不找分离引擎；静音
    @MainActor
    static func makeState(dir: URL) -> AppState {
        let s = AppState()
        s.projectsDirectoryOverride = dir.appendingPathComponent("projects", isDirectory: true)
        s.userPresetsDirectoryOverride = dir.appendingPathComponent("presets", isDirectory: true)
        s.recordsRecentProjects = false
        s.separationLocator = { nil }
        s.refreshSeparationRuntime()
        s.playback.outputVolume = 0
        return s
    }

    @MainActor
    static func wait(_ timeout: Double = 120, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return cond()
    }

    @MainActor
    static func waitLoaded(_ state: AppState, timeout: Double = 300) async -> Bool {
        await wait(timeout) { (state.project != nil && state.busy == nil) || (state.busy == nil && state.errorMessage != nil) }
    }

    @MainActor
    static func waitTune(_ state: AppState, timeout: Double = 180) async -> Bool {
        await wait(timeout) { state.isTuneUpToDate && !state.isRenderingTune }
    }

    @MainActor
    static func snapshot(_ s: AppState) -> EditSnapshot? {
        guard let p = s.project else { return nil }
        return EditSnapshot(pitch: p.pitch, noteEdits: p.noteEdits, mix: p.mix, presetID: p.presetID,
                            toneMatchEnabled: p.toneMatch?.enabled)
    }

    /// 按当前设置重新渲染修音（和 AppState 的后台渲染一样补齐/截断到人声长度）
    @MainActor
    static func expectedTuned(_ s: AppState) -> [Float]? {
        guard let a = s.analysis, let p = s.project else { return nil }
        var t = VocalTuner.render(s.vocalOriginal, sampleRate: p.sampleRate, analysis: a, settings: p.pitch, edits: p.noteEdits)
        if t.count != s.vocalOriginal.count {
            t = Array(t.prefix(s.vocalOriginal.count)) + [Float](repeating: 0, count: max(0, s.vocalOriginal.count - t.count))
        }
        return t
    }

    static func maxAbsDiff(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return .infinity }
        var m: Float = 0
        for i in a.indices { m = max(m, abs(a[i] - b[i])) }
        return m
    }

    /// 一个数值参数的“刁钻”取值：边界、越界、NaN/∞、极大值，或者范围内的随机值
    static func fuzzValue(_ lo: Double, _ hi: Double, _ rng: inout P3RNG) -> Double {
        let span = max(hi - lo, 1e-3)
        switch Int.random(in: 0..<12, using: &rng) {
        case 0: return lo
        case 1: return hi
        case 2: return lo - span * Double.random(in: 0.01...20, using: &rng)
        case 3: return hi + span * Double.random(in: 0.01...20, using: &rng)
        case 4: return [Double.nan, .infinity, -.infinity].randomElement(using: &rng)!
        case 5: return [0, -0.0, 1e300, -1e300, Double.leastNonzeroMagnitude].randomElement(using: &rng)!
        default: return Double.random(in: lo...hi, using: &rng)
        }
    }
}

final class P3_FuzzTests: XCTestCase {
    var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("P3-Fuzz-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tmp { try? FileManager.default.removeItem(at: tmp) }
    }

    // MARK: 参数表

    /// 修音参数：名字、写入方法（含越界值）
    private static let pitchFields: [(String, (inout PitchCorrectionSettings, inout P3RNG) -> Void)] = [
        ("enabled", { s, r in s.enabled = Bool.random(using: &r) }),
        ("key", { s, r in
            s.key = MusicalKey(tonic: Int.random(in: -30...30, using: &r), scale: ScaleKind.allCases.randomElement(using: &r)!)
        }),
        ("referenceA4", { s, r in s.referenceA4 = P3.fuzzValue(430, 450, &r) }),
        ("centerAmount", { s, r in s.centerAmount = P3.fuzzValue(0, 1, &r) }),
        ("driftAmount", { s, r in s.driftAmount = P3.fuzzValue(0, 1, &r) }),
        ("vibratoAmount", { s, r in s.vibratoAmount = P3.fuzzValue(0, 1.5, &r) }),
        ("transitionMs", { s, r in s.transitionMs = P3.fuzzValue(10, 300, &r) }),
        ("preserveAttackMs", { s, r in s.preserveAttackMs = P3.fuzzValue(0, 200, &r) }),
        ("style", { s, r in s.style = TuneStyle.allCases.randomElement(using: &r)! }),
        ("hardRetuneMs", { s, r in s.hardRetuneMs = P3.fuzzValue(0, 100, &r) }),
        ("breathReductionDb", { s, r in s.breathReductionDb = P3.fuzzValue(0, 18, &r) }),
    ]

    /// 混音参数：数值（范围见 Settings.swift 注释）、开关、EQ 频段
    private static let mixNumbers: [(String, WritableKeyPath<MixSettings, Double>, Double, Double)] = [
        ("vocal.inputTrimDb", \.vocal.inputTrimDb, -24, 24),
        ("vocal.highPassHz", \.vocal.highPassHz, 20, 300),
        ("vocal.volumeDb", \.vocal.volumeDb, -60, 12),
        ("vocal.pan", \.vocal.pan, -1, 1),
        ("gate.thresholdDb", \.vocal.noiseGate.thresholdDb, -75, -30),
        ("gate.ratio", \.vocal.noiseGate.ratio, 1, 4),
        ("gate.releaseMs", \.vocal.noiseGate.releaseMs, 20, 1000),
        ("leveler.maxBoostDb", \.vocal.leveler.maxBoostDb, 0, 8),
        ("comp.thresholdDb", \.vocal.compressor.thresholdDb, -50, 0),
        ("comp.ratio", \.vocal.compressor.ratio, 1, 20),
        ("comp.attackMs", \.vocal.compressor.attackMs, 0.1, 100),
        ("comp.releaseMs", \.vocal.compressor.releaseMs, 10, 1000),
        ("comp.kneeDb", \.vocal.compressor.kneeDb, 0, 18),
        ("comp.makeupDb", \.vocal.compressor.makeupDb, 0, 24),
        ("deEsser.frequency", \.vocal.deEsser.frequency, 3000, 10000),
        ("deEsser.maxReductionDb", \.vocal.deEsser.maxReductionDb, 0, 12),
        ("harsh.lowHz", \.vocal.harshness.lowHz, 1000, 5000),
        ("harsh.highHz", \.vocal.harshness.highHz, 1500, 8000),
        ("sat.drive", \.vocal.saturation.drive, 0, 1),
        ("sat.mix", \.vocal.saturation.mix, 0, 1),
        ("sat.warmth", \.vocal.saturation.warmth, 0, 1),
        ("room.decaySeconds", \.vocal.room.decaySeconds, 0.1, 8),
        ("reverb.preDelayMs", \.vocal.reverb.preDelayMs, 0, 200),
        ("reverb.decaySeconds", \.vocal.reverb.decaySeconds, 0.1, 8),
        ("reverb.highDecayRatio", \.vocal.reverb.highDecayRatio, 0.1, 1),
        ("reverb.size", \.vocal.reverb.size, 0, 1),
        ("reverb.lowCutHz", \.vocal.reverb.lowCutHz, 20, 1000),
        ("reverb.highCutHz", \.vocal.reverb.highCutHz, 1000, 20000),
        ("reverb.levelDb", \.vocal.reverb.levelDb, -60, 0),
        ("reverb.duckingDb", \.vocal.reverb.duckingDb, 0, 12),
        ("delay.leftMs", \.vocal.delay.leftMs, 1, 2000),
        ("delay.rightMs", \.vocal.delay.rightMs, 1, 2000),
        ("delay.feedback", \.vocal.delay.feedback, 0, 0.85),
        ("delay.levelDb", \.vocal.delay.levelDb, -60, 0),
        ("backing.volumeDb", \.backing.volumeDb, -60, 12),
        ("backing.duckLowMidDb", \.backing.duckLowMidDb, 0, 6),
        ("backing.duckBroadbandDb", \.backing.duckBroadbandDb, 0, 6),
        ("backing.highShelfDb", \.backing.highShelfDb, -6, 6),
        ("master.targetLUFS", \.master.targetLUFS, -23, -8),
        ("master.ceilingDbTP", \.master.ceilingDbTP, -3, -0.1),
    ]

    private static let mixBools: [(String, WritableKeyPath<MixSettings, Bool>)] = [
        ("vocal.highPassEnabled", \.vocal.highPassEnabled),
        ("gate.enabled", \.vocal.noiseGate.enabled),
        ("comp.enabled", \.vocal.compressor.enabled),
        ("eq.enabled", \.vocal.eq.enabled),
        ("room.enabled", \.vocal.room.enabled),
        ("reverb.enabled", \.vocal.reverb.enabled),
        ("delay.enabled", \.vocal.delay.enabled),
        ("backing.duckingEnabled", \.backing.duckingEnabled),
        ("master.normalize", \.master.normalize),
        ("master.limiterEnabled", \.master.limiterEnabled),
    ]

    // MARK: 不变量

    /// 每一步之后都要成立的条件；返回第一条不成立的说明（全部成立返回 nil）
    @MainActor
    private func invariantProblem(_ s: AppState) -> String? {
        if let e = s.errorMessage { return "弹出了错误：\(e)" }
        guard let p = s.project else { return "工程不见了" }
        guard let a = s.analysis else { return "分析结果不见了" }
        let n = a.track.frameCount
        if s.correctedCurve.count != n { return "修音曲线 \(s.correctedCurve.count) 帧，分析 \(n) 帧" }
        for i in 0..<n {
            let voiced = a.track.frequencies[i] > 0
            let v = s.correctedCurve[i]
            if voiced && !v.isFinite { return "第 \(i) 帧有声，但修音曲线是 \(v)" }
            if !voiced && !v.isNaN { return "第 \(i) 帧无声，修音曲线应为 NaN，实际 \(v)" }
        }
        let expected = PitchCorrector.correctedMidiCurve(analysis: a, settings: p.pitch, edits: p.noteEdits)
        for i in 0..<n {
            let x = s.correctedCurve[i], y = expected[i]
            if x.isNaN != y.isNaN || (!x.isNaN && abs(x - y) > 1e-4) {
                return "修音曲线第 \(i) 帧 \(x) 与按当前设置重算的 \(y) 不一致"
            }
        }
        if p.pitch != p.pitch.sanitized() { return "修音设置越界：\(p.pitch)" }
        if AppState.containsNonFiniteNumber(p.mix) { return "混音设置里有 NaN/∞" }
        for (id, e) in p.noteEdits where e != e.sanitized() || e.isEmpty { return "音符 \(id) 的修改不合法：\(e)" }
        if s.vocalTuned.count != s.vocalOriginal.count { return "修音缓冲 \(s.vocalTuned.count) ≠ 人声 \(s.vocalOriginal.count)" }
        if s.vocalTuned.contains(where: { !$0.isFinite }) { return "修音缓冲里有 NaN/∞" }
        for (name, v) in [("visibleStart", s.visibleStart), ("visibleDuration", s.visibleDuration),
                          ("visibleLowMidi", s.visibleLowMidi), ("visibleHighMidi", s.visibleHighMidi)] where !v.isFinite {
            return "\(name) = \(v)"
        }
        let tr = s.transport
        if !(tr.currentTime.isFinite && tr.currentTime >= 0 && tr.currentTime <= tr.duration + 1e-9) {
            return "播放头 \(tr.currentTime) 不在 0...\(tr.duration)"
        }
        if !(tr.loopStart.isFinite && tr.loopEnd.isFinite) { return "循环区不是有限值" }
        // 编辑器画图用的几何换算也不能出事（这里会走到整数换算）
        let g = PitchEditorGeometry(size: CGSize(width: 900, height: 500), startTime: s.visibleStart, duration: s.visibleDuration,
                                    lowMidi: s.visibleLowMidi, highMidi: s.visibleHighMidi)
        _ = g.visibleSemitoneRows
        _ = PitchEditorMath.curveSegments(values: s.correctedCurve, hopSeconds: a.track.frameDuration, geometry: g)
        let items = PitchEditorLayout.items(state: s, geometry: g)
        for it in items where !(it.center.isFinite && it.target.isFinite) { return "音块 \(it.id) 的位置不是有限值" }
        return nil
    }

    // MARK: 主测试

    @MainActor
    func testRandomOperationsKeepStateConsistent() async throws {
        // 只有人声的工程（6 秒）+ 带伴奏的工程（5 秒，分别导入人声和伴奏）
        let vocal = try P3.clip("Vocal.wav", from: 30, seconds: 6)
        let vURL = tmp.appendingPathComponent("随机-人声.wav")
        try AudioFileIO.writeWAV(vocal, to: vURL, bitDepth: .float32)
        let state = P3.makeState(dir: tmp)
        state.importAudio(url: vURL, containsBacking: false)
        let ok = await P3.waitLoaded(state)
        XCTAssertTrue(ok && state.project != nil, "导入失败：\(state.errorMessage ?? "超时")")
        guard state.project != nil else { return }
        _ = await P3.waitTune(state)
        // 种子和步数可以用环境变量换（手动多跑几轮找问题用）：P3_FUZZ_SEED=123 P3_FUZZ_SCALE=4
        let env = ProcessInfo.processInfo.environment
        let seed = env["P3_FUZZ_SEED"].flatMap { UInt64($0) } ?? 0x5EED_0003
        let scale = max(1, env["P3_FUZZ_SCALE"].flatMap { Int($0) } ?? 1)
        var rng = P3RNG(seed: seed)
        var log: [String] = []
        let failures1 = await fuzz(state, steps: 260 * scale, rng: &rng, log: &log, label: "只有人声")
        XCTAssertEqual(failures1, [], "随机操作出错（只有人声的工程）")
        await finalCheck(state, "只有人声")
        state.closeProject()

        // 带伴奏
        let v2 = try P3.clip("vocals.wav", from: 50, seconds: 5)
        let b2 = try P3.clip("rest.wav", from: 50, seconds: 5)
        let v2URL = tmp.appendingPathComponent("随机-人声2.wav"), b2URL = tmp.appendingPathComponent("随机-伴奏2.wav")
        try AudioFileIO.writeWAV(v2, to: v2URL, bitDepth: .float32)
        try AudioFileIO.writeWAV(b2, to: b2URL, bitDepth: .float32)
        state.importSeparateTracks(vocalURL: v2URL, backingURL: b2URL)
        let ok2 = await P3.waitLoaded(state)
        XCTAssertTrue(ok2 && state.backing != nil, "带伴奏的工程导入失败：\(state.errorMessage ?? "超时")")
        guard state.project != nil else { return }
        _ = await P3.waitTune(state)
        let failures2 = await fuzz(state, steps: 200 * scale, rng: &rng, log: &log, label: "带伴奏")
        XCTAssertEqual(failures2, [], "随机操作出错（带伴奏的工程）")
        await finalCheck(state, "带伴奏")
        state.closeProject()
        // 两个工程都在临时目录里，没有写到 ~/Music
        let pkgs = (try? FileManager.default.contentsOfDirectory(at: tmp.appendingPathComponent("projects"), includingPropertiesForKeys: nil)) ?? []
        XCTAssertEqual(pkgs.filter { $0.pathExtension == ProjectPackage.fileExtension }.count, 2)
    }

    /// 最后：等后台修音完成，修音缓冲与人声等长、没有 NaN，而且就是按最后一次修改渲染出来的
    @MainActor
    private func finalCheck(_ state: AppState, _ label: String) async {
        let done = await P3.waitTune(state)
        XCTAssertTrue(done, "\(label)：修音渲染没有结束")
        XCTAssertEqual(state.vocalTuned.count, state.vocalOriginal.count)
        XCTAssertFalse(state.vocalTuned.contains { !$0.isFinite }, "\(label)：修音缓冲里有 NaN")
        XCTAssertEqual(state.appliedTuneInput, AppState.TuneRenderInput(pitch: state.pitchSettings, edits: state.noteEdits),
                       "\(label)：采用的修音结果不是按最后一次修改算的")
        if let expected = P3.expectedTuned(state) {
            XCTAssertLessThan(P3.maxAbsDiff(state.vocalTuned, expected), 1e-6, "\(label)：修音缓冲和按当前设置重新渲染的结果不一致")
        }
        XCTAssertNil(invariantProblem(state), "\(label)：\(invariantProblem(state) ?? "")")
    }

    /// 跑 steps 步随机操作，返回出错的步骤说明（空 = 全部通过）
    @MainActor
    private func fuzz(_ state: AppState, steps: Int, rng: inout P3RNG, log: inout [String], label: String) async -> [String] {
        var failures: [String] = []
        var observed: [EditSnapshot] = P3.snapshot(state).map { [$0] } ?? []
        var exports = 0
        var counts: [String: Int] = [:]
        func remember() {
            if let s = P3.snapshot(state), observed.last != s { observed.append(s) }
        }
        for step in 0..<steps {
            guard let analysis = state.analysis, state.project != nil else { failures.append("第 \(step) 步前工程不见了"); break }
            let notes = analysis.notes
            let op = Int.random(in: 0..<100, using: &rng)
            var desc = ""
            // 一部分修改包在“手势”里（像拖动滑杆），每个手势一步撤销；其余的按 0.6 秒合并
            let gesture = Bool.random(using: &rng)
            switch op {
            case 0..<18:   // 修音参数
                let (name, write) = Self.pitchFields.randomElement(using: &rng)!
                var p = state.pitchSettings
                write(&p, &rng)
                desc = "修音 \(name)"
                if gesture { state.beginEditGesture() }
                state.pitchSettings = p
                if gesture { state.endEditGesture() }
                // 写入的值夹到合法范围；正常值原样保留
                if state.pitchSettings != p.sanitized() { failures.append("第 \(step) 步 \(desc)：写入后不是夹过的值") }
            case 18..<34:  // 混音参数
                var m = state.mixSettings
                if Int.random(in: 0..<5, using: &rng) == 0 {
                    let (name, kp) = Self.mixBools.randomElement(using: &rng)!
                    m[keyPath: kp].toggle()
                    desc = "混音开关 \(name)"
                } else if Int.random(in: 0..<4, using: &rng) == 0, !m.vocal.eq.bands.isEmpty {
                    let i = Int.random(in: 0..<m.vocal.eq.bands.count, using: &rng)
                    switch Int.random(in: 0..<4, using: &rng) {
                    case 0: m.vocal.eq.bands[i].frequency = P3.fuzzValue(20, 20000, &rng)
                    case 1: m.vocal.eq.bands[i].gainDb = P3.fuzzValue(-18, 18, &rng)
                    case 2: m.vocal.eq.bands[i].q = P3.fuzzValue(0.1, 10, &rng)
                    default: m.vocal.eq.bands[i].enabled.toggle()
                    }
                    desc = "EQ 第 \(i) 段"
                } else {
                    let (name, kp, lo, hi) = Self.mixNumbers.randomElement(using: &rng)!
                    m[keyPath: kp] = P3.fuzzValue(lo, hi, &rng)
                    desc = "混音 \(name) = \(m[keyPath: kp])"
                }
                let before = state.mixSettings
                if gesture { state.beginEditGesture() }
                state.mixSettings = m
                if gesture { state.endEditGesture() }
                let nonFinite = AppState.containsNonFiniteNumber(m)
                if nonFinite && state.mixSettings != before { failures.append("第 \(step) 步 \(desc)：含 NaN 的混音设置被收下了") }
                if !nonFinite && state.mixSettings != m { failures.append("第 \(step) 步 \(desc)：正常的混音设置没有生效") }
            case 34..<50:  // 拖动音符（像编辑器里那样：一个手势内多次改目标）
                guard !notes.isEmpty else { desc = "拖动（没有音符）"; break }
                var sel = Set<Int>()
                for _ in 0..<Int.random(in: 1...3, using: &rng) { sel.insert(notes.randomElement(using: &rng)!.id) }
                state.selectedNoteIDs = sel
                let anchor = sel.first!
                var startTargets: [Int: Double] = [:], shown: [Int: Double] = [:]
                for n in notes where sel.contains(n.id) {
                    startTargets[n.id] = state.targetMidi(of: n)
                    shown[n.id] = state.correctedCenter(of: n)
                }
                state.beginEditGesture()
                for _ in 0..<Int.random(in: 1...4, using: &rng) {
                    let delta: Double = Int.random(in: 0..<6, using: &rng) == 0
                        ? [200, -200, .nan, .infinity, 1e9].randomElement(using: &rng)!
                        : Double.random(in: -14...14, using: &rng)
                    let targets = PitchEditorMath.groupDragTargets(anchorID: anchor, startTargets: startTargets, displayedCenters: shown,
                                                                   delta: delta, fine: Bool.random(using: &rng))
                    for (id, t) in targets { state.setNoteTarget(id, midi: t) }
                }
                state.endEditGesture()
                desc = "拖动音符 \(sel.sorted())"
            case 50..<56:  // 直接设目标（含 0–127 之外、NaN、不存在的音符编号）
                let id = notes.isEmpty || Int.random(in: 0..<8, using: &rng) == 0 ? 99_999 : notes.randomElement(using: &rng)!.id
                let t = [-50, 0, 127, 300, .nan, -.infinity, Double.random(in: 40...80, using: &rng)].randomElement(using: &rng)!
                state.setNoteTarget(id, midi: t)
                desc = "音符 \(id) 目标 \(t)"
            case 56..<62:  // 选中 / 全选 / 升降 / 恢复 / 不修
                switch Int.random(in: 0..<6, using: &rng) {
                case 0: state.selectAllNotes(); desc = "全选"
                case 1: state.selectedNoteIDs = Set(notes.prefix(Int.random(in: 0...3, using: &rng)).map(\.id)); desc = "选几个"
                case 2:
                    let d = [1, -1, 0.1, -0.1, 12, -24, .nan, 500].randomElement(using: &rng)!
                    state.nudgeSelectedNotes(semitones: d); desc = "升降 \(d)"
                case 3: state.resetSelectedNotes(); desc = "恢复自动"
                case 4: state.toggleBypassSelectedNotes(); desc = "不修/恢复"
                default:
                    let e = NoteEdit(targetMidi: nil, centerAmount: P3.fuzzValue(0, 1, &rng), driftAmount: P3.fuzzValue(0, 1, &rng),
                                     bypass: false)
                    state.setNoteEdit(e, for: state.selectedNoteIDs); desc = "单独居中/稳定 \(e)"
                }
            case 62..<67:  // 预设
                switch Int.random(in: 0..<4, using: &rng) {
                case 0, 1:
                    if let p = state.presets.randomElement(using: &rng) { state.applyPreset(p); desc = "套预设 \(p.id)" }
                case 2:
                    state.saveCurrentAsPreset(name: ["我的 \(step % 3)", "  ", "a/b:c"].randomElement(using: &rng)!)
                    desc = "存为我的预设"
                default:
                    if let u = state.presets.first(where: { !$0.isBuiltIn }) { state.deleteUserPreset(u); desc = "删我的预设" }
                }
            case 67..<70:  // 音色匹配
                let on = Bool.random(using: &rng)
                state.setToneMatchEnabled(on)
                desc = "音色匹配 \(on)"
                if let tm = state.toneMatch, tm.enabled != on { failures.append("第 \(step) 步 \(desc)：开关没生效") }
            case 70..<80:  // 撤销 / 重做
                let k = Int.random(in: 1...4, using: &rng)
                let s0 = P3.snapshot(state)
                var done = 0
                for _ in 0..<k where state.canUndo {
                    state.undo()
                    done += 1
                    if let s = P3.snapshot(state), !observed.contains(s) {
                        failures.append("第 \(step) 步撤销后到了一个从来没出现过的状态")
                    }
                }
                desc = "撤销 \(done) 步"
                if done > 0 && Bool.random(using: &rng) {
                    for _ in 0..<done { state.redo() }
                    desc += " 再重做"
                    if P3.snapshot(state) != s0 { failures.append("第 \(step) 步撤销 \(done) 步再重做后没有回到原状态") }
                }
            case 80..<83:  // 重新识别调性
                state.autoDetectKey()
                desc = "重新识别调性"
            case 83..<88:  // 播放头、循环、A/B、静音、可视范围（含 NaN、越界）
                let weird: [Double] = [.nan, .infinity, -.infinity, -5, 0, state.transport.duration, state.transport.duration + 10, 1e300]
                switch Int.random(in: 0..<6, using: &rng) {
                case 0: state.seek(to: weird.randomElement(using: &rng)!); desc = "跳转"
                case 1: state.setLoop(start: weird.randomElement(using: &rng)!, end: weird.randomElement(using: &rng)!); desc = "循环区"
                case 2: state.toggleLoop(); desc = "循环开关"
                case 3: state.toggleAB(); desc = "A/B"
                case 4: state.setMonitor(vocalMuted: Bool.random(using: &rng), backingMuted: Bool.random(using: &rng)); desc = "静音"
                default:
                    state.visibleStart = weird.randomElement(using: &rng)!
                    state.visibleDuration = weird.randomElement(using: &rng)!
                    state.visibleLowMidi = weird.randomElement(using: &rng)!
                    state.visibleHighMidi = weird.randomElement(using: &rng)!
                    desc = "可视范围"
                }
            case 88..<93:  // 保存 / 关闭 / 重新打开：设置都要回来
                guard let url = state.projectURL, let before = state.project else { break }
                state.saveProject()
                state.closeProject()
                state.openProject(url: url)
                let loaded = await P3.waitLoaded(state)
                desc = "保存后重新打开"
                guard loaded, let after = state.project else { failures.append("第 \(step) 步重新打开失败：\(state.errorMessage ?? "超时")"); break }
                if after.pitch != before.pitch || after.noteEdits != before.noteEdits || after.mix != before.mix
                    || after.presetID != before.presetID || after.toneMatch != before.toneMatch {
                    failures.append("第 \(step) 步重新打开后设置和内存里的不一致")
                }
                observed = P3.snapshot(state).map { [$0] } ?? []
            case 93..<96:  // 导出小文件（偶尔中途取消；没有伴奏的工程也导出“只要伴奏”）
                guard exports < 4 else { desc = "导出（次数够了）"; break }
                exports += 1
                let content = ExportContent.allCases.randomElement(using: &rng)!
                let format = ExportFormat.allCases.randomElement(using: &rng)!
                let url = tmp.appendingPathComponent("导出-\(label)-\(step).\(format.fileExtension)")
                state.exportResult = nil
                state.export(to: url, format: format, content: content)
                desc = "导出 \(content.rawValue) \(format.rawValue)"
                if Int.random(in: 0..<4, using: &rng) == 0 {
                    state.cancelBusy()
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    // 取消时如果已经在写文件（这一步不可取消），文件写完会照常给出结果；否则不能留下文件
                    if FileManager.default.fileExists(atPath: url.path) {
                        let done = await P3.wait(10) { state.exportResult != nil }
                        if !done { failures.append("第 \(step) 步取消的导出留下了文件") }
                    }
                    desc += "（取消）"
                } else {
                    let finished = await P3.wait(300) { state.busy == nil }
                    guard finished, state.exportResult != nil, let audio = try? AudioFileIO.read(url) else {
                        failures.append("第 \(step) 步\(desc) 失败：\(state.errorMessage ?? "没有结果")"); break
                    }
                    if audio.frameCount < state.vocalOriginal.count - Int(audio.sampleRate * 0.01) {
                        failures.append("第 \(step) 步\(desc)：导出太短 \(audio.frameCount)")
                    }
                    if audio.channels.contains(where: { $0.contains { !$0.isFinite } }) { failures.append("第 \(step) 步\(desc)：导出有 NaN") }
                }
            default:       // 等一会儿：让后台修音/响度测量跑完一些，撤销分步
                let ms = [0, 5, 50, 700].randomElement(using: &rng)!
                try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                desc = "等 \(ms) ms"
            }
            log.append("\(label) #\(step) \(desc)")
            let kind = desc.split(separator: " ").first.map(String.init) ?? "?"
            counts[kind, default: 0] += 1
            remember()
            // 让主线程上排队的后台回调有机会执行（修音渲染完成、响度测量完成）
            await Task.yield()
            if let problem = invariantProblem(state) {
                failures.append("第 \(step) 步（\(desc)）之后：\(problem)")
                state.errorMessage = nil
                if failures.count > 5 { break }
            }
        }
        print("P3 随机操作（\(label)）\(steps) 步：" + counts.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: " ")
              + "；撤销栈 \(state.canUndo ? "非空" : "空")，音符修改 \(state.noteEdits.count) 个")
        if !failures.isEmpty {
            print("P3 随机操作最后 20 步：\n" + log.suffix(20).joined(separator: "\n"))
        }
        return failures
    }

    // MARK: 渲染竞态

    /// 修音渲染进行中连续快速修改 50 次：最终采用的结果必须对应最后一次修改；
    /// 采用的渲染编号只增不减（旧的渲染结果不会盖掉新的）
    @MainActor
    func testRapidEditsDuringRenderUseLatestResult() async throws {
        let vocal = try P3.clip("Vocal.wav", from: 20, seconds: 10)
        let url = tmp.appendingPathComponent("竞态.wav")
        try AudioFileIO.writeWAV(vocal, to: url, bitDepth: .float32)
        let state = P3.makeState(dir: tmp)
        state.importAudio(url: url, containsBacking: false)
        let ok = await P3.waitLoaded(state)
        XCTAssertTrue(ok && state.project != nil)
        guard let notes = state.analysis?.notes, notes.count >= 5 else { return XCTFail("音符太少") }
        _ = await P3.waitTune(state)

        var rng = P3RNG(seed: 0xACE)
        // 先触发一次渲染，等它真正开始在后台算（防抖 150 ms 之后）
        var p = state.pitchSettings
        p.centerAmount = 0.9
        state.pitchSettings = p
        let started = await P3.wait(5) { state.isRenderingTune && state.tuneLatestRequestID > state.tuneAppliedRequestID }
        XCTAssertTrue(started)
        try? await Task.sleep(nanoseconds: 200_000_000)

        var lastApplied = state.tuneAppliedRequestID
        var appliedSeen: [Int] = [lastApplied]
        var editsWhileInFlight = 0
        for i in 0..<50 {
            if state.isTuneRenderInFlight { editsWhileInFlight += 1 }
            // 中途两次停下来等渲染完成（中间结果被采用），然后接着快速修改
            if i == 17 || i == 34 {
                let ok = await P3.waitTune(state)
                XCTAssertTrue(ok)
                XCTAssertEqual(state.appliedTuneInput, AppState.TuneRenderInput(pitch: state.pitchSettings, edits: state.noteEdits),
                               "中途采用的修音不是当时最新的修改")
            }
            switch i % 5 {
            case 0:
                var s = state.pitchSettings
                s.centerAmount = Double.random(in: 0...1, using: &rng)
                state.pitchSettings = s
            case 1:
                let n = notes.randomElement(using: &rng)!
                state.setNoteTarget(n.id, midi: (state.targetMidi(of: n) + Double(Int.random(in: -3...3, using: &rng))).rounded())
            case 2:
                var s = state.pitchSettings
                s.driftAmount = Double.random(in: 0...1, using: &rng)
                state.pitchSettings = s
            case 3:
                state.selectedNoteIDs = [notes.randomElement(using: &rng)!.id]
                state.toggleBypassSelectedNotes()
            default:
                if state.canUndo && Bool.random(using: &rng) { state.undo() } else {
                    var s = state.pitchSettings
                    s.vibratoAmount = Double.random(in: 0...1.5, using: &rng)
                    state.pitchSettings = s
                }
            }
            // 每次修改之间随机停一下：有时不停（连续修改），有时停到防抖结束、后台渲染完成
            let ms = [0, 0, 1, 3, 20, 160, 400].randomElement(using: &rng)!
            if ms > 0 { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) } else { await Task.yield() }
            let applied = state.tuneAppliedRequestID
            XCTAssertGreaterThanOrEqual(applied, lastApplied, "采用的修音渲染编号倒退了（旧结果盖掉了新结果）")
            XCTAssertLessThanOrEqual(applied, state.tuneLatestRequestID)
            if applied != lastApplied { appliedSeen.append(applied) }
            lastApplied = applied
            // 曲线是同步重算的：任何时候都等于当前设置的曲线
            if let a = state.analysis, let pr = state.project {
                let c = PitchCorrector.correctedMidiCurve(analysis: a, settings: pr.pitch, edits: pr.noteEdits)
                XCTAssertTrue(zip(c, state.correctedCurve).allSatisfy { ($0.isNaN && $1.isNaN) || abs($0 - $1) < 1e-5 })
            }
        }
        let finalInput = AppState.TuneRenderInput(pitch: state.pitchSettings, edits: state.noteEdits)
        let done = await P3.waitTune(state)
        XCTAssertTrue(done, "修音渲染没有结束")
        XCTAssertEqual(state.tuneAppliedRequestID, state.tuneLatestRequestID)
        XCTAssertEqual(state.appliedTuneInput, finalInput, "最终采用的修音不是最后一次修改的结果")
        XCTAssertEqual(state.vocalTuned.count, state.vocalOriginal.count)
        if let expected = P3.expectedTuned(state) {
            XCTAssertLessThan(P3.maxAbsDiff(state.vocalTuned, expected), 1e-6, "修音缓冲和按最后一次修改重新渲染的结果不一致")
        }
        // 确实测到了“渲染进行中修改”，中途也有渲染结果被采用
        XCTAssertGreaterThanOrEqual(editsWhileInFlight, 10, "渲染进行中的修改太少，测试没覆盖到竞态")
        XCTAssertGreaterThanOrEqual(appliedSeen.count, 3, "中途没有渲染结果被采用：\(appliedSeen)")
        print("P3 竞态：渲染进行中修改 \(editsWhileInFlight) 次，采用过的渲染编号 \(appliedSeen)，最后请求编号 \(state.tuneLatestRequestID)")
        state.closeProject()
    }
}
