import AVFoundation
import CoreAudio
import Accelerate
import VocalCore
import os

struct StudioDevice: Identifiable {
    let id: AudioDeviceID
    let name: String
    let channels: Int
    let builtIn: Bool
    let isDefault: Bool
    let bluetooth: Bool

    static func resolve(_ id: AudioDeviceID, input: Bool) throws -> Self {
        guard let device = devices(input: input).first(where: { id == 0 ? $0.isDefault : $0.id == id }) else {
            throw SingingError(input ? "麦克风已断开，请重新选择输入。" : "耳机或声卡已断开，请重新选择播放设备。")
        }
        return device
    }

    private static func number(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var value: UInt32 = 0, bytes: UInt32 = 4
        AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, &value)
        return value
    }

    static func devices(input: Bool) -> [StudioDevice] {
        var property = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &property, 0, nil, &bytes) == noErr, bytes > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(bytes) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &property, 0, nil, &bytes, &ids) == noErr else { return [] }
        let current = number(system, input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
        return ids.compactMap { id in
            property.mScope = input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput
            property.mSelector = kAudioDevicePropertyStreamConfiguration
            guard AudioObjectGetPropertyDataSize(id, &property, 0, nil, &bytes) == noErr, bytes > 0 else { return nil }
            let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(bytes), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { storage.deallocate() }
            guard AudioObjectGetPropertyData(id, &property, 0, nil, &bytes, storage) == noErr else { return nil }
            let channels = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
                .reduce(0) { $0 + Int($1.mNumberChannels) }
            guard channels > 0 else { return nil }
            let transport = number(id, kAudioDevicePropertyTransportType)
            property.mScope = kAudioObjectPropertyScopeGlobal
            property.mSelector = kAudioObjectPropertyName
            var name: Unmanaged<CFString>?
            bytes = UInt32(MemoryLayout.size(ofValue: name))
            guard AudioObjectGetPropertyData(id, &property, 0, nil, &bytes, &name) == noErr,
                  let name else { return nil }
            return StudioDevice(id: id, name: name.takeRetainedValue() as String, channels: channels,
                builtIn: transport == kAudioDeviceTransportTypeBuiltIn, isDefault: id == current,
                bluetooth: transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE)
        }
    }

    static func selectOutput(_ id: AudioDeviceID, on node: AVAudioOutputNode) throws {
        let device = try resolve(id, input: false)
        guard node.auAudioUnit.deviceID != device.id else { return }
        do {
            try node.auAudioUnit.setDeviceID(device.id)
            guard node.auAudioUnit.deviceID == device.id else { throw SingingError("设备未切换。") }
        } catch {
            throw SingingError("无法播放到「\(device.name)」。请重新连接或更换输出设备。")
        }
    }
}

/// 麦克风时间戳和 player.play(at:) 使用同一台 Mac 的 host clock。
/// 不按 UI 刷新次数、也不按权限弹窗打开的时刻计算录音位置。
final class MicrophoneBuffer: @unchecked Sendable {
    private struct Capture {
        var samples: [Float]
        var start: UInt64 = 0
        var end = 0
        var closed = false
    }
    private let lock: OSAllocatedUnfairLock<Capture>
    private let meter = OSAllocatedUnfairLock(initialState: Float(0))
    let rate: Double

    init(rate: Double, seconds: Double) {
        self.rate = rate
        lock = OSAllocatedUnfairLock(initialState: Capture(samples: [Float](repeating: 0, count: Int(ceil(seconds * rate)))))
    }

    func arm(at host: UInt64) { lock.withLock { $0.start = host } }
    func readPeak() -> Float { meter.withLock { s in defer { s = 0 }; return s } }

    func accept(_ samples: UnsafePointer<Float>, count: Int, host: UInt64) {
        guard count > 0 else { return }
        lock.withLockUnchecked { s in
            guard !s.closed, s.start > 0 else { return }
            var peak: Float = 0
            vDSP_maxmgv(samples, 1, &peak, vDSP_Length(count))
            meter.withLockIfAvailableUnchecked { $0 = max($0, peak) }
            let seconds = host >= s.start ? AVAudioTime.seconds(forHostTime: host - s.start)
                                         : -AVAudioTime.seconds(forHostTime: s.start - host)
            var frame = Int((seconds * rate).rounded())
            // 时间戳的亚毫秒抖动不应在连续块之间引入断点。
            if s.end > 0 && abs(frame - s.end) <= Int(rate * 0.001) { frame = s.end }
            let skip = max(0, -frame), dst = max(0, frame)
            let length = min(count - skip, s.samples.count - dst)
            guard length > 0 else { return }
            s.samples.withUnsafeMutableBufferPointer { buffer in
                (buffer.baseAddress! + dst).update(from: samples + skip, count: length)
            }
            s.end = max(s.end, dst + length)
        }
    }

    func finish() -> AudioData {
        lock.withLock { s in
            s.closed = true
            s.samples.removeLast(s.samples.count - s.end)
            return AudioData(mono: s.samples, sampleRate: rate)
        }
    }
}

struct RecordingOptions {
    var input: AudioDeviceID = 0
    var output: AudioDeviceID = 0
    var monitor = false
    var reverb: Float = 15
    var channel = 0
    var gain: Float = 0.65
}

@MainActor
final class SingingEngine {
    private let engine = AVAudioEngine()
    private let music = AVAudioPlayerNode()
    private let voice = AVAudioPlayerNode()
    private var capture: MicrophoneBuffer?
    private var startHost: UInt64 = 0
    private var files = [AVAudioFile]()
    private var microphone: StudioInput?
    private(set) var origin = 0.0
    var volume: Float {
        get { music.volume }
        set { music.volume = newValue }
    }
    var running: Bool { engine.isRunning && (microphone?.receiving ?? true) }
    var peak: Float { capture?.readPeak() ?? 0 }
    var elapsed: Double {
        let now = mach_absolute_time()
        return now >= startHost ? AVAudioTime.seconds(forHostTime: now - startHost)
                                : -AVAudioTime.seconds(forHostTime: startHost - now)
    }

    private func schedule(_ url: URL, node: AVAudioPlayerNode, from start: Double, to end: Double) throws {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        let first = max(0, Int64((start * rate).rounded()))
        let count = min(file.length, Int64((end * rate).rounded())) - first
        guard count > 0, count <= Int64(UInt32.max) else { throw SingingError("请先移到伴奏结束之前再播放。") }
        files.append(file)
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: file.processingFormat)
        node.scheduleSegment(file, startingFrame: first, frameCount: AVAudioFrameCount(count), at: nil)
    }

    func start(backing: URL, take: URL?, from: Double, to end: Double, recording: Bool,
               options: RecordingOptions, testing: Bool = false) throws {
        try StudioDevice.selectOutput(options.output, on: engine.outputNode)
        if recording || testing {
            let device = try StudioDevice.resolve(options.input, input: true)
            let input = try StudioInput(device: device, channel: options.channel, duration: testing ? 0 : end - from, monitoring: !testing && options.monitor)
            microphone = input
            capture = input.recording
            if let fifo = input.monitor {
                let f = AVAudioFormat(standardFormatWithSampleRate: input.recording.rate, channels: 1)!
                let source = AVAudioSourceNode(format: f) { _, _, frames, buffers in
                    for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                        guard let raw = buffer.mData else { continue }
                        fifo.read(raw.assumingMemoryBound(to: Float.self), count: Int(frames))
                    }
                    return noErr
                }
                let monitor = AVAudioMixerNode()
                let room = AVAudioUnitReverb()
                engine.attach(source)
                engine.attach(monitor)
                engine.attach(room)
                room.loadFactoryPreset(.smallRoom)
                room.wetDryMix = options.reverb
                monitor.outputVolume = 0.45
                engine.connect(source, to: monitor, format: f)
                let stereo = AVAudioFormat(standardFormatWithSampleRate: f.sampleRate, channels: 2)!
                engine.connect(monitor, to: room, format: stereo)
                engine.connect(room, to: engine.mainMixerNode, format: stereo)
            }
        }
        guard engine.outputNode.outputFormat(forBus: 0).channelCount > 0 else {
            throw SingingError("没有可用的音频输出设备。")
        }
        try schedule(backing, node: music, from: from, to: end)
        if let take, !recording { try schedule(take, node: voice, from: from, to: end) }
        volume = options.gain
        engine.prepare()
        try microphone?.start()
        try engine.start()
        origin = from
        startHost = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: recording ? 3 : 0.08)
        capture?.arm(at: startHost)
        let time = AVAudioTime(hostTime: startHost)
        music.play(at: time)
        if files.count > 1 { voice.play(at: time) }
    }

    func stopPlayback() { music.stop() }

    @discardableResult func stop() -> AudioData? {
        engine.stop()
        microphone?.stop()
        microphone = nil
        defer { capture = nil }
        return capture?.finish()
    }
}

extension StudioDevice {
    static func changes() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let system = AudioObjectID(kAudioObjectSystemObject)
            let selectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice,
                             kAudioHardwarePropertyDefaultOutputDevice]
            let listener: AudioObjectPropertyListenerBlock = { _, _ in continuation.yield(()) }
            for selector in selectors {
                var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
                AudioObjectAddPropertyListenerBlock(system, &address, .main, listener)
            }
            continuation.onTermination = { _ in
                for selector in selectors {
                    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
                    AudioObjectRemovePropertyListenerBlock(system, &address, .main, listener)
                }
            }
        }
    }
}
