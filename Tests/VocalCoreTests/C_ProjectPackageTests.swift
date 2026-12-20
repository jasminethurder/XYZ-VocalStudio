import XCTest
@testable import VocalCore
import VocalDSP
import VocalPitch

final class C_ProjectPackageTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("C_ProjectPackageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func sine(_ n: Int, _ hz: Double, _ sr: Double, amp: Float = 0.3) -> [Float] {
        (0..<n).map { amp * Float(sin(2 * .pi * hz * Double($0) / sr)) }
    }

    func sampleProject() -> Project {
        var p = Project(name: "测试工程", sampleRate: 1, hasBacking: false, sourceFileName: nil,
                        createdAt: Date(timeIntervalSinceReferenceDate: 790_000_000.123))
        p.pitch.key = MusicalKey(tonic: 8, scale: .major)
        p.pitch.centerAmount = 0.61
        p.noteEdits = [
            3: NoteEdit(targetMidi: 61.25),
            12: NoteEdit(centerAmount: 0.2, driftAmount: 0.9),
            140: NoteEdit(bypass: true),
        ]
        p.mix.vocal.inputTrimDb = 4.5
        p.mix.backing.inputTrimDb = 4.5
        p.presetID = "warm-intimate"
        return p
    }

    func testCreateAndLoadRoundTrip() throws {
        let sr = 44100.0
        let n = 30_000
        let vocal = AudioData(channels: [sine(n, 440, sr), sine(n, 660, sr)], sampleRate: sr)
        // 伴奏：单声道、48 kHz、比人声短
        let backing = AudioData(mono: sine(20_000, 300, 48000, amp: 0.2), sampleRate: 48000)
        let src = dir.appendingPathComponent("原始录音.wav")
        try AudioFileIO.writeWAV(vocal, to: src, bitDepth: .int16)

        let url = dir.appendingPathComponent("a.vocalstudio", isDirectory: true)
        let created = try ProjectPackage.create(at: url, project: sampleProject(), vocal: vocal, backing: backing, sourceFile: src)
        XCTAssertEqual(created.project.sampleRate, sr)
        XCTAssertTrue(created.project.hasBacking)
        XCTAssertEqual(created.project.sourceFileName, "原始录音.wav")
        XCTAssertEqual(created.vocal.channelCount, 1)
        XCTAssertEqual(created.vocal.channels[0], vocal.mono())
        XCTAssertEqual(created.backing?.channelCount, 2)
        XCTAssertEqual(created.backing?.frameCount, n)
        XCTAssertEqual(created.backing?.sampleRate, sr)

        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: ProjectPackage.projectURL(in: url).path))
        XCTAssertTrue(fm.fileExists(atPath: ProjectPackage.vocalURL(in: url).path))
        XCTAssertTrue(fm.fileExists(atPath: ProjectPackage.backingURL(in: url).path))
        XCTAssertTrue(fm.fileExists(atPath: url.appendingPathComponent("cache").path))
        XCTAssertEqual(ProjectPackage.sourceURL(in: url)?.lastPathComponent, "source.wav")

        let loaded = try ProjectPackage.load(url)
        XCTAssertEqual(loaded.vocal, created.vocal, "32 位浮点 WAV 应逐样本还原")
        XCTAssertEqual(loaded.backing, created.backing)
        XCTAssertNil(loaded.analysis)
        var a = loaded.project, b = created.project
        XCTAssertEqual(a.createdAt.timeIntervalSinceReferenceDate, b.createdAt.timeIntervalSinceReferenceDate, accuracy: 0.002)
        XCTAssertEqual(a.modifiedAt.timeIntervalSinceReferenceDate, b.modifiedAt.timeIntervalSinceReferenceDate, accuracy: 0.002)
        a.createdAt = b.createdAt; a.modifiedAt = b.modifiedAt
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.noteEdits[3]?.targetMidi, 61.25)
        XCTAssertEqual(a.noteEdits[140]?.bypass, true)
        XCTAssertEqual(a.pitch.key, MusicalKey(tonic: 8, scale: .major))

        // 伴奏重采样后频率不变：300 Hz 的过零间隔
        let bk = loaded.backing!.channels[0]
        var crossings = 0
        for i in 1..<min(bk.count, 18_000) where bk[i - 1] < 0 && bk[i] >= 0 { crossings += 1 }
        XCTAssertEqual(Double(crossings) / (18_000 / sr), 300, accuracy: 5)
        // 超出原伴奏长度的部分补零
        XCTAssertEqual(bk[n - 1], 0)
    }

    func testProjectJSONFormat() throws {
        let url = dir.appendingPathComponent("j.vocalstudio", isDirectory: true)
        var p = sampleProject()
        p.sampleRate = 44100
        try ProjectPackage.save(p, to: url)
        let data = try Data(contentsOf: ProjectPackage.projectURL(in: url))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\n  "), "应带缩进")
        let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let edits = obj["noteEdits"] as? [String: Any]
        XCTAssertNotNil(edits, "[Int: NoteEdit] 应编码成以字符串为键的对象")
        XCTAssertEqual(Set(edits!.keys), ["3", "12", "140"])
        let created = obj["createdAt"] as? String
        XCTAssertNotNil(created)
        XCTAssertTrue(created!.hasSuffix("Z") && created!.contains("T"), "日期应为 ISO8601：\(created!)")
        // 键排序
        let keys = obj.keys.sorted()
        let firstKeyPos = keys.map { text.range(of: "\"\($0)\"")!.lowerBound }
        XCTAssertEqual(firstKeyPos, firstKeyPos.sorted())

        // 再存一次（覆盖）也能读回
        p.name = "改名"
        try ProjectPackage.save(p, to: url)
        let back = try ProjectPackage.makeDecoder().decode(Project.self, from: Data(contentsOf: ProjectPackage.projectURL(in: url)))
        XCTAssertEqual(back.name, "改名")
        XCTAssertEqual(back.noteEdits, p.noteEdits)
    }

    func testAnalysisCache() throws {
        let sr = 44100.0
        let n = 44100
        let url = dir.appendingPathComponent("c.vocalstudio", isDirectory: true)
        _ = try ProjectPackage.create(at: url, project: Project(name: "c", sampleRate: sr, hasBacking: false),
                                      vocal: AudioData(mono: sine(n, 220, sr), sampleRate: sr), backing: nil, sourceFile: nil)
        let frames = n / 256 + 1
        let track = PitchTrack(sampleRate: sr, hopSize: 256,
                               frequencies: (0..<frames).map { $0 % 7 == 0 ? 0 : 220 },
                               confidence: (0..<frames).map { _ in 0.9 },
                               rmsDb: (0..<frames).map { $0 == 0 ? -.infinity : -20 })
        let analysis = VocalAnalysis(track: track, notes: [Note(id: 0, startFrame: 3, endFrame: 80, detectedMidi: 57.02)],
                                     detectedKey: MusicalKey(tonic: 8, scale: .major),
                                     breaths: [BreathRegion(startSample: 100, endSample: 900, confidence: 0.7)],
                                     activeRMSDb: -23.4, peakDb: -6)
        try ProjectPackage.saveAnalysis(analysis, to: url)
        let loaded = try ProjectPackage.load(url)
        XCTAssertEqual(loaded.analysis?.notes, analysis.notes)
        XCTAssertEqual(loaded.analysis?.track.frequencies, analysis.track.frequencies)
        XCTAssertEqual(loaded.analysis?.track.rmsDb.first, -.infinity, "非有限数值也要能往返")
        XCTAssertEqual(loaded.analysis?.detectedKey, analysis.detectedKey)
        XCTAssertFalse(loaded.project.hasBacking)
        XCTAssertNil(loaded.backing)

        // 缓存坏了：当作没有
        try Data("{ broken".utf8).write(to: ProjectPackage.analysisURL(in: url))
        XCTAssertNil(try ProjectPackage.load(url).analysis)
        // 缓存与音频长度对不上：丢弃
        var other = analysis
        other.track.frequencies = Array(repeating: 220, count: frames * 2)
        other.track.confidence = Array(repeating: 1, count: frames * 2)
        other.track.rmsDb = Array(repeating: -20, count: frames * 2)
        try ProjectPackage.saveAnalysis(other, to: url)
        XCTAssertNil(try ProjectPackage.load(url).analysis)
    }

    func testRecreateOverwritesStaleCacheAndBacking() throws {
        let sr = 44100.0
        let url = dir.appendingPathComponent("r.vocalstudio", isDirectory: true)
        let v = AudioData(mono: sine(5000, 220, sr), sampleRate: sr)
        _ = try ProjectPackage.create(at: url, project: Project(name: "r", sampleRate: sr, hasBacking: true),
                                      vocal: v, backing: AudioData(mono: sine(5000, 110, sr), sampleRate: sr), sourceFile: nil)
        try Data("{}".utf8).write(to: ProjectPackage.analysisURL(in: url))
        _ = try ProjectPackage.create(at: url, project: Project(name: "r", sampleRate: sr, hasBacking: true),
                                      vocal: v, backing: nil, sourceFile: nil)
        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: ProjectPackage.analysisURL(in: url).path))
        XCTAssertFalse(fm.fileExists(atPath: ProjectPackage.backingURL(in: url).path))
        XCTAssertFalse(try ProjectPackage.load(url).project.hasBacking)
    }

    func testLoadErrors() throws {
        let notProject = dir.appendingPathComponent("x.vocalstudio", isDirectory: true)
        try FileManager.default.createDirectory(at: notProject, withIntermediateDirectories: true)
        XCTAssertThrowsError(try ProjectPackage.load(notProject)) { e in
            XCTAssertTrue((e as? LocalizedError)?.errorDescription?.contains("project.json") == true)
        }
        try Data("garbage".utf8).write(to: ProjectPackage.projectURL(in: notProject))
        XCTAssertThrowsError(try ProjectPackage.load(notProject))
        // project.json 正常但没有人声
        try ProjectPackage.save(Project(name: "x", sampleRate: 44100, hasBacking: false), to: notProject)
        XCTAssertThrowsError(try ProjectPackage.load(notProject))
    }

    func testUniqueLocation() throws {
        let a = ProjectPackage.uniqueLocation(in: dir, name: "我的歌")
        XCTAssertEqual(a.lastPathComponent, "我的歌.vocalstudio")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        let b = ProjectPackage.uniqueLocation(in: dir, name: "我的歌")
        XCTAssertEqual(b.lastPathComponent, "我的歌 2.vocalstudio")
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        XCTAssertEqual(ProjectPackage.uniqueLocation(in: dir, name: "我的歌").lastPathComponent, "我的歌 3.vocalstudio")
        XCTAssertEqual(ProjectPackage.uniqueLocation(in: dir, name: "a/b:c").lastPathComponent, "a-b-c.vocalstudio")
        XCTAssertEqual(ProjectPackage.uniqueLocation(in: dir, name: "  ").lastPathComponent, "未命名.vocalstudio")
        let def = ProjectPackage.defaultLocation(forName: "x")
        XCTAssertTrue(def.path.contains("Music/XYZ VocalStudio/"))
        XCTAssertEqual(def.pathExtension, "vocalstudio")
    }

    func testAutoSettings() {
        XCTAssertEqual(Project.autoInputTrimDb(activeRMSDb: -26), 6)
        XCTAssertEqual(Project.autoInputTrimDb(activeRMSDb: -60), 24)
        XCTAssertEqual(Project.autoInputTrimDb(activeRMSDb: 10), -24)
        XCTAssertEqual(Project.autoInputTrimDb(activeRMSDb: -.infinity), 0)
        var p = Project(name: "a", sampleRate: 44100, hasBacking: true)
        let track = PitchTrack(sampleRate: 44100, hopSize: 256, frequencies: [], confidence: [], rmsDb: [])
        p.applyAutoSettings(from: VocalAnalysis(track: track, notes: [], detectedKey: MusicalKey(tonic: 8, scale: .major),
                                                breaths: [], activeRMSDb: -27.5, peakDb: -3))
        XCTAssertEqual(p.pitch.key, MusicalKey(tonic: 8, scale: .major))
        XCTAssertEqual(p.mix.vocal.inputTrimDb, 7.5)
        XCTAssertEqual(p.mix.backing.inputTrimDb, 7.5)
    }
}
