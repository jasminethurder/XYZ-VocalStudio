import XCTest
import VocalCore
import VocalPitch
import VocalDSP
@testable import VocalStudio

final class VocalBalanceTests: R3TestCase {
    private func balance(_ voice: [Float], _ music: [Float], separated: Bool = false) -> Project {
        let analysis = VocalAnalyzer.analyze(voice, sampleRate: 44100)
        var p = Project(name: "电平", sampleRate: 44100, hasBacking: true, separated: separated)
        p.applyAutoSettings(from: analysis)
        PresetLibrary.defaultPreset.apply(to: &p)
        p.balanceImportedTracks(vocal: voice, backing: AudioData(mono: music, sampleRate: 44100).stereo(), analysis: analysis)
        return p
    }

    func testIndependentBackingGainAndSilence() {
        let original = R3.synthVocal(seconds: 4).mono()
        let voice = original.map { $0 * 0.18 }
        let quiet = balance(voice, original)
        let loud = balance(voice, original.map { $0 * 2 })
        XCTAssertEqual(quiet.mix.vocal.inputTrimDb, loud.mix.vocal.inputTrimDb)
        XCTAssertEqual(quiet.mix.backing.inputTrimDb - loud.mix.backing.inputTrimDb, 6.02, accuracy: 0.15)
        XCTAssertLessThan(quiet.mix.backing.inputTrimDb, quiet.mix.vocal.inputTrimDb - 5)
        let separated = balance(voice, original, separated: true)
        XCTAssertEqual(separated.mix.vocal.inputTrimDb, separated.mix.backing.inputTrimDb)
        let silent = balance(voice, [Float](repeating: 0, count: voice.count))
        XCTAssertEqual(silent.mix.backing.inputTrimDb, 0)
    }

    func testInstrumentalSectionsDoNotDecideMix() {
        let base = R3.synthVocal(seconds: 4).mono()
        let padding = [Float](repeating: 0, count: base.count)
        let sung = base.map { $0 * 0.25 }
        let v = padding + sung + padding
        let a = balance(v, padding + base + padding)
        let b = balance(v, base + base + base)
        XCTAssertEqual(a.mix.backing.inputTrimDb, b.mix.backing.inputTrimDb, accuracy: 0.2)
    }

    @MainActor func testRecordingMixReopensAndRebalancesWithOneUndo() async throws {
        let app = R3.makeState(dir: tmp)
        defer { app.prepareForQuit() }
        let song = R3.synthVocal(seconds: 4)
        let v = try writeWAV(AudioData(mono: song.mono().map { $0 * 0.2 }, sampleRate: song.sampleRate), "v.wav")
        let b = try writeWAV(song.stereo(), "b.wav")
        app.importSeparateTracks(vocalURL: v, backingURL: b, recordingName: "测试")
        let done = await R3.wait(20) { app.busy == nil }
        XCTAssertTrue(done)
        let url = try XCTUnwrap(app.projectURL, app.errorMessage ?? "")
        let initial = app.mixSettings
        XCTAssertLessThan(initial.backing.inputTrimDb, initial.vocal.inputTrimDb - 5)
        app.applyPreset(PresetLibrary.builtIn[1])
        XCTAssertEqual(app.mixSettings.backing.inputTrimDb, initial.backing.inputTrimDb)
        app.mixSettings.backing.inputTrimDb = 9
        app.mixSettings.vocal.volumeDb = 1.5
        let manual = app.mixSettings
        app.saveProject()
        app.closeProject()
        let opened = await R3.openAndWait(app, url)
        XCTAssertTrue(opened)
        XCTAssertEqual(app.mixSettings, manual)
        app.autoSetInputLevels()
        let balanced = await R3.wait(10) { app.busy == nil }
        XCTAssertTrue(balanced)
        XCTAssertLessThan(app.mixSettings.backing.inputTrimDb, manual.backing.inputTrimDb)
        XCTAssertEqual(app.mixSettings.vocal.volumeDb, manual.vocal.volumeDb)
        XCTAssertEqual(app.mixSettings.backing.volumeDb, manual.backing.volumeDb)
        app.undo()
        XCTAssertEqual(app.mixSettings, manual)
    }
}
