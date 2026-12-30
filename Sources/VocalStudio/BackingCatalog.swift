import Foundation

/// 只读伴奏之家的公开曲目列表和试听播放器。下载页、会员账号和付费版本不参与解析。
enum BackingCatalog {
    static let site = "https://www.banzouzhijia.cn"

    static func pageID(_ value: String) -> Int? {
        guard let u = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              u.scheme?.lowercased() == "https",
              ["www.banzouzhijia.cn", "banzouzhijia.cn"].contains(u.host?.lowercased() ?? ""),
              u.port == nil, u.user == nil, u.password == nil else { return nil }
        let parts = u.percentEncodedPath.components(separatedBy: "/")
        guard parts.count == 3, parts[0].isEmpty, parts[1] == "music", parts[2].hasSuffix(".html"),
              let id = Int(parts[2].dropLast(5)), id > 0, parts[2] == "\(id).html" else { return nil }
        return id
    }

    static func audioAllowed(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "cdn.bzzhijia.com"
            && (url.port == 520 || url.port == nil) && url.user == nil && url.password == nil
            && url.pathExtension.lowercased() == "mp3"
    }

    private static func document(_ data: Data) throws -> XMLDocument {
        guard data.count <= 2_000_000, let html = String(data: data, encoding: .utf8) else {
            throw SingingError("伴奏之家页面格式异常。")
        }
        return try XMLDocument(xmlString: html, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever])
    }

    private static func seconds(_ value: String) -> Double? {
        let parts = value.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count == 2, let m = Int(parts[0]), let s = Int(parts[1]),
              (0...15).contains(m), (0...59).contains(s), (10...900).contains(m*60+s) else { return nil }
        return Double(m*60+s)
    }

    static func parseList(_ data: Data, keyword: String) throws -> [LibrarySong] {
        let page = try document(data)
        let rows = try page.nodes(forXPath: "//tbody[@id='res_so']/tr")
        var results = [LibrarySong]()
        for row in rows.prefix(60) {
            let cells = try row.nodes(forXPath: "./td")
            guard cells.count >= 5, let link = try cells[0].nodes(forXPath: ".//a[@title]").first as? XMLElement,
                  let href = link.attribute(forName: "href")?.stringValue, let id = pageID(href),
                  let title = link.attribute(forName: "title")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, title.localizedCaseInsensitiveContains(keyword),
                  let duration = seconds(cells[4].stringValue ?? "") else { continue }
            let style = cells[1].stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            results.append(LibrarySong(id: id, title: title, artist: style.isEmpty ? "伴奏之家" : style,
                                       duration: duration, source: .practice, lyricHint: keyword))
        }
        return results
    }

    struct Player {
        let song: LibrarySong
        let url: URL
    }

    static func parsePlayer(_ data: Data, id: Int) throws -> Player {
        let page = try document(data)
        guard let node = try page.nodes(forXPath: "//div[@id='pitch-player']").first as? XMLElement,
              node.attribute(forName: "data-id")?.stringValue == String(id),
              let name = node.attribute(forName: "data-name")?.stringValue, !name.isEmpty,
              let time = seconds(node.attribute(forName: "data-dur")?.stringValue ?? ""),
              let href = node.attribute(forName: "data-purl")?.stringValue,
              let url = URL(string: href), audioAllowed(url) else {
            throw SingingError("该页面没有可用的公开试听伴奏，请打开原网页检查，或导入已取得的音频。")
        }
        let song = LibrarySong(id: id, title: name, artist: "伴奏之家", duration: time, source: .practice)
        return Player(song: song, url: url)
    }

    private static func html(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        let (data, response) = try await SongLibrary.client.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.url?.host == "www.banzouzhijia.cn", response.mimeType == "text/html" else {
            throw SingingError("暂时无法读取伴奏之家，稍后可以再试。")
        }
        return data
    }

    static func player(id: Int) async throws -> Player {
        let url = URL(string: "\(site)/music/\(id).html")!
        return try parsePlayer(await html(url), id: id)
    }

    static func search(_ keyword: String) async throws -> [LibrarySong] {
        let url = SongLibrary.url(site + "/dance/search", [("key", keyword)])
        return try parseList(await html(url), keyword: keyword)
    }
}

/// 从用户输入提取歌名和可选的歌手。站内歌手名可能使用艺名，排序同时考虑标题和版本。
struct SongQuery: Sendable {
    var text: String
    var terms: [String]
    init(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = LibrarySong.lyricQuery(trimmed)
        let normalized = (clean.isEmpty ? trimmed : clean)
            .replacingOccurrences(of: #"\s*[\+＋《》·]\s*|\s+[-–—]\s+|(?<=[\p{Han}])[-—](?=[\p{Han}])"#,
                                  with: " ", options: .regularExpression)
        terms = normalized.split(whereSeparator: \.isWhitespace).map(String.init)
        text = terms.joined(separator: " ")
    }

    var catalogTerms: [String] {
        if terms.count == 2 && terms.contains(where: { $0.range(of: #"\p{Han}"#,options: .regularExpression) != nil }) {
            return terms[0] == terms[1] ? [terms[0]] : terms
        }
        return [text]
    }

    func rank(_ song: LibrarySong) -> Int {
        let plain = LibrarySong.lyricQuery(song.title).lowercased()
        let fields = (plain + " " + song.artist).lowercased()
        var score = 0
        for term in terms {
            let key = term.lowercased()
            if fields.contains(key) { score += 50 }
            if plain == key { score += 45 }
            else if plain.hasPrefix(key + " ") || plain.hasPrefix(key + "-") || plain.hasSuffix("-" + key) { score += 35 }
            else if plain.contains(key) { score += 10 }
        }
        if plain == text.lowercased() { score += 50 }
        if song.duration < 75 { score -= 30 }
        if song.source == .practice { score -= 4 }
        return score
    }
}
