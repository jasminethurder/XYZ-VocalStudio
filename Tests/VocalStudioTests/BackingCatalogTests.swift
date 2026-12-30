import XCTest
import VocalCore
@testable import VocalStudio

final class BackingCatalogTests: R3TestCase {
    private let link = "https://www.banzouzhijia.cn/music/44018.html"
    private let player = """
    <html><body><div id="pitch-player" data-id="44018" data-name="玻璃 - Gareth.T"
    data-purl="https://cdn.bzzhijia.com:520/song.mp3" data-dur="03:05"></div></body></html>
    """

    func testCatalogHTMLAndAllowedURLs() throws {
        XCTAssertEqual(BackingCatalog.pageID(link + "?source=share"), 44018)
        XCTAssertNil(BackingCatalog.pageID("https://www.banzouzhijia.cn.example.org/music/44018.html"))
        XCTAssertNil(BackingCatalog.pageID("https://www.banzouzhijia.cn/music/down-44018.html"))
        XCTAssertNil(BackingCatalog.pageID("https://test@www.banzouzhijia.cn/music/44018.html"))
        let info = try BackingCatalog.parsePlayer(Data(player.utf8), id: 44018)
        XCTAssertEqual(info.song.lookupTitle,"玻璃")
        XCTAssertEqual(info.song.duration,185)
        XCTAssertEqual(info.song.page.absoluteString, link)
        XCTAssertThrowsError(try BackingCatalog.parsePlayer(Data(player.utf8), id: 4399))
        let bad = player.replacingOccurrences(of: "cdn.bzzhijia.com", with: "localhost")
        XCTAssertThrowsError(try BackingCatalog.parsePlayer(Data(bad.utf8), id: 44018))
        let table = """
        <table><tbody id="res_so">
        <tr><td><a title="玻璃 - Gareth.T" class="listLeft2" href="\(link)"><i>1</i>玻璃</a></td>
        <td><a>和声伴奏</a></td><td>佚名</td><td>320</td><td>03:05</td><td>20</td></tr>
        <tr><td>错误项</td></tr></tbody></table>
        """
        let items = try BackingCatalog.parseList(Data(table.utf8),keyword:"玻璃")
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.source, .practice)
        XCTAssertEqual(items.first?.title, "玻璃 - Gareth.T")
        XCTAssertEqual(items.first?.artist, "和声伴奏")
    }

    func testCatalogMergeAndLegacyFavorites() throws {
        let json = #"{"id":44018,"title":"玻璃窗 伴奏","artist":"歌手","duration":200}"#
        let old = try JSONDecoder().decode(LibrarySong.self, from: Data(json.utf8))
        let new = try BackingCatalog.parsePlayer(Data(player.utf8), id: 44018).song
        XCTAssertNil(old.source)
        XCTAssertNotEqual(old.key,new.key)
        let query = SongQuery("玻璃 + 汤令山")
        XCTAssertEqual(query.catalogTerms, ["玻璃","汤令山"])
        XCTAssertEqual(SongQuery("汤令山 - 玻璃").catalogTerms, ["汤令山","玻璃"])
        XCTAssertEqual(SongQuery("Someone Like You").catalogTerms, ["Someone Like You"])
        let both = try SongLibrary.merge(.success([old]),.success([new,new]),for:query)
        XCTAssertEqual(both.songs, [new,old])
        let partial = try SongLibrary.merge(.failure(URLError(.timedOut)),.success([new]),for:query)
        XCTAssertEqual(partial.songs,[new])
        XCTAssertFalse(partial.notice.isEmpty)
        XCTAssertThrowsError(try SongLibrary.merge(.failure(URLError(.timedOut)),.failure(URLError(.timedOut)),for:query))
    }

    func testStrictLyricsAndFreeSeparation() throws {
        let song = try BackingCatalog.parsePlayer(Data(player.utf8), id: 44018).song
        let json = """
        {"code":200,"result":{"songs":[
        {"id":1,"fee":0,"name":"玻璃","duration":185000,"artists":[{"name":"别人"}]},
        {"id":2,"fee":0,"name":"玻璃","duration":141000,"artists":[{"name":"Gareth.T"}]},
        {"id":3,"fee":1,"name":"玻璃","duration":185040,"artists":[{"name":"Gareth.T"}]},
        {"id":4,"fee":0,"name":"玻璃 (钢琴版)","duration":185000},
        {"id":5,"fee":8,"name":"玻璃 (伴奏)","duration":185000}]}}
        """
        let response = try JSONDecoder().decode(SongLibrary.Search.self, from: Data(json.utf8))
        XCTAssertEqual(SongLibrary.referenceID(for: song, in: response),3)
        XCTAssertEqual(try response.candidates(for:"玻璃").map(\.id),[4])
        let originals = try response.candidates(for:"玻璃",extract:true)
        XCTAssertEqual(originals.map(\.id),[1,2])
        XCTAssertTrue(originals.allSatisfy { $0.source == .separate })
    }

    @MainActor func testLiveExtractFromFreeSong() async throws {
        guard ProcessInfo.processInfo.environment["VOCALSTUDIO_LIVE_EXTRACT"] == "1",
              SeparationEngine.locateRuntime() != nil else { throw XCTSkip("需要显式启用联网分离测试和本机 Demucs") }
        let room = SingingRoom(in: tmp)
        defer { room.shutdown() }
        room.query = "玻璃 + 汤令山"
        room.search(extract: true)
        let finished = await R3.wait(25) { room.idle }
        XCTAssertTrue(finished)
        let choices = room.results.filter { $0.title.contains("玻璃") && $0.title.contains("汤令山") }
        print("可提取候选", room.results.count, "含歌名和歌手", choices.count)
        let choice = try XCTUnwrap(choices.min { abs($0.duration-185) < abs($1.duration-185) })
        XCTAssertEqual(choice.source, .separate)
        room.load(song: choice)
        let ready = await R3.wait(360) { room.idle }
        XCTAssertTrue(ready)
        let draft = try XCTUnwrap(room.draft, room.error ?? "分离未成功")
        let audio = try AudioFileIO.read(draft.backing(XCTUnwrap(room.folder)))
        print("免费曲目分离",choice.title,choice.artist,audio.duration)
        XCTAssertEqual(audio.duration, choice.duration, accuracy: 3)
        XCTAssertEqual(audio.channelCount, 2)
        try ImportProblem.check(audio)
    }

    @MainActor func testLiveLinkAndSearch() async throws {
        guard ProcessInfo.processInfo.environment["VOCALSTUDIO_LIVE_SEARCH"] == "1" else { throw XCTSkip("按需实测在线曲库") }
        let room = SingingRoom(in: tmp)
        defer { room.shutdown() }
        room.query = "玻璃 + 汤令山"
        room.search()
        let finished = await R3.wait(35) { room.idle }
        XCTAssertTrue(finished)
        print("匹配曲目",room.results.prefix(5).map(\.title),room.resultNote)
        XCTAssertEqual(room.results.first?.key, "practice-44018", room.error ?? "曲目未匹配")
        room.query = link
        room.search()
        var intermediateProgress = false
        let loaded = await R3.wait(205) {
            if let value = room.downloadPercent, (1..<100).contains(value) { intermediateProgress = true }
            return room.idle && !room.lyricBusy
        }
        print("收到下载进度", intermediateProgress)
        XCTAssertTrue(loaded)
        XCTAssertEqual(room.draft?.song?.key,"practice-44018",room.error ?? "未载入网页伴奏")
        let folder = try XCTUnwrap(room.folder)
        let draft = try XCTUnwrap(room.draft)
        let audio = try AudioFileIO.info(draft.backing(folder))
        print("链接实测",draft.title,audio.duration,audio.channels,room.lyrics.lines.count,draft.lyricTitle)
        XCTAssertEqual(audio.duration,185,accuracy:1)
        XCTAssertEqual(audio.channels,2)
        XCTAssertGreaterThan(room.lyrics.lines.count,10,room.lyricStatus)
    }
}
