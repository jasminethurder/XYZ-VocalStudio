import XCTest
import VocalCore
@testable import VocalStudio

final class LocalBackingTests: R3TestCase {
    @MainActor func testBothModesOnFreeCover() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["VOCALSTUDIO_LIVE_KARAOKE"] == "1" else { throw XCTSkip("需要联网及本机双模型") }
        let projects: URL = env["VOCALSTUDIO_SAMPLE_DIR"].map { URL(fileURLWithPath: $0) } ?? tmp
        let room = SingingRoom(in: projects)
        defer { room.shutdown() }
        room.query = "玻璃 + 汤令山"
        room.search(extract: true)
        let searched = await R3.wait(30) { room.idle }
        XCTAssertTrue(searched)
        let chosen = try XCTUnwrap(room.results.first, room.error ?? "未找到免费版本")
        print("匹配", chosen.title, chosen.artist, chosen.duration, room.resultNote, chosen.lyricReference as Any)
        guard chosen.id == 3383831558, chosen.isCover, chosen.artist == "蒜末" else {
            XCTFail("免费曲目有变动，停止测试")
            return
        }
        for mode in [BackingMode.instrumental, .harmony] {
            room.backingMode = mode
            room.load(song: chosen)
            let loaded = await R3.wait(600) { room.idle && !room.lyricBusy }
            XCTAssertTrue(loaded)
            let item = try XCTUnwrap(room.currentBacking, room.error ?? "未找到本地结果")
            XCTAssertEqual(item.mode, mode)
            let file = item.file(in: room.libraryRoot)
            let info = try AudioFileIO.info(file)
            print("实测", mode.label, file.path, info.duration, info.sampleRate, info.channels, room.lyrics.lines.count)
            XCTAssertEqual(info.duration, chosen.duration, accuracy: 0.5)
            XCTAssertEqual(info.sampleRate, 48000)
            XCTAssertEqual(info.channels, 2)
            XCTAssertGreaterThan(room.lyrics.lines.count, 12, room.lyricStatus)
            XCTAssertEqual(item.lrc, room.draft?.lrc)
            room.leave()
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            room.load(song: chosen)
            let reused = await R3.wait(8) { room.idle }
            XCTAssertTrue(reused)
            XCTAssertEqual(room.currentBacking?.id, item.id)
            room.leave()
        }
    }
}

extension LocalBackingTests {
    func testOriginalHasPriorityAndPaidSourceIsOnlyReference() throws {
        let json = """
        {"code":200,"result":{"songs":[
        {"id":1,"name":"唱歌","artists":[{"name":"歌手"}],"fee":1,"duration":190000},
        {"id":2,"name":"唱歌 cover 歌手","artists":[{"name":"甲"}],"fee":0,"duration":120000},
        {"id":3,"name":"唱歌 cover 歌手","artists":[{"name":"乙"}],"fee":0,"duration":189900},
        {"id":4,"name":"唱歌","artists":[{"name":"无关"}],"fee":0,"duration":190000},
        {"id":5,"name":"唱歌 伴奏","artists":[{"name":"歌手"}],"fee":0,"duration":190000}]}}
        """
        func rank(_ response: String) throws -> [LibrarySong] {
            let list = try JSONDecoder().decode(SongLibrary.Search.self, from: Data(response.utf8))
            return try SongLibrary.extractionMatches(list, query: SongQuery("唱歌 + 歌手")).songs
        }
        let matches = try rank(json)
        XCTAssertEqual(matches.map(\.id), [3,2])
        XCTAssertEqual(matches.first?.lyricReference, 1)
        XCTAssertNil(matches.last?.lyricReference)
        XCTAssertEqual(try rank(json.replacingOccurrences(of: "\"fee\":1", with: "\"fee\":0")).first?.id, 1)
    }

    @MainActor func testOfflineBackingIsIndependentOfDraftAndPersistsLyrics() async throws {
        let room = SingingRoom(in: tmp)
        let audio = R3.synthVocal(seconds: 4).stereo().resampled(to: 48000)
        let file = try writeWAV(audio, "test.wav")
        let item = LocalBacking(id: UUID(), created: Date(), mode: .harmony, title: "本地", song: nil, duration: audio.duration,
                                waveform: LocalBacking.waveform(audio), lrc: "", lyricTitle: "", offset: 0)
        try item.save(from: file, in: room.libraryRoot)
        XCTAssertThrowsError(try item.save(from: file, in: room.libraryRoot))
        let fresh = SingingRoom(in: tmp)
        let fromDisk = try XCTUnwrap(fresh.local.first)
        XCTAssertEqual(fromDisk.waveform.count, 640)
        fresh.openLocal(fromDisk)
        let opened = await R3.wait(5) { fresh.idle }
        XCTAssertTrue(opened)
        let copy = try XCTUnwrap(fresh.folder)
        XCTAssertNotEqual(copy, item.directory(in: room.libraryRoot))
        let lrc = "[00:01]试唱"
        fresh.use(LyricChoice(id: "local", label: "本地", duration: 4, lrc: lrc))
        fresh.draft?.lyricOffset = -0.5
        fresh.leave()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.file(in: room.libraryRoot).path))
        let saved = try XCTUnwrap(LocalBacking.list(in: room.libraryRoot).first)
        XCTAssertEqual(saved.lrc, lrc)
        XCTAssertEqual(saved.offset, -0.5)
        XCTAssertEqual(saved.draft.semitones, 0)
        XCTAssertEqual(saved.draft.versions, 0)
    }
}

extension LocalBackingTests {
    @MainActor func testCompareAtSameTimeOnlyBeforeRecording() async throws {
        let audio = R3.synthVocal(seconds: 5).stereo().resampled(to: 48000)
        let url = try writeWAV(audio, "local.wav")
        let identity = LocalBacking.fingerprint(audio)
        let libraryRoot = SingingRoom(in: tmp).libraryRoot
        for mode in BackingMode.allCases {
            let item = LocalBacking(id: UUID(), created: Date(), mode: mode, title: "同一个文件", song: nil,
                                    duration: audio.duration, waveform: [], lrc: "", lyricTitle: "", offset: 0, sourceID: identity)
            try item.save(from: url, in: libraryRoot)
        }
        let room = SingingRoom(in: tmp)
        let first = try XCTUnwrap(room.local.first)
        room.openLocal(first)
        let loaded = await R3.wait(5) { room.idle }
        XCTAssertTrue(loaded)
        let before = try XCTUnwrap(room.folder)
        let alternate = try XCTUnwrap(room.alternate)
        room.seek(2.5)
        room.switchBacking()
        let switched = await R3.wait(5) { room.idle }
        XCTAssertTrue(switched)
        XCTAssertEqual(room.position, 2.5)
        XCTAssertEqual(room.draft?.backingID, alternate.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: before.path))
        room.draft?.versions = 1
        XCTAssertNil(room.alternate)
        room.draft?.versions = 0
        room.leave()
        XCTAssertEqual(LocalBacking.list(in: libraryRoot).count, 2)
    }
}
