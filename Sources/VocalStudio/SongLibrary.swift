import Foundation
import VocalCore

struct LibrarySong: Codable, Equatable, Sendable {
    // 2.0 旧收藏和草稿缺少 source 字段，对应网易云的现成伴奏。
    enum Source: String, Codable, Sendable { case practice, separate }
    let id: Int
    let title: String
    let artist: String
    let duration: Double
    var source: Source?
    var lyricHint: String?
    var lyricReference: Int?
    var isCover: Bool {
        title.range(of: #"(?i)cover|翻唱|翻自|翻自于|翻版"#, options: .regularExpression) != nil
    }
    var key: String { "\(source?.rawValue ?? "backing")-\(id)" }
    var origin: String { source == .practice ? "伴奏之家" : "网易云音乐" }
    var page: URL {
        if source == .practice { return URL(string: "\(BackingCatalog.site)/music/\(id).html")! }
        return URL(string: "https://music.163.com/song?id=\(id)")!
    }

    var lookupTitle: String {
        if let lyricHint, !lyricHint.isEmpty { return lyricHint }
        return Self.lyricQuery(title.components(separatedBy: " - ").first ?? title)
    }

    static func lyricQuery(_ title: String) -> String {
        let clean = title.replacingOccurrences(
            of: #"(?i)[\s（(【\[]*(?:纯净版|伴奏(?:版|曲)?|instrumental|karaoke|off vocal)[\s）)】\]]*"#,
            with: " ", options: .regularExpression)
        return clean.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct LyricChoice: Identifiable, Sendable {
    let id: String
    let label: String
    let duration: Double
    let lrc: String
}

/// 只跟随公开的音乐 CDN HTTPS 地址。部分外链返回 http Location，在发出请求前升级为 https。
private final class MusicRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: (@Sendable (Int) -> Void)?
    // 每个下载拥有自己的 delegate，不在多个任务之间共享观察对象。
    private var observation: NSKeyValueObservation?

    init(report: (@Sendable (Int) -> Void)? = nil) { self.report = report }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        guard let report else { return }
        observation = task.progress.observe(\.fractionCompleted, options: [.new]) { progress, _ in
            guard progress.totalUnitCount > 0 else { return }
            report(Int(min(1, max(0, progress.fractionCompleted)) * 100))
        }
    }

    static func secure(_ url: URL) -> URL? {
        if BackingCatalog.audioAllowed(url) { return url }
        guard let host = url.host?.lowercased(),
              host == "music.163.com" || host.hasSuffix(".music.126.net") || host == "lrclib.net" || host == "www.banzouzhijia.cn",
              ["https","http"].contains(url.scheme), url.port == nil, url.user == nil, url.password == nil,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = "https"
        return components.url
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, let safe = Self.secure(url) else { completionHandler(nil); return }
        var next = request
        next.url = safe
        completionHandler(next)
    }
}

enum SongLibrary {
    static let client: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 180
        config.httpAdditionalHeaders = ["User-Agent":"XYZ-VocalStudio/2.2.0 (https://github.com/jasminethurder/XYZ-VocalStudio)"]
        return URLSession(configuration: config, delegate: MusicRedirect(), delegateQueue: nil)
    }()

    static func url(_ base: String, _ items: [(String,String)]) -> URL {
        var u = URLComponents(string: base)!
        u.queryItems = items.map { URLQueryItem(name: $0.0, value: $0.1) }
        u.percentEncodedQuery = u.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return u.url!
    }

    private static func get<T: Decodable>(_ url: URL, timeout: TimeInterval = 15) async throws -> T {
        let (data, response) = try await client.data(for: URLRequest(url: url, timeoutInterval: timeout))
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 6_000_000 else {
            throw SingingError("曲库暂不可用，请稍后再试或导入本地文件。")
        }
        guard let result = try? JSONDecoder().decode(T.self, from: data) else {
            throw SingingError("曲库返回的数据无法识别，请稍后再试。")
        }
        return result
    }

    struct Search: Decodable {
        struct Artist: Decodable { let name: String }
        struct Song: Decodable {
            let id: Int
            let name: String
            let artists: [Artist]?
            let fee: Int?
            let status: Int?
            let duration: Double?
        }
        struct Results: Decodable { let songs: [Song]? }
        let result: Results?
        let code: Int

        func candidates(for query: String, extract: Bool = false) throws -> [LibrarySong] {
            if code == 406 { throw SingingError("网易云音乐搜索过于频繁，请稍后再试。") }
            guard code == 200 else { throw SingingError("搜索暂不可用，请稍后重试。") }
            let terms = LibrarySong.lyricQuery(query).lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            var seen = Set<Int>()
            let songs = (result?.songs ?? []).compactMap { s -> LibrarySong? in
                let name = s.name.lowercased()
                let artist = s.artists?.map(\.name).joined(separator: " / ") ?? ""
                let instrumental = ["伴奏","instrumental","karaoke","off vocal","off-vocal","backing track",
                                    "无人声","无主唱","纯音乐","纯钢琴","钢琴版","吉他弹奏"].contains(where: name.contains)
                guard instrumental != extract, s.id > 0, s.fee == 0, (s.status ?? 0) >= 0, let ms = s.duration,
                      (10_000...900_000).contains(ms), seen.insert(s.id).inserted,
                      !extract || ms >= 60_000,
                      terms.contains(where: { name.contains($0) || artist.lowercased().contains($0) }) else { return nil }
                return LibrarySong(id: s.id, title: s.name, artist: artist, duration: ms/1000, source: extract ? .separate : nil)
            }
            let matches = songs.filter { song in terms.contains(where: { song.title.lowercased().contains($0) }) }
            return matches.isEmpty ? songs : matches
        }
    }

    static func netease(_ query: String) async throws -> Search {
        try await get(url("https://music.163.com/api/search/get/web",
                          [("s",query),("type","1"),("offset","0"),("limit","80")]), timeout: 8)
    }

    struct Matches {
        var songs: [LibrarySong]
        var notice: String = ""
    }

    private static func attempt(_ action: () async throws -> [LibrarySong]) async -> Result<[LibrarySong],Error> {
        do { return .success(try await action()) }
        catch { return .failure(error) }
    }

    static func search(_ input: String, extract: Bool = false) async throws -> Matches {
        let query = SongQuery(input)
        guard !query.text.isEmpty else { return Matches(songs: []) }
        if extract {
            return try extractionMatches(try await netease(query.text), query: query)
        }
        async let music = attempt {
            try await netease(query.text + " 伴奏").candidates(for: query.text)
        }
        async let practice = attempt {
            var list = [LibrarySong]()
            for key in query.catalogTerms {
                try Task.checkCancellation()
                do { list += try await BackingCatalog.search(key) }
                catch { if list.isEmpty { throw error } }
            }
            return list
        }
        let (main, extra) = await (music, practice)
        try Task.checkCancellation()
        return try merge(main, extra, for: query)
    }

    /// 付费条目仅提供版本、时长和歌词参考，不进入音频候选。
    static func extractionMatches(_ response: Search, query: SongQuery) throws -> Matches {
        let available = try response.candidates(for: query.text, extract: true)
        let terms = query.terms.map { $0.lowercased() }
        let reference = response.result?.songs?.first { song in
            let name = song.name.lowercased()
            return song.id > 0 && (song.duration ?? 0) >= 60_000 &&
                (terms.contains(name) || query.text.lowercased() == name)
        }
        let length = (reference?.duration ?? 0) / 1000
        let title = reference?.name.lowercased()
        func matches(_ song: LibrarySong) -> Bool {
            let key = (song.title + " " + song.artist).lowercased()
            return terms.allSatisfy(key.contains)
        }
        func score(_ song: LibrarySong) -> Int {
            var rank = query.rank(song)
            if matches(song) { rank += 150 }
            if reference?.id == song.id { rank += 200 }
            if !song.isCover && song.title.lowercased() == title && matches(song) { rank += 100 }
            if length > 0 { rank += max(0, 60 - 4 * Int(abs(song.duration - length))) }
            return rank
        }
        let strong = available.filter(matches)
        var list = (strong.isEmpty ? available : strong).map { song -> LibrarySong in
            var result = song
            if let reference, let title, song.title.lowercased().contains(title), matches(song),
               song.id != reference.id, abs(song.duration - length) < 3 {
                result.lyricReference = reference.id
                result.lyricHint = query.text
            }
            return result
        }
        list.sort { score($0) > score($1) }
        var notice = ""
        if let reference, reference.fee != 0, let artist = reference.artists?.first?.name {
            notice = "\(artist) 的《\(reference.name)》未开放免费音频"
        }
        if strong.isEmpty && !list.isEmpty { notice = "仅匹配部分关键词，请核对歌手" }
        return Matches(songs: list, notice: notice)
    }

    static func merge(_ main: Result<[LibrarySong],Error>, _ extra: Result<[LibrarySong],Error>,
                      for query: SongQuery) throws -> Matches {
        var songs = [LibrarySong](), notice = ""
        switch main {
        case .success(let items): songs += items
        case .failure: notice = "网易云音乐暂时不可用"
        }
        switch extra {
        case .success(let items): songs += items
        case .failure:
            if !notice.isEmpty { throw SingingError("两个曲库暂时都无法访问，请稍后重试或导入本地音乐。") }
            notice = "伴奏之家暂时不可用"
        }
        return Matches(songs: sorted(songs, for: query), notice: notice)
    }

    static func sorted(_ list: [LibrarySong], for query: SongQuery) -> [LibrarySong] {
        var seen = Set<String>()
        return list.filter { seen.insert($0.key).inserted }
            .map { (song: $0, rank: query.rank($0)) }
            .sorted { $0.rank > $1.rank }.map(\.song)
    }

    /// 网页伴奏没有网易云歌曲 ID。只用同名、同艺人、时长接近的曲目查歌词。
    static func referenceID(for song: LibrarySong, in response: Search) -> Int? {
        let title = song.title.lowercased()
        return response.result?.songs?.first { candidate in
            guard candidate.id > 0, let ms = candidate.duration, abs(ms/1000-song.duration) <= 3,
                  candidate.name.count > 0, title.contains(candidate.name.lowercased()),
                  let artists = candidate.artists else { return false }
            return artists.contains { !$0.name.isEmpty && title.contains($0.name.lowercased()) }
        }?.id
    }

    /// 同名曲经常有不同前奏、不同编曲，优先用伴奏 ID 自带的时间轴。
    static func embeddedLyrics(_ song: LibrarySong) async throws -> LyricChoice? {
        if let own = try? await timedLyrics(song, reference: nil) { return own }
        try Task.checkCancellation()
        guard song.source == .separate, let reference = song.lyricReference, reference > 0 else { return nil }
        return try await timedLyrics(song, reference: reference)
    }

    private static func timedLyrics(_ song: LibrarySong, reference: Int?) async throws -> LyricChoice? {
        struct Response: Decodable {
            struct Timed: Decodable { let lyric: String? }
            let lrc: Timed?
        }
        let id: Int
        if song.source == .practice {
            let query = LibrarySong.lyricQuery(song.title).replacingOccurrences(of: " - ", with: " ")
            guard let reference = referenceID(for: song, in: try await netease(query)) else { return nil }
            id = reference
        } else { id = reference ?? song.id }
        let response: Response = try await get(url("https://music.163.com/api/song/lyric",
            [("id", String(id)), ("lv","-1"), ("kv","-1")]))
        guard let source = response.lrc?.lyric, source.utf8.count <= 500_000 else { return nil }
        let parsed = SongLyrics(source)
        guard parsed.lines.count >= 4, let last = parsed.lines.last,
              last.time > min(15, song.duration * 0.5), last.time <= song.duration + 3 else { return nil }
        let label = reference != nil ? "相近版本，注意校时" : song.source == .practice ? "同版匹配" : "配套歌词"
        return LyricChoice(id: "song-\(id)", label: "\(song.title) · \(label)", duration: song.duration, lrc: source)
    }

    struct LRCResult: Decodable {
        let id: Int
        let trackName: String
        let artistName: String
        let albumName: String?
        let duration: Double?
        let syncedLyrics: String?
    }

    static func lyrics(_ query: String, duration: Double) async throws -> [LyricChoice] {
        let response: [LRCResult] = try await get(url("https://lrclib.net/api/search", [("q",query)]))
        var seen = Set<String>()
        let list = response.compactMap { item -> LyricChoice? in
            guard let lrc = item.syncedLyrics, !lrc.isEmpty, lrc.utf8.count < 500_000,
                  seen.insert(lrc).inserted, lrc.contains("[") else { return nil }
            let album = item.albumName.flatMap { $0 == item.trackName || $0.isEmpty ? nil : " · " + $0 } ?? ""
            return LyricChoice(id: "lrc-\(item.id)", label: "\(item.trackName) · \(item.artistName)\(album)",
                               duration: item.duration ?? 0, lrc: lrc)
        }
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace)
        let exact = list.filter { item in terms.allSatisfy { item.label.lowercased().contains($0) } }
        let similar = list.filter { item in !terms.allSatisfy { item.label.lowercased().contains($0) } }
        return [exact,similar].flatMap { group in group.sorted { abs($0.duration-duration) < abs($1.duration-duration) } }
    }

    static func download(_ song: LibrarySong, to target: URL, player: BackingCatalog.Player? = nil,
                         progress: (@Sendable (Int) -> Void)? = nil) async throws {
        let source: URL
        if song.source == .practice {
            let info: BackingCatalog.Player
            if let player { info = player } else { info = try await BackingCatalog.player(id: song.id) }
            guard info.song.id == song.id, BackingCatalog.audioAllowed(info.url) else { throw SingingError("试听地址无效。") }
            source = info.url
        } else {
            source = url("https://music.163.com/song/media/outer/url", [("id","\(song.id).mp3")])
        }
        var request = URLRequest(url: source)
        request.timeoutInterval = 30
        let (temp, response) = try await client.download(for: request, delegate: MusicRedirect(report: progress))
        defer { try? FileManager.default.removeItem(at: temp) }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.mimeType?.hasPrefix("audio/") == true || response.mimeType == "application/octet-stream",
              let size = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 1024, size <= 50_000_000
        else { throw SingingError("该版本没有可用的免费音频，请换一个版本或导入本地文件。") }
        try FileManager.default.moveItem(at: temp, to: target)
        let info = try AudioFileIO.info(target)
        guard info.duration.isFinite, abs(info.duration - song.duration) < 3 else {
            throw SingingError("只找到了试听片段或时长不符，已停止载入。请换一个版本。")
        }
    }
}
