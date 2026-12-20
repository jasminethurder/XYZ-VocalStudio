import Foundation
import AVFoundation
import VocalDSP

// 【C 负责】音频读写（AVFoundation）。读取：wav/aiff/caf/m4a/mp3/flac 等 AVAudioFile 支持的格式，统一为浮点。
// 写入：WAV 16 位（TPDF 抖动）/24 位/32 位浮点；M4A（AAC，可选码率；编码后解码回来检查真峰值，过冲就降一点音量重编码，P1）。
//
// 读取用 AVAudioFile 的 processingFormat（32 位浮点、非交错），分块读入；m4a/mp3 的编码器前置延迟
// （priming）由 AVAudioFile 根据文件里的信息自动去掉，读出来的长度就是原始长度。
// 写入一律先写到同目录下的临时文件，成功后再移动覆盖目标文件，避免写到一半留下坏文件。

public enum WAVBitDepth: Int, Codable, CaseIterable, Sendable {
    case int16 = 16, int24 = 24, float32 = 32
}

public enum AudioFileError: LocalizedError {
    case cannotOpen(String)
    case cannotWrite(String)
    case empty
    public var errorDescription: String? {
        switch self {
        case .cannotOpen(let s): return "无法打开音频文件：\(s)"
        case .cannotWrite(let s): return "无法写入音频文件：\(s)"
        case .empty: return "音频文件是空的"
        }
    }
}

public enum AudioFileIO {
    public static let readableExtensions = ["wav", "wave", "aif", "aiff", "caf", "m4a", "mp4", "aac", "mp3", "flac", "mov"]

    /// 分块读写的块大小（帧）
    static let chunkFrames: AVAudioFrameCount = 1 << 16

    // MARK: - 读取

    public static func read(_ url: URL) throws -> AudioData {
        // 文件不在时 AVAudioFile 报的是笼统的 'wht?'，先自己查一下，给出准确的说明
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw AudioFileError.cannotOpen("\(url.lastPathComponent)（找不到这个文件，可能被移动或删除了）")
        }
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw AudioFileError.cannotOpen("\(url.lastPathComponent)（\(describe(error))）")
        }
        let format = file.processingFormat
        let channelCount = Int(format.channelCount)
        let sampleRate = format.sampleRate
        guard channelCount > 0, sampleRate > 0 else {
            throw AudioFileError.cannotOpen("\(url.lastPathComponent)（格式不支持）")
        }
        let expected = max(0, Int(file.length))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            throw AudioFileError.cannotOpen("\(url.lastPathComponent)（内存不足）")
        }

        var channels = [[Float]](repeating: [Float](repeating: 0, count: expected), count: channelCount)
        var written = 0
        while true {
            buffer.frameLength = 0
            do {
                try file.read(into: buffer, frameCount: chunkFrames)
            } catch {
                // 读到结尾时某些格式会抛错；已经读到内容就当正常结束
                if written > 0 { break }
                throw AudioFileError.cannotOpen("\(url.lastPathComponent)（\(describe(error))）")
            }
            let n = Int(buffer.frameLength)
            if n == 0 { break }
            guard let src = buffer.floatChannelData else {
                throw AudioFileError.cannotOpen("\(url.lastPathComponent)（无法解码）")
            }
            for c in 0..<channelCount {
                let p = src[c]
                if written + n <= channels[c].count {
                    channels[c].withUnsafeMutableBufferPointer { dst in
                        (dst.baseAddress! + written).update(from: p, count: n)
                    }
                } else {
                    // 实际长度比文件头声明的长：先填满已分配部分，剩余追加
                    let fit = max(0, channels[c].count - written)
                    if fit > 0 {
                        channels[c].withUnsafeMutableBufferPointer { dst in
                            (dst.baseAddress! + written).update(from: p, count: fit)
                        }
                    }
                    channels[c].append(contentsOf: UnsafeBufferPointer(start: p + fit, count: n - fit))
                }
            }
            written += n
        }
        if written < expected {
            for c in 0..<channelCount { channels[c].removeLast(expected - written) }
        }
        guard written > 0 else { throw AudioFileError.empty }
        // 防御：个别损坏文件可能解出 NaN/Inf
        for c in 0..<channelCount { sanitize(&channels[c]) }
        return AudioData(channels: channels, sampleRate: sampleRate)
    }

    /// 只读文件信息（不解码全部数据）：时长（秒）、采样率、声道数、帧数
    public static func info(_ url: URL) throws -> (duration: Double, sampleRate: Double, channels: Int, frames: Int) {
        do {
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            let sr = file.processingFormat.sampleRate
            let frames = Int(file.length)
            return (sr > 0 ? Double(frames) / sr : 0, sr, Int(file.processingFormat.channelCount), frames)
        } catch {
            throw AudioFileError.cannotOpen("\(url.lastPathComponent)（\(describe(error))）")
        }
    }

    // MARK: - 写 WAV

    public static func writeWAV(_ audio: AudioData, to url: URL, bitDepth: WAVBitDepth = .int24) throws {
        try validate(audio, url: url)
        try writeAtomically(to: url, tempExtension: "wav") { tmp in
            switch bitDepth {
            case .int16:
                try writeWAV16(audio, to: tmp)
            case .int24, .float32:
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: audio.sampleRate,
                    AVNumberOfChannelsKey: audio.channelCount,
                    AVLinearPCMBitDepthKey: bitDepth.rawValue,
                    AVLinearPCMIsFloatKey: bitDepth == .float32,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
                try writeFloat(audio, to: tmp, settings: settings, clip: bitDepth != .float32)
            }
        }
    }

    // MARK: - 写 M4A（AAC）

    public static func writeM4A(_ audio: AudioData, to url: URL, bitRate: Int = 256_000) throws {
        try writeM4A(audio, to: url, bitRate: bitRate, truePeakLimitDb: nil)
    }

    /// AAC 编码会让波形“过冲”：解码回来的真峰值常常比编码前高 0.1–0.5 dB（KTV 预设实测 −1.42 dBTP，超过 −1.5 的上限）。
    /// 所以写完以后把文件解码回来测真峰值，超过上限就按超出量（再多留 0.05 dB）整体降低音量重新编码，最多 3 次（P1）。
    /// truePeakLimitDb：解码后真峰值的上限（dBTP）；nil = 不超过编码前 PCM 的真峰值
    /// （导出的 PCM 已经由母带限幅器压在上限以下，所以 M4A 也就不会超过上限）。只在超出时才降，降的量就是超出量。
    public static func writeM4A(_ audio: AudioData, to url: URL, bitRate: Int = 256_000, truePeakLimitDb: Double?) throws {
        try validate(audio, url: url)
        // AAC 只处理 1–2 声道；多声道取前两个
        var src = audio.channelCount > 2 ? audio.stereo() : audio
        // AAC 编码器支持的采样率；不支持的（如 88.2k/96k/192k）转到 48k
        let aacRates: [Double] = [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000]
        if !aacRates.contains(src.sampleRate) {
            let target: Double = src.sampleRate > 48000 ? 48000 : (aacRates.first { $0 >= src.sampleRate } ?? 48000)
            src = AudioData(channels: src.channels.map { Resampler.resample($0, from: audio.sampleRate, to: target) }, sampleRate: target)
        }
        let channels = src.channelCount
        // 码率上限：AAC-LC 每声道约 256 kbps 以内比较稳妥；先试请求的码率，失败再逐级降低
        var candidates = [bitRate]
        // 低采样率（例如 8/16 kHz）时 AAC 能用的码率上限很低，一直降到 16 kbps 也要能写出来
        for r in [320_000, 256_000, 192_000, 160_000, 128_000, 96_000, 64_000, 48_000, 32_000, 24_000, 16_000] where r < bitRate {
            candidates.append(r)
        }
        let source = src
        // 解码后真峰值的上限：给定的上限，或者编码前的真峰值（几乎无声时不检查）
        let sourcePeak = LoudnessMeter.truePeakDb(source.channels, sampleRate: source.sampleRate)
        let limit: Double? = truePeakLimitDb.flatMap { $0.isFinite ? $0 : nil } ?? (sourcePeak > -60 ? sourcePeak : nil)
        try writeAtomically(to: url, tempExtension: "m4a") { tmp in
            var workingRates = candidates
            func encode(_ data: AudioData) throws {
                var lastError: Error?
                for (i, rate) in workingRates.enumerated() {
                    let settings: [String: Any] = [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: data.sampleRate,
                        AVNumberOfChannelsKey: channels,
                        AVEncoderBitRateKey: rate,
                        AVEncoderAudioQualityKey: AVAudioQuality.max.rawValue,
                    ]
                    do {
                        try? FileManager.default.removeItem(at: tmp)
                        try writeFloat(data, to: tmp, settings: settings, clip: false)
                        // 重新编码时直接用这次成功的码率
                        workingRates = Array(workingRates[i...])
                        return
                    } catch {
                        lastError = error
                    }
                }
                throw lastError ?? AudioFileError.cannotWrite(url.path)
            }
            try encode(source)
            guard let limit else { return }
            var gainDb = 0.0
            for attempt in 0...3 {
                // 解码回来测真峰值；读不回来（极少见）就保留这次的结果
                guard let decoded = try? read(tmp) else { return }
                let peak = LoudnessMeter.truePeakDb(decoded.channels, sampleRate: decoded.sampleRate)
                guard peak.isFinite, peak > limit, attempt < 3 else { return }
                gainDb += (limit - peak) - 0.05
                let g = Float(dbToGain(gainDb))
                let scaled = AudioData(channels: source.channels.map { ch in ch.map { $0 * g } }, sampleRate: source.sampleRate)
                try encode(scaled)
            }
        }
    }

    // MARK: - 内部实现

    private static func validate(_ audio: AudioData, url: URL) throws {
        guard audio.channelCount > 0 else { throw AudioFileError.empty }
        guard audio.sampleRate > 0, audio.sampleRate.isFinite else {
            throw AudioFileError.cannotWrite("\(url.lastPathComponent)（采样率无效）")
        }
        let n = audio.frameCount
        guard audio.channels.allSatisfy({ $0.count == n }) else {
            throw AudioFileError.cannotWrite("\(url.lastPathComponent)（各声道长度不一致）")
        }
    }

    /// 先写同目录下的临时文件，再移动覆盖目标
    private static func writeAtomically(to url: URL, tempExtension: String, _ body: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw AudioFileError.cannotWrite("\(dir.path)（无法创建文件夹：\(describe(error))）")
        }
        let tmp = dir.appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent).\(UUID().uuidString.prefix(8)).tmp.\(tempExtension)")
        defer { try? fm.removeItem(at: tmp) }
        do {
            try body(tmp)
        } catch let e as AudioFileError {
            throw e
        } catch {
            throw AudioFileError.cannotWrite("\(url.lastPathComponent)（\(describe(error))）")
        }
        do {
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
        } catch {
            throw AudioFileError.cannotWrite("\(url.lastPathComponent)（\(describe(error))）")
        }
    }

    /// 用浮点缓冲写入，由 AVAudioFile 转换成文件格式（24 位整数 / 32 位浮点 / AAC）
    private static func writeFloat(_ audio: AudioData, to url: URL, settings: [String: Any], clip: Bool) throws {
        let channels = audio.channelCount
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames),
              let dst = buffer.floatChannelData else {
            throw AudioFileError.cannotWrite(url.lastPathComponent)
        }
        let total = audio.frameCount
        var pos = 0
        // 整数格式里 +1.0 无法表示，限制到最大正值以下，避免转换器回绕
        let hi: Float = clip ? 8_388_607.0 / 8_388_608.0 : .greatestFiniteMagnitude
        let lo: Float = clip ? -1 : -.greatestFiniteMagnitude
        while pos < total {
            let n = min(Int(chunkFrames), total - pos)
            for c in 0..<channels {
                let d = dst[c]
                audio.channels[c].withUnsafeBufferPointer { s in
                    for i in 0..<n {
                        let v = s[pos + i]
                        d[i] = v.isFinite ? min(max(v, lo), hi) : 0
                    }
                }
            }
            buffer.frameLength = AVAudioFrameCount(n)
            try file.write(from: buffer)
            pos += n
        }
        close(file)
    }

    /// 16 位：自己做 TPDF 抖动（±1 LSB 三角分布）后量化，再写 Int16 缓冲
    private static func writeWAV16(_ audio: AudioData, to url: URL) throws {
        let channels = audio.channelCount
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: audio.sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames),
              let dst = buffer.int16ChannelData else {
            throw AudioFileError.cannotWrite(url.lastPathComponent)
        }
        var rng = Dither(seed: 0x9E37_79B9_7F4A_7C15)
        let total = audio.frameCount
        var pos = 0
        while pos < total {
            let n = min(Int(chunkFrames), total - pos)
            for c in 0..<channels {
                let d = dst[c]
                audio.channels[c].withUnsafeBufferPointer { s in
                    for i in 0..<n {
                        var v = s[pos + i]
                        if !v.isFinite { v = 0 }
                        // 刻度 32768：与 AVAudioFile 读回时的 /32768 对应
                        let q = (Double(v) * 32768.0 + rng.tpdf()).rounded()
                        d[i] = Int16(min(max(q, -32768), 32767))
                    }
                }
            }
            buffer.frameLength = AVAudioFrameCount(n)
            try file.write(from: buffer)
            pos += n
        }
        close(file)
    }

    private static func close(_ file: AVAudioFile) {
        if #available(macOS 15.0, *) { file.close() }
    }

    private static func sanitize(_ x: inout [Float]) {
        x.withUnsafeMutableBufferPointer { p in
            for i in 0..<p.count where !p[i].isFinite { p[i] = 0 }
        }
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if let friendly = friendlyDescription(code: ns.code, domain: ns.domain) { return friendly }
        // 系统给的英文说明里只有错误码，对用户没用；保留错误码方便排查
        if ns.domain == NSOSStatusErrorDomain || ns.domain.hasPrefix("com.apple.coreaudio") {
            return "系统错误码 \(ns.code)"
        }
        return ns.localizedDescription
    }

    /// 常见的读写错误换成中文白话（AVAudioFile 报的是 CoreAudio 的四字符码 / OSStatus，文件系统报 Cocoa / POSIX 错误）
    static func friendlyDescription(code: Int, domain: String) -> String? {
        switch domain {
        case NSCocoaErrorDomain:
            switch code {
            case NSFileReadNoPermissionError, NSFileWriteNoPermissionError: return "没有权限访问这个文件或文件夹"
            case NSFileReadNoSuchFileError, NSFileNoSuchFileError: return "找不到这个文件"
            case NSFileWriteOutOfSpaceError: return "磁盘空间不够了"
            case NSFileWriteVolumeReadOnlyError: return "这个位置是只读的，不能写入"
            case NSFileReadCorruptFileError: return "文件已经损坏"
            default: return nil
            }
        case NSPOSIXErrorDomain:
            switch Int32(code) {
            case EACCES, EPERM: return "没有权限访问这个文件或文件夹"
            case ENOENT: return "找不到这个文件"
            case ENOSPC: return "磁盘空间不够了"
            case EROFS: return "这个位置是只读的，不能写入"
            default: return nil
            }
        default:
            break
        }
        // CoreAudio / OSStatus（各种 domain 下都可能出现）
        switch code {
        case 1954115647: return "不是能识别的音频格式，或者文件已经损坏"            // 'typ?'
        case 1718449215: return "不支持这种音频编码"                              // 'fmt?'
        case 1685348671: return "文件内容不完整或已经损坏"                          // 'dta?'
        case 2003334207: return "文件是空的、不完整或已经损坏"                       // 'wht?'
        case 1885696621, -54, -61, -5000: return "没有权限访问这个文件或文件夹"        // 'perm'、permErr、wrPermErr、afpAccessDenied
        case -43, -120: return "找不到这个文件或文件夹"                               // fnfErr、dirNFErr
        case -34: return "磁盘空间不够了"                                          // dskFulErr
        case -44, -46: return "这个位置是只读的，不能写入"                            // wPrErr、vLckdErr
        case 1701799456: return "文件不完整（提前结束了）"                           // 'eof '
        default: return nil
        }
    }
}

/// TPDF 抖动用的快速伪随机数（xorshift64*，固定种子，导出结果可复现）
struct Dither {
    private var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x2545_F491_4F6C_DD1D : seed }

    @inline(__always) mutating func next() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 0x2545_F491_4F6C_DD1D
    }

    /// 0..<1 均匀分布
    @inline(__always) mutating func uniform() -> Double {
        Double(next() >> 11) * (1.0 / 9_007_199_254_740_992.0)
    }

    /// 三角分布，范围 (-1, 1) LSB
    @inline(__always) mutating func tpdf() -> Double { uniform() - uniform() }
}

// MARK: - 按导出格式写文件（C 新增）

public extension AudioFileIO {
    /// 按导出格式写文件：WAV 16/24/32 位浮点，或 M4A（AAC 256 kbps；编码后的真峰值不超过编码前，见 writeM4A）
    static func write(_ audio: AudioData, to url: URL, format: ExportFormat) throws {
        try write(audio, to: url, format: format, truePeakLimitDb: nil)
    }

    /// 同上；truePeakLimitDb 不为 nil 时，M4A 解码后的真峰值不超过它（例如母带的真峰值上限）。WAV 不受影响（原样写入）。
    static func write(_ audio: AudioData, to url: URL, format: ExportFormat, truePeakLimitDb: Double?) throws {
        switch format {
        case .wav16: try writeWAV(audio, to: url, bitDepth: .int16)
        case .wav24: try writeWAV(audio, to: url, bitDepth: .int24)
        case .wav32f: try writeWAV(audio, to: url, bitDepth: .float32)
        case .m4a: try writeM4A(audio, to: url, bitRate: 256_000, truePeakLimitDb: truePeakLimitDb)
        }
    }

    /// 根据文件扩展名猜导出格式（.m4a/.mp4/.aac → M4A，其余 → WAV 24 位）
    static func exportFormat(forExtension ext: String) -> ExportFormat {
        switch ext.lowercased() {
        case "m4a", "mp4", "aac": return .m4a
        default: return .wav24
        }
    }
}
