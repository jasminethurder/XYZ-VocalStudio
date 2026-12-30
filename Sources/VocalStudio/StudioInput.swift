import AVFoundation
import CoreAudio
import os

/// 独立的 AUHAL 只启用输入。播放引擎从不访问 inputNode，避免把蓝牙耳机切到通话模式。
final class StudioInput {
    let unit: AudioUnit
    private var pcm: AVAudioPCMBuffer!
    private(set) var recording: MicrophoneBuffer!
    private(set) var monitor: MonitorFIFO?
    private let channel: Int
    private let name: String
    private let lastHost = OSAllocatedUnfairLock(initialState: UInt64(0))

    init(device: StudioDevice, channel: Int, duration: Double, monitoring: Bool) throws {
        guard (0..<device.channels).contains(channel) else { throw SingingError("所选麦克风通道不可用，请重新选择。") }
        self.channel = channel
        self.name = device.name
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &desc),
              AudioComponentInstanceNew(component, &instance) == noErr, let instance else {
            throw SingingError("无法创建 Mac 音频输入。")
        }
        unit = instance
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1))
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0))
        try set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device.id)
        var hardware = AudioStreamBasicDescription()
        var bytes = UInt32(MemoryLayout.size(ofValue: hardware))
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &bytes))
        guard (8000...192000).contains(hardware.mSampleRate), hardware.mChannelsPerFrame > channel,
              let format = AVAudioFormat(standardFormatWithSampleRate: hardware.mSampleRate, channels: hardware.mChannelsPerFrame),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw SingingError("无法读取 \(name) 的采样率和声道。")
        }
        try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, format.streamDescription.pointee)
        pcm = buffer
        recording = MicrophoneBuffer(rate: hardware.mSampleRate, seconds: duration)
        if monitoring { monitor = MonitorFIFO() }
        let callback = AURenderCallbackStruct(inputProc: { ref, flags, time, _, count, _ in
            let input = Unmanaged<StudioInput>.fromOpaque(ref).takeUnretainedValue()
            return input.receive(flags, time, count)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try set(kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, callback)
        try check(AudioUnitInitialize(unit))
    }

    private func check(_ result: OSStatus) throws {
        guard result == noErr else { throw SingingError("无法启用麦克风「\(name)」(\(result))。请在录音设置中检查输入。") }
    }

    private func set<T>(_ key: AudioUnitPropertyID, _ scope: AudioUnitScope, _ bus: UInt32, _ value: T) throws {
        try withUnsafeBytes(of: value) { data in
            try check(AudioUnitSetProperty(unit, key, scope, bus, data.baseAddress!, UInt32(data.count)))
        }
    }

    private func receive(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                         _ time: UnsafePointer<AudioTimeStamp>, _ count: UInt32) -> OSStatus {
        guard count <= pcm.frameCapacity else { return kAudioUnitErr_TooManyFramesToProcess }
        pcm.frameLength = count
        let status = AudioUnitRender(unit, flags, time, 1, count, pcm.mutableAudioBufferList)
        guard status == noErr, let samples = pcm.floatChannelData?[channel] else { return status }
        let host = time.pointee.mFlags.contains(.hostTimeValid) ? time.pointee.mHostTime : mach_absolute_time()
        lastHost.withLock { $0 = host }
        recording.accept(samples, count: Int(count), host: host)
        monitor?.write(samples, count: Int(count))
        return noErr
    }

    func start() throws {
        lastHost.withLock { $0 = mach_absolute_time() }
        try check(AudioOutputUnitStart(unit))
    }

    var receiving: Bool {
        let last = lastHost.withLock { $0 }
        let now = mach_absolute_time()
        return now <= last || AVAudioTime.seconds(forHostTime: now - last) < 1.5
    }

    func stop() { AudioOutputUnitStop(unit) }

    deinit {
        stop()
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }
}

/// 两台设备的回调可能使用不同采样率和块大小。耳返丢弃过期数据，绝不阻塞干声录制。
final class MonitorFIFO: @unchecked Sendable {
    private struct Ring {
        var data = [Float](repeating: 0, count: 8192)
        var head = 0
        var tail = 0
    }
    private let ring = OSAllocatedUnfairLock(initialState: Ring())

    func write(_ samples: UnsafePointer<Float>, count: Int) {
        ring.withLockIfAvailableUnchecked { r in
            for i in 0..<count {
                r.data[r.tail % r.data.count] = samples[i]
                r.tail += 1
            }
            r.head = max(r.head, r.tail - max(count, 2048))
        }
    }

    func read(_ samples: UnsafeMutablePointer<Float>, count: Int) {
        samples.update(repeating: 0, count: count)
        ring.withLockIfAvailableUnchecked { r in
            for i in 0..<min(count, r.tail - r.head) {
                samples[i] = r.data[r.head % r.data.count]
                r.head += 1
            }
        }
    }
}
