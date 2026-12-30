import XCTest
import VocalCore
@testable import VocalStudio

final class SongLibraryTests: XCTestCase {
    func testTimedLines() {
        let lrc = SongLyrics("[offset:+100]\r\n[ar:0]\n[00:01.20][00:12:30]早安\n[00:05]<00:05.0>早<00:05.20>晨\n[00:05]duplicate")
        XCTAssertEqual(lrc.lines.map(\.text), ["早安","早晨","早安"])
        XCTAssertEqual(lrc.index(at: 1), -1)
        XCTAssertEqual(lrc.index(at: 1.2), 0)
        XCTAssertEqual(lrc.index(at: 88), 2)
        XCTAssertEqual(lrc.index(at: 5), 1)
        XCTAssertEqual(lrc.lines[1].words.last!.time, 5.1, accuracy: 0.0001)
        XCTAssertEqual(lrc.countdown(at: 0.2), 1)
        XCTAssertNil(lrc.countdown(at: 5.1))
        XCTAssertEqual(SongLyrics("[00:01]a\n[00:18]b").countdown(at: 15.2), 3)
        XCTAssertEqual(LibrarySong.lyricQuery("晴天 (纯净版) (伴奏)"), "晴天")
    }

    func testSearchFiltersRestrictedAndUnrelatedResults() throws {
        let json = #"{"code":200,"result":{"songs":[{"id":3,"fee":0,"duration":123000,"name":"abc（伴奏）"},{"id":4,"fee":8,"duration":123000,"name":"abc 伴奏"},{"id":6,"fee":0,"duration":123000,"name":"abc"},{"id":9,"fee":0,"duration":123000,"name":"unrelated 伴奏"}]}}"#
        let s = try JSONDecoder().decode(SongLibrary.Search.self, from: Data(json.utf8))
        XCTAssertEqual(try s.candidates(for: "abc").map(\.id), [3])
    }

    func testLiveProviders() async throws {
        guard ProcessInfo.processInfo.environment["VOCALSTUDIO_LIVE_SEARCH"] == "1" else {
            throw XCTSkip("仅在显式启用时联网")
        }
        let results = try await SongLibrary.search("晴天").songs.filter { $0.source == nil }
        print("伴奏结果", results.count)
        let song = try XCTUnwrap(results.first)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp3")
        defer { try? FileManager.default.removeItem(at: url) }
        try await SongLibrary.download(song, to: url)
        let audio = try AudioFileIO.read(url)
        print("伴奏时长",audio.duration)
        XCTAssertEqual(audio.duration, song.duration, accuracy: 3)
        let embedded = try await SongLibrary.embeddedLyrics(song)
        if let embedded { print("同版歌词行数", SongLyrics(embedded.lrc).lines.count) }
        let candidates = try await SongLibrary.lyrics("晴天 周杰伦", duration: audio.duration)
        let best = try XCTUnwrap(candidates.first)
        print("歌词版本", candidates.count, "歌词行数", SongLyrics(best.lrc).lines.count)
        XCTAssertGreaterThan(SongLyrics(best.lrc).lines.count, 8)
    }
}
