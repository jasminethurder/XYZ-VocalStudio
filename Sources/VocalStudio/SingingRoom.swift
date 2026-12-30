import AppKit
import AVFoundation
import Observation
import UniformTypeIdentifiers
import VocalCore

@MainActor @Observable
final class SingingRoom {
    enum Mode { case idle, preview, testing, recording, saving }
    enum Shelf: String, CaseIterable { case online = "在线找歌", library = "本地曲库", favorites = "我的收藏", drafts = "最近录音" }
    let root: URL
    let libraryRoot: URL
    var local: [LocalBacking]
    var backingMode = BackingMode.instrumental
    var searchOriginals = true
    var waveform = [Float]()
    var inputs = StudioDevice.devices(input: true)
    var outputs = StudioDevice.devices(input: false)
    var input: StudioDevice? { inputs.first { options.input == 0 ? $0.isDefault : $0.id == options.input } }
    var output: StudioDevice? { outputs.first { options.output == 0 ? $0.isDefault : $0.id == options.output } }
    func refreshDevices() {
        inputs = StudioDevice.devices(input: true)
        outputs = StudioDevice.devices(input: false)
        if options.channel >= (input?.channels ?? 0) { options.channel = 0 }
    }
    func preferBuiltInMic() {
        guard options.input == 0, options.output == 0, output?.bluetooth == true,
              let mic = inputs.first(where: \.builtIn) else { return }
        options.input = mic.id
        options.output = output?.id ?? 0
        options.channel = 0
    }

    func devicesChanged() {
        refreshDevices()
        if mode == .idle, !requesting { preferBuiltInMic() }
        if (output == nil || (input == nil && mode != .preview)), mode != .idle && mode != .saving {
            if mode == .recording { stopRecording() } else { stopPreview() }
            error = "所选音频设备已断开，播放已停止。请在上方设备栏重新选择。"
        }
    }

    func useMacMic() {
        refreshDevices()
        guard let mic = inputs.first(where: \.builtIn) else { return }
        options.input = mic.id
        options.channel = 0
        if let current = outputs.first(where: \.isDefault) { options.output = current.id }
        options.monitor = false
    }
    var mode = Mode.idle
    var shelf = Shelf.online
    var query = ""
    var searched = false
    var searchedKey = ""
    var resultNote = ""
    var extractionResults = false
    var linkID: Int? { BackingCatalog.pageID(query) }
    var results: [LibrarySong] = []
    var favorites: [LibrarySong]
    var drafts: [(folder: URL, draft: RecordingDraft)] = []
    var draft: RecordingDraft?
    var folder: URL?
    var lyrics = SongLyrics("")
    var lyricQuery = ""
    var choices: [LyricChoice] = []
    var lyricStatus = ""
    var lyricBusy = false
    var options = RecordingOptions()
    var advanceMS = 0.0
    var level: Float = 0
    var peaks = [Float]()
    var countdown = 0
    var status = ""
    var loading = ""
    var downloadPercent: Int?
    @ObservationIgnored private var transferID = UUID()
    var error: String?
    var position = 0.0
    var punch: Range<Double>?
    var review = true
    var volume: Float {
        get { options.gain }
        set { options.gain = newValue; engine?.volume = newValue }
    }
    var duration: Double { draft?.duration ?? 0 }
    var hasTake: Bool { (draft?.versions ?? 0) > 0 }
    var active: Bool { mode == .recording || mode == .saving || requesting }
    var idle: Bool { mode == .idle && !requesting && loading.isEmpty }
    var lyricTime: Double { position + (draft?.lyricOffset ?? 0) }
    var lineIndex: Int { lyrics.index(at: lyricTime) }
    var requesting = false
    @ObservationIgnored private var engine: SingingEngine?
    @ObservationIgnored private var task: Task<Void,Never>?
    @ObservationIgnored private var lyricTask: Task<Void,Never>?
    @ObservationIgnored private var clock: Task<Void,Never>?
    @ObservationIgnored private var permissionTask: Task<Void,Never>?
    @ObservationIgnored private var saving: Task<(RecordingDraft,URL),Error>?
    @ObservationIgnored private var stopRange: Range<Double>?
    @ObservationIgnored private var endTime = 0.0
    @ObservationIgnored private var freshTake = false
    @ObservationIgnored private var replayFrom: Double?
    private static let favoritesKey = "XYZVocalStudio.singing.favorites"

    init(in projects: URL) {
        root = projects.appendingPathComponent("录音草稿", isDirectory: true)
        libraryRoot = projects.appendingPathComponent("本地曲库", isDirectory: true)
        local = LocalBacking.list(in: libraryRoot)
        favorites = (UserDefaults.standard.data(forKey: Self.favoritesKey)
            .flatMap { try? JSONDecoder().decode([LibrarySong].self, from: $0) }) ?? []
        preferBuiltInMic()
        refreshDrafts()
    }

    func refreshDrafts() {
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                                                                 options: [.skipsHiddenFiles])) ?? []
        drafts = files.sorted { a,b in
            let keys: Set<URLResourceKey> = [.contentModificationDateKey]
            return ((try? a.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast)
                > ((try? b.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast)
        }.compactMap { url in
            guard let draft = try? RecordingDraft.read(url) else { return nil }
            return (url, draft)
        }
    }

    func favorite(_ song: LibrarySong) {
        if favorites.contains(where: { $0.key == song.key }) { favorites.removeAll { $0.key == song.key } }
        else { favorites.insert(song, at: 0) }
        UserDefaults.standard.set(try? JSONEncoder().encode(favorites), forKey: Self.favoritesKey)
    }

    func search(extract: Bool = false) {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard idle, !keyword.isEmpty else { return }
        if let id = linkID {
            load(pageID: id)
            return
        }
        guard !keyword.contains("://"), !keyword.lowercased().contains("banzouzhijia.cn") else {
            error = "目前支持伴奏之家曲目页面，请粘贴 https://www.banzouzhijia.cn/music/数字.html 形式的链接。"
            return
        }
        results = []
        searched = false
        resultNote = ""
        work(extract ? "正在查找可提取伴奏的公开歌曲…" : "正在搜索网易云音乐和伴奏之家…") { [weak self] in
            let matches = try await SongLibrary.search(keyword, extract: extract)
            try Task.checkCancellation()
            self?.results = matches.songs
            self?.resultNote = matches.notice
            self?.extractionResults = extract
            self?.searchedKey = SongQuery(keyword).text
            self?.searched = true
        }
    }

    func work(_ label: String, _ action: @escaping @MainActor () async throws -> Void) {
        loading = label
        transferID = UUID()
        task = Task { [weak self] in
            do { try await action() }
            catch { if !Task.isCancelled { self?.error = AppState.describe(error) } }
            if !Task.isCancelled { self?.loading = ""; self?.task = nil }
        }
    }

    func cancel() {
        task?.cancel()
        transferID = UUID()
        downloadPercent = nil
        task = nil
        loading = ""
    }

    func chooseAudio(extract: Bool) {
        if let file = AppState.chooseAudioFile(title: extract ? "选择要提取伴奏的原曲" : "选择伴奏",
                                               message: "选择你有权使用的歌曲文件，音频只在本机处理。") {
            load(file: file, extract: extract)
        }
    }

    func load(file: URL? = nil, extract: Bool = false, song selected: LibrarySong? = nil, preview: Bool = false, pageID: Int? = nil) {
        guard draft == nil, idle else { return }
        let separate = extract || selected?.source == .separate
        let mode = backingMode
        if let selected, separate, let item = existing(selected) {
            openLocal(item, preview: preview)
            return
        }
        let online = selected != nil || pageID != nil
        work(online ? "正在获取歌曲…" : "正在读取音频…") { [weak self] in
            guard let self else { return }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("VocalStudio-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            var installed = false
            defer { if !installed { try? FileManager.default.removeItem(at: tmp) } }
            let player: BackingCatalog.Player?
            if let pageID { player = try await BackingCatalog.player(id: pageID) }
            else { player = nil }
            try Task.checkCancellation()
            let song = selected ?? player?.song
            let remote = tmp.appendingPathComponent("source.mp3")
            let input = online ? remote : (file ?? remote)
            if let song {
                let id = self.transferID
                self.loading = song.source == .practice ? "正在载入带水印的试听版…" : "正在载入音频…"
                self.downloadPercent = 0
                defer { if self.transferID == id { self.downloadPercent = nil } }
                try await SongLibrary.download(song, to: remote, player: player) { [weak self] percent in
                    Task { @MainActor in
                        guard let self, self.transferID == id, let previous = self.downloadPercent, percent > previous else { return }
                        self.downloadPercent = percent
                    }
                }
            }
            try Task.checkCancellation()
            self.loading = "正在准备录音室…"
            var audio = try await AppState.offMainThrowing { try StudioAudio.load(input) }
            if song != nil { try? FileManager.default.removeItem(at: input) }
            try Task.checkCancellation()
            var fingerprint: String?
            if separate {
                if song == nil {
                    fingerprint = await AppState.offMain { [audio] in LocalBacking.fingerprint(audio) }
                    try Task.checkCancellation()
                }
                self.transferID = UUID()
                let transfer = self.transferID
                self.loading = mode == .harmony && !SeparationEngine.karaokeInstalled ?
                    "正在下载和声模型与运行库（约 87 MB）…" : "\(mode.model) 正在提取\(mode.label)"
                self.downloadPercent = 0
                defer { if self.transferID == transfer { self.downloadPercent = nil } }
                guard let rt = await AppState.offMain({ SeparationEngine.locateRuntime() }) else {
                    throw SeparationError.runtimeNotFound
                }
                let progress: @Sendable (Double) -> Void = { [weak self] value in
                    Task { @MainActor in
                        guard let self, transfer == self.transferID, let last = self.downloadPercent else { return }
                        if last == 0 && value > 0 { self.loading = "\(mode.model) 正在提取\(mode.label)" }
                        self.downloadPercent = max(last, min(100, Int(value * 100)))
                    }
                }
                let mix = audio
                switch mode {
                case .instrumental:
                    audio = try await SeparationEngine.separate(audio, runtime: rt, quality: .best, progress: progress).backing
                case .harmony:
                    audio = try await SeparationEngine.karaoke(audio, runtime: rt, progress: progress)
                }
                try Task.checkCancellation()
                self.transferID = UUID()
                self.downloadPercent = nil
                self.loading = "正在分析参考人声的音高和节奏…"
                let name = song.map { $0.title + " · " + $0.artist } ?? AppState.projectName(from: input)
                _ = try await AppState.offMainThrowing { [audio] in
                    try TimingReference.write(mix: mix, backing: audio, title: name, folder: tmp)
                }
                try Task.checkCancellation()
                self.loading = "正在保存到本地曲库…"
            }
            try Task.checkCancellation()
            let title = song?.title ?? AppState.projectName(from: input)
            var draft = RecordingDraft(title: title, song: song, duration: audio.duration)
            let backing = draft.backing(tmp)
            let waveform = try await AppState.offMainThrowing { [audio] in
                try ImportProblem.check(audio)
                try AudioFileIO.writeWAV(audio, to: backing, bitDepth: .float32)
                return LocalBacking.waveform(audio)
            }
            try Task.checkCancellation()
            if let file {
                let lrc = file.deletingPathExtension().appendingPathExtension("lrc")
                if let value = try? SongLyrics.read(lrc) { draft.lrc = value; draft.lyricTitle = lrc.lastPathComponent }
            }
            if separate {
                let item = LocalBacking(id: UUID(), created: Date(), mode: mode, title: title, song: song,
                                        duration: audio.duration, waveform: waveform, lrc: draft.lrc,
                                        lyricTitle: draft.lyricTitle, offset: 0, sourceID: fingerprint)
                try item.save(from: backing, in: self.libraryRoot)
                try? FileManager.default.removeItem(at: tmp.appendingPathComponent(TimingReference.audioName))
                self.local.insert(item, at: 0)
                draft.backingID = item.id
            }
            installed = true
            self.install(draft, folder: tmp)
            self.waveform = waveform
            if separate { self.status = "已保存到本地曲库 · \(mode.label)" }
            // 本机文件名不自动发往网络。曲库点歌才自动查询。
            if let song {
                if song.source == .practice {
                    self.lyricQuery = song.lookupTitle
                } else if self.shelf == .online, !self.searchedKey.isEmpty,
                   self.searchedKey.localizedCaseInsensitiveContains(self.lyricQuery) {
                    self.lyricQuery = LibrarySong.lyricQuery(self.searchedKey)
                }
                self.findLyrics(preferEmbedded: true)
            }
            if preview { self.play() }
        }
    }

    func install(_ item: RecordingDraft, folder: URL) {
        draft = item
        self.folder = folder
        refreshDevices()
        preferBuiltInMic()
        waveform = currentBacking?.waveform ?? []
        position = item.position
        replayFrom = nil
        lyrics = SongLyrics(item.lrc)
        lyricQuery = item.song?.lookupTitle ?? LibrarySong.lyricQuery(item.title)
        lyricStatus = ""
        review = true
        peaks = []
        status = ""
    }

    func restore(_ folder: URL) {
        do {
            let item = try RecordingDraft.read(folder)
            let b = try AudioFileIO.info(item.backing(folder))
            let t = try AudioFileIO.info(item.take(folder))
            guard b.sampleRate == StudioAudio.rate, t.sampleRate == b.sampleRate, t.frames == b.frames,
                  abs(b.duration - item.duration) < 0.001 else { throw SingingError("草稿里的伴奏和人声不匹配。") }
            install(item, folder: folder)
        } catch { self.error = AppState.describe(error) }
    }

    func shift(_ semitones: Int) {
        guard idle, !hasTake, let folder, let draft, semitones != draft.semitones else { return }
        if semitones == 0 { self.draft?.semitones = 0; return }
        work("正在生成变调伴奏…") { [weak self] in
            let url = folder.appendingPathComponent("backing.wav")
            let track = try await Task.detached { try StudioAudio.transpose(url, semitones: semitones) }.value
            try Task.checkCancellation()
            let temp = folder.appendingPathComponent("\(UUID()).wav")
            defer { try? FileManager.default.removeItem(at: temp) }
            try await AppState.offMainThrowing { try AudioFileIO.writeWAV(track, to: temp, bitDepth: .float32) }
            try Task.checkCancellation()
            let target = folder.appendingPathComponent("shifted.wav")
            if FileManager.default.fileExists(atPath: target.path) {
                _ = try FileManager.default.replaceItemAt(target, withItemAt: temp)
            } else { try FileManager.default.moveItem(at: temp, to: target) }
            self?.draft?.semitones = semitones
        }
    }

    func findLyrics(preferEmbedded: Bool = false) {
        let key = lyricQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty || preferEmbedded else { return }
        lyricTask?.cancel()
        lyricBusy = true
        lyricStatus = "正在匹配歌词…"
        choices.removeAll { !$0.id.hasPrefix("song-") }
        let song = draft?.song
        let length = duration
        lyricTask = Task { [weak self] in
            do {
                let results: [LyricChoice]
                if preferEmbedded, let song, let embedded = try? await SongLibrary.embeddedLyrics(song) {
                    results = [embedded]
                } else {
                    try Task.checkCancellation()
                    results = key.isEmpty ? [] : try await SongLibrary.lyrics(key, duration: length)
                }
                guard !Task.isCancelled, let self else { return }
                self.choices.append(contentsOf: results)
                if let first = results.first, self.mode != .saving && (preferEmbedded || !self.active) {
                    self.use(first)
                }
                else { self.lyricStatus = results.isEmpty ? "没有同步歌词，试试加上歌手名或导入 LRC。" : "录完可选择歌词版本。" }
            } catch {
                if !Task.isCancelled { self?.lyricStatus = "歌词服务暂不可用，可重试或导入 LRC。" }
            }
            if !Task.isCancelled { self?.lyricBusy = false }
        }
    }

    func use(_ choice: LyricChoice) {
        let parsed = SongLyrics(choice.lrc)
        guard !parsed.lines.isEmpty else { lyricStatus = "没有可用的时间轴，请换一个版本。"; return }
        lyrics = parsed
        draft?.lrc = choice.lrc
        draft?.lyricTitle = choice.label
        draft?.lyricOffset = 0
        saveLyrics()
        punch = nil
        lyricStatus = abs(choice.duration - duration) > 3
            ? "时长相差 \(Int(abs(choice.duration-duration).rounded())) 秒，请核对版本。" : ""
    }

    func importLyrics(_ file: URL? = nil) {
        var url = file
        if url == nil {
            let panel = NSOpenPanel()
            panel.title = "选择带时间轴的 LRC 歌词"
            panel.allowedContentTypes = [UTType(filenameExtension: "lrc") ?? .data, .plainText]
            if panel.runModal() == .OK { url = panel.url }
        }
        guard let url else { return }
        do {
            let lrc = try SongLyrics.read(url)
            lyricTask?.cancel()
            lyricBusy = false
            use(LyricChoice(id: "local", label: url.lastPathComponent, duration: duration, lrc: lrc))
        } catch { self.error = AppState.describe(error) }
    }

    func seek(_ seconds: Double) {
        guard !active else { return }
        if mode == .testing { stopPreview() }
        let playing = mode == .preview
        if playing { stopPreview() }
        punch = nil
        replayFrom = nil
        position = max(0, min(seconds, duration))
        if playing, position < duration { play() }
    }

    func selectLine(_ i: Int, repair: Bool) {
        guard !active, lyrics.lines.indices.contains(i) else { return }
        let offset = draft?.lyricOffset ?? 0
        let start = max(0, lyrics.lines[i].time - offset)
        let end = i + 1 < lyrics.lines.count ? min(duration,lyrics.lines[i+1].time-offset) : duration
        guard end > start else { return }
        if repair {
            guard hasTake else { return }
            stopPreview()
            replayFrom = nil
            punch = start..<end
            position = start
        } else { seek(start) }
    }

    func play() {
        if mode == .preview || mode == .testing { stopPreview(); return }
        guard mode == .idle, !requesting else { return }
        if let replayFrom, review { position = replayFrom }
        if punch != nil { punch = nil }
        replayFrom = nil
        if duration - position < 0.08 { position = 0 }
        start(recording: false, from: position, to: duration)
    }

    func record(restart: Bool = false, test: Bool = false) {
        if mode == .testing { stopPreview(); if test { return } }
        if mode == .preview { stopPreview() }
        guard idle, draft != nil else { return }
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            error = "请从构建好的 XYZ VocalStudio.app 打开录音室，以便申请麦克风权限。"
            return
        }
        requesting = true
        permissionTask = Task { [weak self] in
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard let self, !Task.isCancelled else { return }
            self.requesting = false
            guard allowed else {
                self.error = "请前往系统设置 › 隐私与安全性 › 麦克风，允许 XYZ VocalStudio 使用麦克风。"
                return
            }
            if test {
                let first = self.duration - self.position >= 1 ? self.position : 0
                self.start(recording: false, from: first, to: min(first + 8, self.duration), testing: true)
                return
            }
            self.saveLyrics()
            if restart || self.duration - self.position < 0.08 { self.position = 0; self.punch = nil }
            self.freshTake = self.punch == nil && self.position == 0
            self.replayFrom = nil
            let start = self.punch.map { max(0,$0.lowerBound - 3) } ?? self.position
            self.start(recording: true, from: start, to: self.punch?.upperBound ?? self.duration)
        }
    }

    private func start(recording: Bool, from start: Double, to end: Double, testing: Bool = false) {
        guard let draft, let folder else { return }
        refreshDevices()
        let audio = SingingEngine()
        do {
            try audio.start(backing: draft.backing(folder), take: !testing && hasTake && review ? draft.take(folder) : nil,
                            from: start, to: end, recording: recording, options: options, testing: testing)
        } catch {
            audio.stop()
            self.error = "启动音频失败，\(AppState.describe(error))"
            return
        }
        if !testing { position = start }
        peaks = []
        endTime = end
        engine = audio
        status = ""
        mode = testing ? .testing : recording ? .recording : .preview
        countdown = recording ? 3 : 0
        clock = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    private func tick() {
        guard let engine else { return }
        let elapsed = engine.elapsed
        let playhead = min(endTime, engine.origin + max(0, elapsed))
        if mode != .testing { position = playhead }
        if mode == .recording || mode == .testing {
            countdown = max(0, Int(ceil(-elapsed)))
            level = max(engine.peak, level * 0.78)
            peaks.append(level)
            if peaks.count > 120 { peaks.removeFirst() }
        }
        if !engine.running || playhead >= endTime {
            let stopped = !engine.running
            if mode == .recording { stopRecording() } else { stopPreview() }
            if stopped { error = "音频设备发生变化，已停止。请检查设备后继续。" }
        }
    }

    func stopPreview() {
        guard mode == .preview || mode == .testing else { return }
        if mode == .testing {
            status = peaks.contains(where: { $0 > 0.0001 }) ? "试音完成 · 检测到麦克风信号" : "未检测到声音，请检查输入设备"
            level = 0
        }
        clock?.cancel()
        engine?.stop()
        engine = nil
        mode = .idle
    }

    func stopRecording(mix: (() -> Void)? = nil) {
        guard mode == .recording, let engine else { return }
        clock?.cancel()
        let first = punch?.lowerBound ?? engine.origin
        level = 0
        countdown = 0
        guard position - first >= 0.08 else {
            engine.stop()
            self.engine = nil
            mode = .idle
            if let punch { position = punch.lowerBound }
            return
        }
        mode = .saving
        stopRange = first..<position
        engine.stopPlayback()
        // 让独立输入交付最后一块，按停止位置截断；尾部不会多录进成品。
        clock = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, !Task.isCancelled else { return }
            do {
                let saved = try self.beginSave()
                self.saving = saved
                let (item, dir) = try await saved.value
                self.draft = item
                self.folder = dir
                self.review = true
                self.replayFrom = max(0, first - 1.5)
                self.status = "已保存第 \(item.versions) 版"
                self.punch = nil
                self.mode = .idle
                self.saving = nil
                mix?()
            } catch {
                self.position = first
                self.saving = nil
                self.mode = .idle
                self.error = AppState.describe(error)
            }
        }
    }

    private func beginSave() throws -> Task<(RecordingDraft, URL),Error> {
        guard let engine, let draft, let folder, let range = stopRange,
              let captured = engine.stop() else { throw AudioFileError.empty }
        self.engine = nil
        let origin = engine.origin, adjustment = advanceMS, root = root, fresh = freshTake
        return Task.detached(priority: .userInitiated) {
            try Self.save(captured: captured, origin: origin, range: range, advanceMS: adjustment,
                          draft: draft, folder: folder, root: root, fresh: fresh)
        }
    }

    nonisolated static func save(captured: AudioData, origin: Double, range: Range<Double>, advanceMS: Double,
                                 draft: RecordingDraft, folder: URL, root: URL, fresh: Bool = false) throws -> (RecordingDraft, URL) {
        let fm = FileManager.default
        var item = draft
        let prior = item.versions > 0 && !fresh && (range.lowerBound > 0 || range.upperBound < item.duration)
        let base = prior ? try AudioFileIO.read(item.take(folder)).mono() : nil
        let audio = try StudioAudio.composite(captured: captured, base: base, duration: item.duration, origin: origin,
                                              range: range, advanceMS: advanceMS)
        guard item.versions < 10000 else { throw SingingError("这个草稿的版本过多，请新建录音。") }
        item.versions += 1
        item.selected = item.versions
        item.position = range.upperBound
        guard !fm.fileExists(atPath: item.take(folder).path) else {
            throw SingingError("草稿中已有同名录音。请重新打开草稿，避免覆盖已有版本。")
        }
        try AudioFileIO.writeWAV(audio, to: item.take(folder), bitDepth: .float32)
        try item.write(folder)
        if draft.versions == 0 {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.moveItem(at: folder, to: dir)
            return (item,dir)
        }
        return (item,folder)
    }

    func discardUnrecordedCopy() {
        guard !hasTake, let folder, folder.lastPathComponent.hasPrefix("VocalStudio-"),
              folder.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL else { return }
        lyricTask?.cancel()
        lyricBusy = false
        choices = []
        try? FileManager.default.removeItem(at: folder)
    }

    func leave() {
        guard !active else { return }
        stopPreview()
        cancel()
        lyricTask?.cancel()
        lyricBusy = false
        saveLyrics()
        if let folder, var draft {
            if hasTake {
                draft.position = position
                do { try draft.write(folder) } catch { self.error = AppState.describe(error); return }
            } else { discardUnrecordedCopy() }
        }
        draft = nil
        folder = nil
        punch = nil
        choices = []
        refreshDrafts()
    }

    func shutdown() {
        permissionTask?.cancel()
        requesting = false
        if mode == .recording { stopRecording() }
        if mode == .saving {
            clock?.cancel()
            // 退出时同步落盘，不能依赖随后还会执行的主线程回调。
            if saving == nil { saving = try? beginSave() }
            if let saving {
                let done = DispatchSemaphore(value: 0)
                Task.detached { _ = await saving.result; done.signal() }
                done.wait()
            }
        } else { leave() }
        lyricTask?.cancel()
        cancel()
    }
}
