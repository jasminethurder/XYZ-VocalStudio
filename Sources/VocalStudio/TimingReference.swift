import Foundation
import VocalCore
import VocalPitch

/// 提取时伴奏和原曲已按帧对齐。差分得到主唱参考，和声模式下保留在伴奏中的伴唱不会再次进入参考。
enum TimingReference {
    static let metadata = "timing.json"
    static let audioName = "reference.wav"

    static func read(_ folder: URL) -> TimingGuide? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(metadata), options: .mappedIfSafe),
              data.count <= 8_000_000, let guide = try? JSONDecoder().decode(TimingGuide.self, from: data),
              guide.valid else { return nil }
        return guide
    }

    static func write(mix: AudioData, backing: AudioData, title: String, folder: URL) throws -> TimingGuide? {
        guard mix.frameCount == backing.frameCount, mix.sampleRate == backing.sampleRate else { return nil }
        var voice = mix.mono()
        let music = backing.mono()
        for i in voice.indices { voice[i] -= music[i] }
        let track = AudioData(mono: voice, sampleRate: mix.sampleRate)
        let guide = analyze(track, name: title)
        guard guide.valid else { return nil }
        try AudioFileIO.writeWAV(track, to: folder.appendingPathComponent(audioName), bitDepth: .float32)
        try JSONEncoder().encode(guide).write(to: folder.appendingPathComponent(metadata), options: .atomic)
        return guide
    }

    static func analyze(_ voice: AudioData, name: String) -> TimingGuide {
        let analysis = VocalAnalyzer.analyze(voice.mono(), sampleRate: voice.sampleRate)
        return TimingGuide(name: name, analysis: analysis)
    }
}
