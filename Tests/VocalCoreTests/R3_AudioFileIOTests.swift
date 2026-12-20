import XCTest
import Foundation
@testable import VocalCore

// 【R3】读写错误要给中文白话说明（以前是英文系统错误 + 一串数字）；低采样率录音能导出 M4A；工程包完整性判断。
final class R3_AudioFileIOTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("R3-io-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tmp {
            if let e = FileManager.default.enumerator(at: tmp, includingPropertiesForKeys: nil) {
                for case let u as URL in e { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path) }
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.path)
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    private func sine(_ seconds: Double, rate: Double, channels: Int = 1) -> AudioData {
        let n = Int(seconds * rate)
        let x = (0..<n).map { Float(0.3 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        return AudioData(channels: Array(repeating: x, count: channels), sampleRate: rate)
    }

    private func message(_ body: () throws -> Void) -> String {
        do { try body(); return "" } catch {
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func testReadErrorsAreChinese() throws {
        let empty = tmp.appendingPathComponent("空.wav")
        FileManager.default.createFile(atPath: empty.path, contents: Data())
        let fake = tmp.appendingPathComponent("假的.m4a")
        try Data("not audio at all".utf8).write(to: fake)
        let noPerm = tmp.appendingPathComponent("没权限.wav")
        try AudioFileIO.writeWAV(sine(0.5, rate: 44100), to: noPerm)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: noPerm.path)

        let cases: [(URL, String)] = [(empty, "损坏"), (fake, "格式"), (noPerm, "没有权限"),
                                      (tmp.appendingPathComponent("不存在.wav"), "找不到")]
        for (url, keyword) in cases {
            let msg = message { _ = try AudioFileIO.read(url) }
            XCTAssertTrue(msg.hasPrefix("无法打开音频文件"), msg)
            XCTAssertTrue(msg.contains(keyword), "\(url.lastPathComponent)：\(msg)")
            XCTAssertFalse(msg.contains("operation couldn"), "不应出现英文系统错误：\(msg)")
        }
    }

    func testWriteToReadOnlyFolderIsChinese() throws {
        let ro = tmp.appendingPathComponent("只读", isDirectory: true)
        try FileManager.default.createDirectory(at: ro, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ro.path)
        for format in ExportFormat.allCases {
            let msg = message { try AudioFileIO.write(sine(0.5, rate: 44100, channels: 2), to: ro.appendingPathComponent("x.\(format.fileExtension)"), format: format) }
            XCTAssertTrue(msg.contains("没有权限"), "\(format)：\(msg)")
            XCTAssertFalse(msg.contains("operation couldn"), msg)
        }
        let projMsg = message { try ProjectPackage.save(Project(name: "x", sampleRate: 44100, hasBacking: false),
                                                        to: ro.appendingPathComponent("p.vocalstudio")) }
        XCTAssertTrue(projMsg.contains("没有权限"), projMsg)
    }

    /// 8 kHz 电话录音以前导出 M4A 会失败（AAC 在低采样率下码率上限很低，试到 64 kbps 就放弃了）
    func testM4AAtLowSampleRates() throws {
        for rate in [8000.0, 11025, 16000, 22050] {
            let url = tmp.appendingPathComponent("low-\(Int(rate)).m4a")
            XCTAssertNoThrow(try AudioFileIO.writeM4A(sine(1.5, rate: rate, channels: 2), to: url), "\(rate) Hz")
            let back = try AudioFileIO.read(url)
            XCTAssertEqual(back.duration, 1.5, accuracy: 0.05, "\(rate) Hz")
        }
    }

    /// 低采样率录音导入时转成 44.1 kHz，正常采样率原样
    func testUpsampledForProcessing() {
        let low = sine(1, rate: 8000)
        let up = low.upsampledForProcessing()
        XCTAssertEqual(up.sampleRate, 44100)
        XCTAssertEqual(up.duration, 1, accuracy: 0.01)
        XCTAssertEqual(sine(0.2, rate: 48000).upsampledForProcessing().sampleRate, 48000)
        XCTAssertEqual(sine(0.2, rate: 96000).upsampledForProcessing().sampleRate, 96000)
        XCTAssertEqual(sine(0.2, rate: 44100).upsampledForProcessing(), sine(0.2, rate: 44100))
    }

    /// 工程包完整性：project.json 和人声都在才算
    func testIsIntact() throws {
        let pkg = tmp.appendingPathComponent("p.vocalstudio", isDirectory: true)
        XCTAssertFalse(ProjectPackage.isIntact(pkg))
        _ = try ProjectPackage.create(at: pkg, project: Project(name: "p", sampleRate: 44100, hasBacking: false),
                                      vocal: sine(1, rate: 44100), backing: nil, sourceFile: nil)
        XCTAssertTrue(ProjectPackage.isIntact(pkg))
        try FileManager.default.removeItem(at: ProjectPackage.vocalURL(in: pkg))
        XCTAssertFalse(ProjectPackage.isIntact(pkg))
    }
}
