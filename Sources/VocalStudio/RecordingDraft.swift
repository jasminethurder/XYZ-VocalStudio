import AVFoundation
import VocalCore

/// 每次停录新增一份完整人声。补录只读旧版本，失败时不覆盖它。
struct RecordingDraft: Codable, Sendable {
    var title: String
    var song: LibrarySong?
    var duration: Double
    var semitones = 0
    var versions = 0
    var selected = 0
    var lrc = ""
    var lyricTitle = ""
    var lyricOffset = 0.0
    var position = 0.0
    var backingID: UUID?

    static func read(_ folder: URL) throws -> Self {
        let data = try Data(contentsOf: folder.appendingPathComponent("recording.json"))
        guard data.count < 2_000_000 else { throw SingingError("录音草稿损坏。") }
        let draft = try JSONDecoder().decode(Self.self, from: data)
        guard (1...900).contains(draft.duration), (1...10000).contains(draft.versions),
              (1...draft.versions).contains(draft.selected), abs(Double(draft.semitones)) <= 6,
              (0...draft.duration).contains(draft.position), abs(draft.lyricOffset) <= 120 else {
            throw SingingError("录音草稿信息不完整。")
        }
        return draft
    }

    func write(_ folder: URL) throws {
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent("recording.json"), options: .atomic)
    }

    func backing(_ folder: URL) -> URL { folder.appendingPathComponent(semitones == 0 ? "backing.wav" : "shifted.wav") }
    func take(_ folder: URL) -> URL { folder.appendingPathComponent("take-\(selected).wav") }
}

enum StudioAudio {
    static let rate = 48_000.0

    static func load(_ url: URL) throws -> AudioData {
        let info = try AudioFileIO.info(url)
        guard (1...900.05).contains(info.duration), (8000...192000).contains(info.sampleRate),
              (1...8).contains(info.channels), info.frames <= 110_000_000 / info.channels else {
            throw SingingError("请使用 1 秒到 15 分钟的常规音频文件。")
        }
        let audio = try AudioFileIO.read(url).stereo().resampled(to: rate)
        try ImportProblem.check(audio)
        guard audio.duration <= 900 else { throw SingingError("单次录音最长 15 分钟。") }
        return audio
    }

    /// 输入时间以本次播放起点为零，保留补录区间外的原声。录音过晚时，只提前本次人声。
    static func composite(captured: AudioData, base: [Float]?, duration: Double, origin: Double,
                          range: Range<Double>, advanceMS: Double) throws -> AudioData {
        let voice = captured.resampled(to: rate).mono()
        let count = Int((duration * rate).rounded())
        var result = base ?? [Float](repeating: 0, count: count)
        guard result.count == count, !voice.isEmpty else { throw SingingError("没有录到有效音频，请检查输入设备。") }
        let shift = Int(((origin - advanceMS / 1000) * rate).rounded())
        let first = max(0, shift, Int((range.lowerBound * rate).rounded()))
        let last = min(count, shift + voice.count, Int((range.upperBound * rate).rounded()))
        guard last - first >= Int(rate * 0.08) else { throw SingingError("录音过短，请再唱一次。") }
        let fade = min(Int(rate * 0.012), (last - first) / 2)
        var peak: Float = 0
        for i in first..<last {
            let x = voice[i - shift]
            let sample = x.isFinite ? x : 0
            peak = max(peak, abs(sample))
            let gain = Float(min(fade, i - first, last - i - 1)) / Float(fade)
            result[i] += (sample - result[i]) * gain
        }
        guard peak >= ImportProblem.silentPeak else { throw SingingError("这次没有录到声音。检查麦克风和输入通道后重试，之前的版本还在。") }
        return AudioData(mono: result, sampleRate: rate)
    }

    /// 离线渲染变调伴奏，让录音、试听、混音听到的是同一个文件，时长不变。
    static func transpose(_ url: URL, semitones: Int) throws -> AudioData {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard file.length > 0, file.length <= 900 * Int64(rate), format.channelCount == 2,
              format.sampleRate == rate, (-6...6).contains(semitones) else { throw AudioFileError.empty }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode(), pitch = AVAudioUnitTimePitch()
        engine.attach(player)
        engine.attach(pitch)
        engine.connect(player, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        pitch.pitch = Float(semitones) * 100
        let chunk: AVAudioFrameCount = 4096
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: chunk)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { throw AudioFileError.empty }
        try engine.start()
        defer { engine.stop() }
        player.scheduleFile(file, at: nil)
        player.play()
        let latency = Int((pitch.auAudioUnit.latency * rate).rounded())
        var left = [Float](), right = [Float]()
        let total = Int(file.length) + latency
        left.reserveCapacity(total)
        right.reserveCapacity(total)
        var retries = 0
        while left.count < total {
            try Task.checkCancellation()
            let n = min(Int(chunk), total - left.count)
            let status = try engine.renderOffline(AVAudioFrameCount(n), to: buffer)
            guard status == .success, buffer.frameLength > 0, let channels = buffer.floatChannelData else {
                retries += 1
                guard status != .error, retries < 10 else { throw SingingError("伴奏变调失败，请使用原调。") }
                continue
            }
            retries = 0
            left.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength)))
            right.append(contentsOf: UnsafeBufferPointer(start: channels[1], count: Int(buffer.frameLength)))
        }
        return AudioData(channels: [Array(left.dropFirst(latency)),Array(right.dropFirst(latency))], sampleRate: rate)
    }
}
