import XCTest
import AVFoundation
import VocalCore
@testable import VocalStudio

final class SingingRoomTests: R3TestCase {
    func testMicrophoneTimestampAndPreroll() {
        let buffer = MicrophoneBuffer(rate: 48000, seconds: 1)
        let t0 = mach_absolute_time()
        buffer.arm(at: t0)
        let a = [Float](repeating: 0.35, count: 960)
        let b = [Float](repeating: 0.24, count: 480)
        buffer.accept(a, count: a.count, host: t0 - AVAudioTime.hostTime(forSeconds: 0.01))
        buffer.accept(b, count: b.count, host: t0 + AVAudioTime.hostTime(forSeconds: 0.01))
        XCTAssertEqual(buffer.readPeak(), 0.35)
        XCTAssertEqual(buffer.readPeak(), 0)
        let samples = buffer.finish().mono()
        XCTAssertEqual(samples, Array(a.dropFirst(480)) + b)
    }

    func testCompensateDelayAndPreservePunchBoundaries() throws {
        let base = [Float](repeating: 0.3, count: 48000*4)
        var signal = [Float](repeating: 0.1, count: 48000*3)
        signal[Int(1.6*48000)] = 0.75
        let out = try StudioAudio.composite(captured: AudioData(mono: signal, sampleRate: 48000),
            base: base, duration: 4, origin: 1, range: 2..<3, advanceMS: 100).mono()
        XCTAssertEqual(out.count, base.count)
        XCTAssertEqual(out.prefix(96000), base.prefix(96000))
        XCTAssertEqual(out.suffix(48000), base.suffix(48000))
        XCTAssertEqual(out[120000], 0.75, accuracy: 0.00001)
        XCTAssertEqual(out[96000], 0.3)
        XCTAssertThrowsError(try StudioAudio.composite(captured: AudioData(mono: .init(repeating: 0, count: 48000),
            sampleRate: 48000), base: base, duration: 4, origin: 0, range: 0..<1, advanceMS: 0))
    }

    func testTransposeKeepsLengthAndChangesFrequency() throws {
        let phase = Double.pi * 880.0 / 48000.0
        let x = (0..<96000).map { Float(0.4 * sin(phase * Double($0))) }
        let url = try writeWAV(AudioData(mono:x, sampleRate:48000).stereo(), "song.wav")
        let out = try StudioAudio.transpose(url, semitones: 5)
        XCTAssertEqual(out.frameCount, x.count)
        let y = out.channels[0]
        var n = 0
        for i in 24000..<72000 where y[i-1] < 0 && y[i] >= 0 { n += 1 }
        XCTAssertEqual(n, 587, accuracy: 3)
    }

    @MainActor func testLocalRecordingToMix() async throws {
        let app = R3.makeState(dir: tmp)
        defer { app.prepareForQuit() }
        app.openSingingRoom()
        let room = try XCTUnwrap(app.singing)
        let track = try writeWAV(R3.synthVocal(seconds: 4), "原调伴奏.wav")
        let lrc = "[00:00.00]第一行\n[00:01.00]第二行\n[00:02.00]第三行"
        try lrc.write(to: tmp.appendingPathComponent("原调伴奏.lrc"), atomically: true, encoding: .utf8)
        room.load(file: track)
        let loaded = await R3.wait(10) { room.idle }
        XCTAssertTrue(loaded)
        let draft = try XCTUnwrap(room.draft,room.error ?? "")
        let folder = try XCTUnwrap(room.folder)
        XCTAssertEqual(draft.lrc, lrc)
        let (first, saved) = try SingingRoom.save(captured: R3.synthVocal(seconds: 4), origin: 0, range: 0..<4,
            advanceMS: 0, draft: draft, folder: folder, root: room.root)
        let before = try AudioFileIO.read(first.take(saved)).mono()
        room.restore(saved)
        room.selectLine(1, repair: true)
        let part = try XCTUnwrap(room.punch)
        XCTAssertEqual(part, 1..<2)
        let patch = AudioData(mono: Array(repeating: 0.1, count: 96000), sampleRate: 48000)
        let (second, _) = try SingingRoom.save(captured: patch, origin: 0, range: part, advanceMS: 0,
                                              draft: first, folder: saved, root: room.root)
        XCTAssertEqual(second.versions, 2)
        XCTAssertEqual(try AudioFileIO.read(first.take(saved)).mono(), before)
        let after = try AudioFileIO.read(second.take(saved)).mono()
        XCTAssertEqual(before.prefix(48000),after.prefix(48000))
        XCTAssertEqual(before.suffix(96000),after.suffix(96000))
        XCTAssertEqual(after[72000],0.1,accuracy:0.0001)
        room.restore(saved)
        XCTAssertEqual(room.draft?.selected, 2)
        room.draft?.selected = 1
        app.mixRecording()
        let mixed = await R3.wait(40) { app.busy == nil }
        XCTAssertTrue(mixed)
        XCTAssertNil(app.singing)
        XCTAssertTrue(app.hasProject, app.errorMessage ?? "未建工程")
        XCTAssertEqual(app.project?.name,"原调伴奏")
        XCTAssertEqual(app.project?.separated, false)
        XCTAssertEqual(app.vocalOriginal,before)
        XCTAssertEqual(app.backing?.channelCount,2)
        XCTAssertFalse(app.analysis?.notes.isEmpty ?? true)
        let dest = tmp.appendingPathComponent("mix.wav")
        app.export(to: dest, format: .wav24, content: .fullMix)
        let exported = await R3.wait(40) { app.busy == nil }
        XCTAssertTrue(exported)
        XCTAssertNotNil(app.exportResult,app.errorMessage ?? "")
        XCTAssertGreaterThanOrEqual(try AudioFileIO.info(dest).duration, 3.95)
        XCTAssertEqual(try RecordingDraft.read(saved).selected, 1)
    }

    @MainActor func testNewTakeDoesNotLeakOldEndingAndCleanup() async throws {
        let room = SingingRoom(in: tmp)
        let track = try writeWAV(R3.synthVocal(seconds: 2), "backing.wav")
        room.load(file: track)
        let ready = await R3.wait(10) { room.idle }
        XCTAssertTrue(ready)
        let transient = try XCTUnwrap(room.folder)
        room.leave()
        XCTAssertFalse(FileManager.default.fileExists(atPath: transient.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: track.path))
        room.load(file: track)
        let loaded = await R3.wait(10) { room.idle }
        XCTAssertTrue(loaded)
        let folder = try XCTUnwrap(room.folder)
        let draft = try XCTUnwrap(room.draft)
        let (first,saved) = try SingingRoom.save(captured: R3.synthVocal(seconds: 2), origin: 0, range: 0..<2,
            advanceMS: 0, draft: draft, folder: folder, root: room.root)
        let (next,_) = try SingingRoom.save(captured: R3.synthVocal(seconds: 1), origin: 0, range: 0..<1,
            advanceMS: 0, draft: first, folder: saved, root: room.root, fresh: true)
        XCTAssertTrue(try AudioFileIO.read(next.take(saved)).mono().suffix(48000).allSatisfy { $0 == 0 })
        XCTAssertTrue(try AudioFileIO.read(first.take(saved)).mono().suffix(48000).contains { $0 != 0 })
        room.restore(saved)
        room.leave()
        XCTAssertEqual(room.drafts.count, 1)
    }

    @MainActor func testSilentPreviewWithoutMic() async throws {
        guard !StudioDevice.devices(input: false).isEmpty else { throw XCTSkip("没有音频输出设备") }
        let url = try writeWAV(AudioData(mono: [Float](repeating: 0, count: 96000), sampleRate: 48000).stereo(), "silence.wav")
        let machine = SingingEngine()
        defer { machine.stop() }
        try machine.start(backing: url, take: url, from: 0.2, to: 1.8, recording: false, options: RecordingOptions(gain: 0))
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertTrue(machine.running)
        XCTAssertGreaterThan(machine.elapsed, 0)
    }
}

extension SingingRoomTests {
    func testMonitorOnlyReturnsNewSamples() {
        let ring = MonitorFIFO()
        ring.write([0.1, 0.2, 0.3], count: 3)
        var output = [Float](repeating: 1, count: 5)
        ring.read(&output, count: 5)
        XCTAssertEqual(output, [0.1, 0.2, 0.3, 0, 0])
        ring.read(&output, count: 5)
        XCTAssertEqual(output, [0, 0, 0, 0, 0])
    }

    @MainActor func testIndependentDevicesWithoutCapturing() throws {
        guard ProcessInfo.processInfo.environment["VOCALSTUDIO_DEVICE_CHECK"] == "1" else { throw XCTSkip("仅在连接设备时检查配置") }
        let mic = try XCTUnwrap(StudioDevice.devices(input: true).first(where: \.builtIn))
        let current = try StudioDevice.resolve(0, input: false)
        let before = try StudioDevice.resolve(0, input: true)
        let input = try StudioInput(device: mic, channel: 0, duration: 1, monitoring: false)
        XCTAssertGreaterThan(input.recording.rate, 0)
        for device in StudioDevice.devices(input: false) where device.builtIn || device.isDefault {
            let playback = AVAudioEngine()
            try StudioDevice.selectOutput(device.id, on: playback.outputNode)
            XCTAssertEqual(playback.outputNode.auAudioUnit.deviceID, device.id)
            print("独立配置", mic.name, input.recording.rate, device.name, playback.outputNode.outputFormat(forBus: 0))
        }
        XCTAssertEqual(try StudioDevice.resolve(0, input: true).id, before.id)
        XCTAssertEqual(try StudioDevice.resolve(0, input: false).id, current.id)
    }
}

extension SingingRoomTests {
    func testTrialReportsLevelWithoutKeepingAudio() {
        let meter = MicrophoneBuffer(rate: 48000, seconds: 0)
        let start = mach_absolute_time()
        meter.arm(at: start)
        meter.accept([0.3, -0.9, 0.7], count: 3, host: start)
        XCTAssertEqual(meter.readPeak(), 0.9)
        XCTAssertEqual(meter.finish().frameCount, 0)
    }

    @MainActor func testSilentPlaybackWhileMacMicIsConfigured() async throws {
        guard ProcessInfo.processInfo.environment["VOCALSTUDIO_DEVICE_CHECK"] == "1" else { throw XCTSkip("按需静音检查播放引擎") }
        let device = try XCTUnwrap(StudioDevice.devices(input: true).first(where: \.builtIn))
        let mic = try StudioInput(device: device, channel: 0, duration: 0, monitoring: false)
        let file = try writeWAV(AudioData(mono: [Float](repeating: 0, count: 48000), sampleRate: 48000).stereo(), "silence.wav")
        let player = SingingEngine()
        defer { player.stop() }
        var options = RecordingOptions()
        options.input = device.id
        options.output = try StudioDevice.resolve(0, input: false).id
        options.gain = 0
        try player.start(backing: file, take: nil, from: 0, to: 1, recording: false, options: options)
        try await Task.sleep(for: .milliseconds(170))
        XCTAssertTrue(player.running)
        XCTAssertGreaterThan(player.elapsed, 0)
        XCTAssertEqual(mic.recording.readPeak(), 0)
    }
}
