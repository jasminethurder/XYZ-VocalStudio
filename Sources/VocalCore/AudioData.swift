import Foundation

/// 内存中的音频：非交错浮点，channels[c][i]
public struct AudioData: Sendable, Equatable {
    public var channels: [[Float]]
    public var sampleRate: Double

    public init(channels: [[Float]], sampleRate: Double) {
        self.channels = channels
        self.sampleRate = sampleRate
    }

    public init(mono: [Float], sampleRate: Double) {
        self.channels = [mono]
        self.sampleRate = sampleRate
    }

    public var channelCount: Int { channels.count }
    public var frameCount: Int { channels.first?.count ?? 0 }
    public var duration: Double { sampleRate > 0 ? Double(frameCount) / sampleRate : 0 }

    /// 各声道平均成单声道
    public func mono() -> [Float] {
        guard channelCount > 1 else { return channels.first ?? [] }
        var out = [Float](repeating: 0, count: frameCount)
        let scale = 1 / Float(channelCount)
        for ch in channels {
            for i in 0..<min(out.count, ch.count) { out[i] += ch[i] * scale }
        }
        return out
    }

    /// 保证是立体声（单声道复制成两路）
    public func stereo() -> AudioData {
        if channelCount >= 2 { return AudioData(channels: Array(channels.prefix(2)), sampleRate: sampleRate) }
        let m = channels.first ?? []
        return AudioData(channels: [m, m], sampleRate: sampleRate)
    }

    /// 补零或截断到指定长度（负数按 0 处理）
    public func padded(to frames: Int) -> AudioData {
        let frames = max(0, frames)
        return AudioData(channels: channels.map { ch in
            if ch.count >= frames { return Array(ch.prefix(frames)) }
            return ch + [Float](repeating: 0, count: frames - ch.count)
        }, sampleRate: sampleRate)
    }
}
