import Foundation
import VocalCore
import Accelerate
import CryptoKit

enum BackingMode: String, Codable, CaseIterable, Sendable {
    case instrumental, harmony
    var label: String { self == .harmony ? "保留和声" : "纯伴奏" }
    var model: String { self == .harmony ? "UVR KARA 2" : "Demucs" }
    var symbol: String { self == .harmony ? "person.2.wave.2.fill" : "pianokeys" }
}

/// 曲库是不可变的原调音频，每次开唱都使用独立副本。草稿可单独移动、变调、删除。
struct LocalBacking: Codable, Identifiable, Sendable {
    let id: UUID
    let created: Date
    let mode: BackingMode
    let title: String
    let song: LibrarySong?
    let duration: Double
    let waveform: [Float]
    var lrc: String
    var lyricTitle: String
    var offset: Double
    var sourceID: String?

    static func fingerprint(_ audio: AudioData) -> String {
        var hash = SHA256()
        for samples in audio.channels {
            samples.withUnsafeBytes { hash.update(bufferPointer: $0) }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    var draft: RecordingDraft {
        var d = RecordingDraft(title: title, song: song, duration: duration)
        d.lrc = lrc
        d.lyricTitle = lyricTitle
        d.lyricOffset = offset
        d.backingID = id
        return d
    }

    func directory(in root: URL) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func file(in root: URL) -> URL { directory(in: root).appendingPathComponent("backing.wav") }

    static func waveform(_ audio: AudioData) -> [Float] {
        let bins = 640
        guard let left = audio.channels.first, left.count >= bins else { return [] }
        var values = [Float](repeating: 0, count: bins)
        for channel in audio.channels {
            channel.withUnsafeBufferPointer { data in
                for i in 0..<bins {
                    let start = i * data.count / bins, end = (i + 1) * data.count / bins
                    var rms: Float = 0
                    vDSP_rmsqv(data.baseAddress! + start, 1, &rms, vDSP_Length(end - start))
                    values[i] = max(values[i], rms)
                }
            }
        }
        let peak = max(values.max() ?? 0, 0.000001)
        return values.map { sqrt($0 / peak) }
    }

    static func list(in root: URL) -> [Self] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                                    options: [.skipsHiddenFiles])) ?? []
        return folders.compactMap { folder -> Self? in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("info.json")), data.count <= 2_000_000,
                  let item = try? JSONDecoder().decode(Self.self, from: data),
                  item.id.uuidString == folder.lastPathComponent, (1...900).contains(item.duration),
                  abs(item.offset) <= 120, item.waveform.count <= 640,
                  FileManager.default.fileExists(atPath: item.file(in: root).path) else { return nil }
            return item
        }.sorted { $0.created > $1.created }
    }

    func writeMetadata(in directory: URL) throws {
        try JSONEncoder().encode(self).write(to: directory.appendingPathComponent("info.json"), options: .atomic)
    }

    func save(from source: URL, in root: URL) throws {
        let fm = FileManager.default
        let stage = root.appendingPathComponent(".\(UUID())", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        try fm.copyItem(at: source, to: stage.appendingPathComponent("backing.wav"))
        for filename in [TimingReference.metadata, TimingReference.audioName] {
            let file = source.deletingLastPathComponent().appendingPathComponent(filename)
            if fm.fileExists(atPath: file.path) {
                try fm.copyItem(at: file, to: stage.appendingPathComponent(filename))
            }
        }
        try writeMetadata(in: stage)
        try Task.checkCancellation()
        try fm.moveItem(at: stage, to: directory(in: root))
    }
}

extension SingingRoom {
    var currentBacking: LocalBacking? { local.first { $0.id == draft?.backingID } }

    func existing(_ song: LibrarySong) -> LocalBacking? {
        local.first { $0.song?.key == song.key && $0.mode == backingMode }
    }

    var alternate: LocalBacking? {
        guard !hasTake, let current = currentBacking, draft?.semitones == 0 else { return nil }
        return local.first { other in
            guard other.mode != current.mode, abs(other.duration - current.duration) < 0.001 else { return false }
            if let song = current.song { return other.song?.key == song.key }
            return current.sourceID != nil && current.sourceID == other.sourceID
        }
    }

    func switchBacking() {
        guard let other = alternate, idle || mode == .preview else { return }
        let resume = mode == .preview
        stopPreview()
        saveLyrics()
        readLocal(other, preview: resume, resumeAt: position)
    }

    func openLocal(_ item: LocalBacking, preview: Bool = false) {
        guard idle, draft == nil else { return }
        readLocal(item, preview: preview, resumeAt: nil)
    }

    private func readLocal(_ item: LocalBacking, preview: Bool, resumeAt: Double?) {
        let source = item.file(in: libraryRoot)
        work("正在打开本地伴奏…") { [weak self] in
            guard let self else { return }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("VocalStudio-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            do {
                let draft = item.draft
                try await AppState.offMainThrowing {
                    let info = try AudioFileIO.info(source)
                    guard info.channels == 2, info.sampleRate == StudioAudio.rate, abs(info.duration - item.duration) < 0.001 else {
                        throw SingingError("本地伴奏文件已变更，请重新提取。")
                    }
                    try FileManager.default.copyItem(at: source, to: draft.backing(tmp))
                    let metadata = source.deletingLastPathComponent().appendingPathComponent(TimingReference.metadata)
                    if FileManager.default.fileExists(atPath: metadata.path) {
                        try FileManager.default.copyItem(at: metadata, to: tmp.appendingPathComponent(TimingReference.metadata))
                    }
                }
                try Task.checkCancellation()
                if resumeAt != nil { self.discardUnrecordedCopy() }
                self.install(draft, folder: tmp)
                self.position = resumeAt ?? 0
                if draft.lrc.isEmpty, item.song != nil { self.findLyrics(preferEmbedded: true) }
                if preview { self.play() }
            } catch {
                try? FileManager.default.removeItem(at: tmp)
                throw error
            }
        }
    }

    func saveLyrics() {
        guard let draft, !hasTake, let i = local.firstIndex(where: { $0.id == draft.backingID }) else { return }
        var item = local[i]
        guard item.offset != draft.lyricOffset || item.lrc != draft.lrc || item.lyricTitle != draft.lyricTitle else { return }
        item.lrc = draft.lrc
        item.lyricTitle = draft.lyricTitle
        item.offset = draft.lyricOffset
        do {
            try item.writeMetadata(in: item.directory(in: libraryRoot))
            local[i] = item
        } catch { self.error = "歌词更新失败，已保留伴奏。\(error.localizedDescription)" }
    }

    func removeLocal(_ item: LocalBacking) {
        guard idle, draft == nil else { return }
        do {
            try FileManager.default.trashItem(at: item.directory(in: libraryRoot), resultingItemURL: nil)
            local.removeAll { $0.id == item.id }
        } catch { self.error = error.localizedDescription }
    }
}
