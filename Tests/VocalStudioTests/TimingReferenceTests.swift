import XCTest
import VocalCore
import VocalPitch
@testable import VocalStudio

final class TimingReferenceTests: R3TestCase {
    func testLiveLibraryReference() async throws {
        guard let directory = ProcessInfo.processInfo.environment["VOCALSTUDIO_REFERENCE_LIBRARY"] else {
            throw XCTSkip("仅按需给本地样例补充参考人声")
        }
        let root = URL(fileURLWithPath: directory)
        let candidates = try await SongLibrary.search("玻璃 + 汤令山", extract: true)
        let song = try XCTUnwrap(candidates.songs.first(where: { $0.id == 3383831558 && $0.artist == "蒜末" }))
        let url = tmp.appendingPathComponent("input.mp3")
        try await SongLibrary.download(song, to: url)
        let original = try StudioAudio.load(url)
        let library = LocalBacking.list(in: root).filter { $0.song?.key == song.key }
        XCTAssertEqual(library.count, 2)
        for item in library {
            let folder = item.directory(in: root)
            if TimingReference.read(folder) != nil { continue }
            let backing = try AudioFileIO.read(item.file(in: root))
            let stage = tmp.appendingPathComponent(item.id.uuidString)
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            let guide = try XCTUnwrap(TimingReference.write(mix: original, backing: backing, title: item.title + " · " + song.artist, folder: stage))
            print("参考",item.mode.label,guide.events.count,guide.events.first!.start,guide.events.last!.end)
            XCTAssertEqual(guide, TimingReference.read(stage))
            guard guide.events.count > 30 else { XCTFail("音高不足"); return }
            for file in [TimingReference.audioName,TimingReference.metadata] {
                try FileManager.default.copyItem(at: stage.appendingPathComponent(file), to: folder.appendingPathComponent(file))
            }
        }
    }
}

extension TimingReferenceTests {
    func testActualSingingWithKnownDelay() throws {
        guard let directory = ProcessInfo.processInfo.environment["VOCALSTUDIO_REFERENCE_LIBRARY"] else {
            throw XCTSkip("仅按需测试本机参考人声")
        }
        let root = URL(fileURLWithPath: directory)
        let item = try XCTUnwrap(LocalBacking.list(in: root).first { $0.song?.id == 3383831558 && $0.mode == .instrumental })
        let folder = item.directory(in: root)
        let reference = try XCTUnwrap(TimingReference.read(folder))
        let original = try AudioFileIO.read(folder.appendingPathComponent(TimingReference.audioName)).mono()
        let sr = 48000
        let delay = 5760
        let input = [Float](repeating: 0, count: delay) + original.dropLast(delay)
        let analysis = VocalAnalyzer.analyze(input, sampleRate: Double(sr))
        var settings = TimingSettings()
        settings.align(analysis, to: reference)
        settings.strength = 1
        let result = VocalTuner.render(input, sampleRate: Double(sr), analysis: analysis,
            settings: PitchCorrectionSettings(enabled: false, breathReductionDb: 0), edits: [:], timing: settings)
        XCTAssertEqual(result.count, original.count)
        XCTAssertGreaterThan(settings.matches.count, reference.events.count / 2)
        // 用每 5 ms 的实际人声能量包络在连续 5 秒窗口内估计滞后，不以编辑器坐标充当声音结果。
        func envelope(_ x: [Float]) -> [Double] {
            var levels = [Double]()
            for i in stride(from: 0, to: x.count - 240, by: 240) {
                var power: Double = 0
                for j in i..<i+240 { power += Double(x[j] * x[j]) }
                levels.append(sqrt(power))
            }
            return levels
        }
        let ref = envelope(original)
        func offsets(_ x: [Float]) -> [Int] {
            let a = envelope(x)
            return stride(from: 14, to: 171, by: 5).map { second in
                let low = second * 200
                var peak = -Double.infinity
                var best = 0
                for shift in -40...40 {
                    var dot = 0.0, power = 1e-12
                    for j in low..<(low+1000) {
                        dot += ref[j] * a[j+shift]
                        power += a[j+shift] * a[j+shift]
                    }
                    if dot / sqrt(power) > peak { peak = dot / sqrt(power); best = shift }
                }
                return best * 5
            }
        }
        let before = offsets(input), after = offsets(result)
        print("真实参考",settings.matches.count,reference.events.count,"延迟校正前",before,"校正后",after)
        XCTAssertTrue(before.allSatisfy { $0 == 120 })
        XCTAssertLessThanOrEqual(after.map { abs($0) }.sorted()[after.count / 2], 10)

        // 轮流模拟抢拍和拖拍。跳过跨越两个移位区间的窗口。
        var varied = [Float](repeating: 0, count: original.count)
        for i in varied.indices {
            let t = i / sr
            let shifted = i + (t < 60 ? 3840 : t < 120 ? -5760 : 6720)
            if original.indices.contains(shifted) { varied[i] = original[shifted] }
        }
        let variedAnalysis = VocalAnalyzer.analyze(varied, sampleRate: Double(sr))
        settings.align(variedAnalysis, to: reference)
        let fixed = VocalTuner.render(varied, sampleRate: Double(sr), analysis: variedAnalysis,
            settings: PitchCorrectionSettings(enabled: false, breathReductionDb: 0), edits: [:], timing: settings)
        let errors = offsets(fixed).enumerated().filter { $0.offset != 9 && $0.offset != 21 }.map { abs($0.element) }.sorted()
        print("分段抢拍拖拍",errors)
        XCTAssertLessThanOrEqual(errors[errors.count/2], 10)
        XCTAssertLessThanOrEqual(errors[Int(Double(errors.count) * 0.9)], 30)
    }
}
