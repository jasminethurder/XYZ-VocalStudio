import Foundation

/// LRC、增强 LRC。时间始终指向伴奏原始时间轴，视图只读播放头位置。
struct SongLyrics: Equatable, Sendable {
    struct Word: Equatable, Sendable {
        let time: Double
        let text: String
    }
    struct Line: Equatable, Sendable, Identifiable {
        var id: Double { time }
        let time: Double
        let text: String
        let words: [Word]
    }
    let lines: [Line]
    private static let stamp = try! NSRegularExpression(pattern: #"\[(\d{1,4}):([0-5]?\d(?:[.:]\d{1,3})?)\]"#)
    private static let word = try! NSRegularExpression(pattern: #"<(\d{1,4}):([0-5]?\d(?:[.:]\d{1,3})?)>"#)
    private static let offset = try! NSRegularExpression(pattern: #"(?i)\[offset:\s*([+-]?\d{1,7})\]"#)

    init(_ source: String) {
        let text = source as NSString
        let offset = Self.offset.firstMatch(in: source, range: NSRange(location: 0, length: text.length))
            .flatMap { Double(text.substring(with: $0.range(at: 1))) } ?? 0
        var result = [Double: Line]()
        for row in source.split(whereSeparator: \.isNewline) where row.utf8.count < 8192 {
            let raw = String(row) as NSString
            let stamps = Self.stamp.matches(in: raw as String, range: NSRange(location: 0, length: raw.length))
            guard let last = stamps.last, stamps.count < 64 else { continue }
            func seconds(_ match: NSTextCheckingResult) -> Double {
                let m = Double(raw.substring(with: match.range(at: 1))) ?? 0
                let s = Double(raw.substring(with: match.range(at: 2)).replacingOccurrences(of: ":", with: ".")) ?? 0
                return m * 60 + s - offset / 1000
            }
            let start = NSMaxRange(last.range)
            let body = NSRange(location: start, length: raw.length - start)
            let markers = Self.word.matches(in: raw as String, range: body)
            let plain = Self.word.stringByReplacingMatches(in: raw.substring(with: body),
                range: NSRange(location: 0, length: body.length), withTemplate: "").trimmingCharacters(in: .whitespaces)
            guard !plain.isEmpty else { continue }
            var words = [Word]()
            for (i, match) in markers.enumerated() {
                let lo = NSMaxRange(match.range)
                let hi = i + 1 < markers.count ? markers[i+1].range.location : raw.length
                if hi > lo { words.append(Word(time: seconds(match), text: raw.substring(with: NSRange(location: lo, length: hi-lo)))) }
            }
            if words.map(\.text).joined().trimmingCharacters(in: .whitespaces) != plain { words = [] }
            for stamp in stamps {
                let time = seconds(stamp)
                guard result[time] == nil, result.count < 5000 else { continue }
                result[time] = Line(time: time, text: plain, words: stamps.count == 1 ? words : [])
            }
        }
        lines = result.values.sorted { $0.time < $1.time }
    }

    /// 前奏返回 -1。向前、向后跳转都重新定位，不累积计时误差。
    func index(at time: Double) -> Int {
        var a = 0, b = lines.count
        while a < b {
            let m = (a + b) / 2
            if lines[m].time <= time { a = m + 1 } else { b = m }
        }
        return a - 1
    }

    func countdown(at time: Double) -> Int? {
        let i = index(at: time)
        guard i + 1 < lines.count else { return nil }
        let next = lines[i + 1].time
        guard (i < 0 || next - lines[i].time >= 9), next - time <= 5 else { return nil }
        return Int(ceil(next - time))
    }

    static func read(_ url: URL) throws -> String {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= 1_048_576 else { throw SingingError("歌词文件超过 1 MB。") }
        let data = try Data(contentsOf: url)
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let encodings: [String.Encoding] = data.starts(with: [255,254]) || data.starts(with: [254,255])
            ? [.utf16] : [.utf8, gb]
        for encoding in encodings {
            if let s = String(data: data, encoding: encoding), !SongLyrics(s).lines.isEmpty { return s }
        }
        throw SingingError("没有读到时间标记。请使用带 [分:秒] 的 LRC 歌词。")
    }
}

struct SingingError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
