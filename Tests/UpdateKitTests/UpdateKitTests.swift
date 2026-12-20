import XCTest
@testable import UpdateKit

final class UpdateKitTests: XCTestCase {
    private var work: URL!
    private let bundleID = "app.xyz.vocalstudio.updatekit-test"

    override func setUpWithError() throws {
        work = FileManager.default.temporaryDirectory.appendingPathComponent("UpdateKitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: work)
    }

    // MARK: - 版本号、签名、update.json、更新说明

    func testVersionComparison() {
        XCTAssertTrue(AppVersion.isNewer("1.2.0", than: "1.1.0"))
        XCTAssertTrue(AppVersion.isNewer("1.10", than: "1.9"))
        XCTAssertTrue(AppVersion.isNewer("v2", than: "1.99.99"))
        XCTAssertFalse(AppVersion.isNewer("1.0", than: "1"))
        XCTAssertFalse(AppVersion.isNewer("1.1.0", than: "1.2"))
        XCTAssertEqual(AppVersion.compare("1.2", "1.2.0"), .orderedSame)
    }

    func testSignature() throws {
        let priv = UpdateSignature.generatePrivateKey()
        let pub = try UpdateSignature.publicKey(fromPrivateKey: priv)
        let data = Data("XYZ-VocalStudio.zip contents".utf8)
        let sig = try UpdateSignature.sign(data, privateKey: priv)
        XCTAssertTrue(UpdateSignature.isValid(sig, for: data, publicKey: pub))
        XCTAssertFalse(UpdateSignature.isValid(sig, for: Data("changed".utf8), publicKey: pub))
        let other = try UpdateSignature.publicKey(fromPrivateKey: UpdateSignature.generatePrivateKey())
        XCTAssertFalse(UpdateSignature.isValid(sig, for: data, publicKey: other))
        XCTAssertFalse(UpdateSignature.isValid("not base64", for: data, publicKey: pub))
        XCTAssertThrowsError(try UpdateSignature.sign(data, privateKey: "bad"))
    }

    func testManifestRoundTrip() throws {
        let m = UpdateManifest(version: "1.2.0", build: "5", minimumSystemVersion: "14.0",
                               url: URL(string: "https://github.com/x/XYZ-VocalStudio/releases/download/v1.2.0/XYZ-VocalStudio.zip")!,
                               size: 123, signature: "sig", notes: "notes")
        XCTAssertEqual(try UpdateManifest.decode(m.encoded()), m)
        let minimal = try UpdateManifest.decode(Data(#"{"version":"1.3","url":"https://x/y.zip","signature":"abc"}"#.utf8))
        XCTAssertEqual(minimal.version, "1.3")
        XCTAssertNil(minimal.size)
        XCTAssertThrowsError(try UpdateManifest.decode(Data(#"{"version":"1.3"}"#.utf8)))
    }

    func testReleaseNotesPlainText() {
        let md = "## 新功能\r\n\r\n- 一键更新\n* 菜单栏提示\n<!-- hidden -->\n\n\n正文\n\n"
        XCTAssertEqual(ReleaseNotes.plainText(md), "**新功能**\n\n• 一键更新\n• 菜单栏提示\n\n正文")
    }

    // MARK: - 验证更新包

    func testPrepareAcceptsSignedPackage() throws {
        let (zip, manifest, pub) = try makePackage(version: "1.2.0")
        let target = try makeInstalled(version: "1.1.0")
        let result = UpdatePackage.prepare(zip: zip, manifest: manifest, publicKey: pub, target: target,
                                           bundleID: bundleID, currentVersion: "1.1.0")
        let staged = try result.get()
        XCTAssertEqual(version(of: staged.app), "1.2.0")
        try? FileManager.default.removeItem(at: staged.root)
    }

    func testPrepareRejectsBadPackages() throws {
        let target = try makeInstalled(version: "1.1.0")
        func message(_ zip: URL, _ m: UpdateManifest, _ pub: String, current: String = "1.1.0") -> String? {
            if case .failure(let e) = UpdatePackage.prepare(zip: zip, manifest: m, publicKey: pub, target: target,
                                                           bundleID: bundleID, currentVersion: current) { return e.message }
            return nil
        }

        let (zip, m, pub) = try makePackage(version: "1.2.0")
        // 别人的密钥签的
        let otherPub = try UpdateSignature.publicKey(fromPrivateKey: UpdateSignature.generatePrivateKey())
        XCTAssertTrue(message(zip, m, otherPub)?.contains("签名验证没有通过") == true)
        // 大小对不上
        var wrongSize = m; wrongSize.size = (m.size ?? 0) + 1
        XCTAssertTrue(message(zip, wrongSize, pub)?.contains("没有下载完整") == true)
        // 不比现在新
        XCTAssertTrue(message(zip, m, pub, current: "1.2.0")?.contains("并不比现在的") == true)
        // update.json 写的版本和包里的不一致
        let (zip2, m2, pub2) = try makePackage(version: "1.3.0", manifestVersion: "1.4.0")
        XCTAssertTrue(message(zip2, m2, pub2)?.contains("对不上") == true)
        // 别的应用
        let (zip3, m3, pub3) = try makePackage(version: "1.2.0", bundleID: "com.example.other")
        XCTAssertTrue(message(zip3, m3, pub3)?.contains("不是 XYZ VocalStudio") == true)
        // 签名后被改过的应用（签名本身完好，但应用的代码签名已损坏）
        let (zip4, m4, pub4) = try makePackage(version: "1.2.0", tamperApp: true)
        XCTAssertTrue(message(zip4, m4, pub4)?.contains("代码签名检查没有通过") == true)
    }

    // MARK: - 替换

    func testInstallReplacesAndRenames() throws {
        let target = try makeInstalled(version: "1.1.0", name: "VocalStudio.app")
        let (zip, m, pub) = try makePackage(version: "1.2.0")
        let staged = try UpdatePackage.prepare(zip: zip, manifest: m, publicKey: pub, target: target,
                                               bundleID: bundleID, currentVersion: "1.1.0").get()
        let installed = try UpdatePackage.install(staged.app, replacing: target)
        XCTAssertEqual(installed.lastPathComponent, "XYZ VocalStudio.app")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(version(of: installed), "1.2.0")
    }

    func testInstallKeepsOldNameWhenNewNameIsTaken() throws {
        let target = try makeInstalled(version: "1.1.0", name: "VocalStudio.app")
        _ = try makeInstalled(version: "0.9", name: "XYZ VocalStudio.app")
        let (zip, m, pub) = try makePackage(version: "1.2.0")
        let staged = try UpdatePackage.prepare(zip: zip, manifest: m, publicKey: pub, target: target,
                                               bundleID: bundleID, currentVersion: "1.1.0").get()
        let installed = try UpdatePackage.install(staged.app, replacing: target)
        XCTAssertEqual(installed, target)
        XCTAssertEqual(version(of: target), "1.2.0")
    }

    func testInstallBlocker() throws {
        XCTAssertNotNil(UpdatePackage.installBlocker(for: work.appendingPathComponent("VocalStudio")))
        XCTAssertNotNil(UpdatePackage.installBlocker(for: URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/1/d/XYZ VocalStudio.app")))
        XCTAssertNil(UpdatePackage.installBlocker(for: try makeInstalled(version: "1.1.0")))
    }

    // MARK: - 假应用

    /// 一个最小的、带临时签名的 .app（可执行文件是 /usr/bin/true 的副本）
    private func makeApp(at url: URL, version: String, bundleID: String) throws {
        let macOS = url.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleShortVersionString": version,
                                   "CFBundleExecutable": "VocalStudio", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macOS.appendingPathComponent("VocalStudio"))
        XCTAssertEqual(UpdatePackage.run("/usr/bin/codesign", ["--force", "--sign", "-", url.path]), 0)
    }

    private func makeInstalled(version: String, name: String = "XYZ VocalStudio.app") throws -> URL {
        let dir = work.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let app = dir.appendingPathComponent(name)
        try makeApp(at: app, version: version, bundleID: bundleID)
        return app
    }

    /// 打包、签名，返回 (zip, update.json 内容, 公钥)
    private func makePackage(version: String, manifestVersion: String? = nil, bundleID: String? = nil,
                             tamperApp: Bool = false) throws -> (URL, UpdateManifest, String) {
        let dir = work.appendingPathComponent("pkg-\(UUID().uuidString)", isDirectory: true)
        let app = dir.appendingPathComponent("XYZ VocalStudio.app")
        try makeApp(at: app, version: version, bundleID: bundleID ?? self.bundleID)
        if tamperApp {
            try Data("changed after signing".utf8).write(to: app.appendingPathComponent("Contents/Resources-extra"))
            let exe = app.appendingPathComponent("Contents/MacOS/VocalStudio")
            let h = try FileHandle(forWritingTo: exe)
            try h.seekToEnd()
            try h.write(contentsOf: Data([0]))
            try h.close()
        }
        let zip = dir.appendingPathComponent("XYZ-VocalStudio.zip")
        XCTAssertEqual(UpdatePackage.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, zip.path]), 0)
        let data = try Data(contentsOf: zip)
        let priv = UpdateSignature.generatePrivateKey()
        let manifest = UpdateManifest(version: manifestVersion ?? version, build: "1", minimumSystemVersion: "14.0",
                                      url: zip, size: data.count, signature: try UpdateSignature.sign(data, privateKey: priv),
                                      notes: nil)
        return (zip, manifest, try UpdateSignature.publicKey(fromPrivateKey: priv))
    }

    private func version(of app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }
}
