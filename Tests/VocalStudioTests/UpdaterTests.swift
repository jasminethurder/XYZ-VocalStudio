import XCTest
@testable import VocalStudio

/// 一键更新在应用层的小逻辑（验签、替换等核心逻辑在 UpdateKitTests 里）
@MainActor
final class UpdaterTests: XCTestCase {
    func testBusyReasonBlocksInstallWhileWorking() {
        XCTAssertNil(Updater.busyReason(nil))
        XCTAssertEqual(Updater.busyReason(BusyState(title: "正在导出…", progress: 0.3)), "正在导出")
        XCTAssertEqual(Updater.busyReason(BusyState(title: "正在分离人声和伴奏…")), "正在分离人声和伴奏")
        XCTAssertEqual(Updater.busyReason(BusyState(title: "…")), "正在处理")
    }

    func testFeedComesFromInfoPlistRepository() throws {
        // 测试进程不是 .app，没有 Info.plist：没有更新地址时不能去拼一个空的仓库地址
        if Bundle.main.object(forInfoDictionaryKey: "VSUpdateRepository") == nil {
            XCTAssertNil(Updater.releasesPage)
        }
        let plist = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let info = try XCTUnwrap(NSDictionary(contentsOf: plist))
        XCTAssertEqual(info["VSUpdateRepository"] as? String, "jasminethurder/XYZ-VocalStudio")
        let key = try XCTUnwrap(info["VSUpdatePublicKey"] as? String)
        XCTAssertEqual(Data(base64Encoded: key)?.count, 32, "Ed25519 公钥应该是 32 字节")
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, "app.xyz.VocalStudio")
    }
}
