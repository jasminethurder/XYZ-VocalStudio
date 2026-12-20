import CryptoKit
import Foundation

/// 版本号比较："1.10" 比 "1.9" 新，"1.0" 和 "1" 相同，开头的 v 会被忽略
public enum AppVersion {
    public static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let x = components(a), y = components(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0
            let r = i < y.count ? y[i] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        compare(candidate, current) == .orderedDescending
    }

    private static func components(_ s: String) -> [Int] {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.first == "v" || t.first == "V" { t.removeFirst() }
        return t.split(separator: ".").map { part in
            Int(part.prefix(while: \.isNumber)) ?? 0
        }
    }
}

/// 发布在 GitHub Releases 上的 update.json：XYZ VocalStudio 检查更新时读取它
public struct UpdateManifest: Codable, Equatable, Sendable {
    public var version: String
    public var build: String?
    public var minimumSystemVersion: String?
    /// 更新包（XYZ-VocalStudio.zip）的下载地址
    public var url: URL
    public var size: Int?
    /// 用作者私钥对整个 zip 文件做的 Ed25519 签名（base64）
    public var signature: String
    public var notes: String?

    public init(version: String, build: String?, minimumSystemVersion: String?, url: URL,
                size: Int?, signature: String, notes: String?) {
        self.version = version
        self.build = build
        self.minimumSystemVersion = minimumSystemVersion
        self.url = url
        self.size = size
        self.signature = signature
        self.notes = notes
    }

    public static func decode(_ data: Data) throws -> UpdateManifest {
        try JSONDecoder().decode(UpdateManifest.self, from: data)
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }
}

/// 更新包签名（Ed25519）：私钥只在作者电脑的钥匙串里，公钥写在 XYZ VocalStudio 的 Info.plist 里
public enum UpdateSignature {
    public enum Failure: Error { case badKey }

    public static func generatePrivateKey() -> String {
        Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString()
    }

    public static func publicKey(fromPrivateKey privateKey: String) throws -> String {
        try key(privateKey).publicKey.rawRepresentation.base64EncodedString()
    }

    public static func sign(_ data: Data, privateKey: String) throws -> String {
        try key(privateKey).signature(for: data).base64EncodedString()
    }

    public static func isValid(_ signature: String, for data: Data, publicKey: String) -> Bool {
        guard let keyData = Data(base64Encoded: publicKey.trimmingCharacters(in: .whitespacesAndNewlines)),
              let sig = Data(base64Encoded: signature.trimmingCharacters(in: .whitespacesAndNewlines)),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else { return false }
        return key.isValidSignature(sig, for: data)
    }

    private static func key(_ base64: String) throws -> Curve25519.Signing.PrivateKey {
        guard let d = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)),
              let k = try? Curve25519.Signing.PrivateKey(rawRepresentation: d) else { throw Failure.badKey }
        return k
    }
}

/// 更新说明：GitHub 的发布说明是 Markdown，更新窗口里只显示纯文本加行内格式
public enum ReleaseNotes {
    /// 标题变成粗体，列表符号换成“•”，去掉 HTML 注释和多余空行
    public static func plainText(_ markdown: String) -> String {
        var text = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        text = text.replacingOccurrences(of: #"<!--[\s\S]*?-->"#, with: "", options: .regularExpression)
        var lines: [String] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") {
                let title = line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                line = title.isEmpty ? "" : "**\(title)**"
            } else if line.hasPrefix("* ") || line.hasPrefix("- ") || line.hasPrefix("+ ") {
                line = "• " + line.dropFirst(2)
            }
            if line.isEmpty, lines.last?.isEmpty ?? true { continue }
            lines.append(line)
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }
}

public struct UpdateError: Error, Equatable, Sendable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// 下载好的更新包：验签、解压、检查，然后在退出时换掉正在用的应用。
/// 不依赖界面，方便单元测试；应用里的 Updater 负责下载和窗口。
public enum UpdatePackage {
    /// 验证签名，解压到和 target 同一磁盘的临时文件夹，检查解压出来的应用。
    /// 成功时返回 (新应用, 临时文件夹)；临时文件夹在安装后或放弃时由调用方删除。
    public static func prepare(zip: URL, manifest m: UpdateManifest, publicKey: String, target: URL,
                               bundleID: String, currentVersion: String,
                               appName: String = "XYZ VocalStudio") -> Result<(app: URL, root: URL), UpdateError> {
        guard let data = try? Data(contentsOf: zip, options: .mappedIfSafe) else {
            return .failure(UpdateError("读取下载的更新包失败。"))
        }
        if let size = m.size, size != data.count {
            return .failure(UpdateError("更新包没有下载完整，请再试一次。"))
        }
        guard UpdateSignature.isValid(m.signature, for: data, publicKey: publicKey) else {
            return .failure(UpdateError("更新包的签名验证没有通过，已停止安装。可能是下载出错，也可能是文件被改动过。"))
        }

        let fm = FileManager.default
        let root: URL
        if let r = try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true) {
            root = r
        } else {
            root = fm.temporaryDirectory.appendingPathComponent("VocalStudio-update-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
        func fail(_ message: String) -> Result<(app: URL, root: URL), UpdateError> {
            try? fm.removeItem(at: root)
            return .failure(UpdateError(message))
        }
        guard run("/usr/bin/ditto", ["-x", "-k", zip.path, root.path]) == 0 else { return fail("解压更新包失败。") }
        let apps = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "app" }
        guard apps.count == 1, let app = apps.first,
              let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else {
            return fail("更新包里没有找到 \(appName)。")
        }
        guard info["CFBundleIdentifier"] as? String == bundleID else {
            return fail("更新包里的程序不是 \(appName)。")
        }
        let version = info["CFBundleShortVersionString"] as? String ?? "0"
        guard AppVersion.compare(version, m.version) == .orderedSame else {
            return fail("更新包里的版本（\(version)）和更新信息里的（\(m.version)）对不上。")
        }
        guard AppVersion.isNewer(version, than: currentVersion) else {
            return fail("更新包里的版本（\(version)）并不比现在的（\(currentVersion)）新。")
        }
        guard run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]) == 0 else {
            return fail("更新包里的程序不完整（代码签名检查没有通过）。")
        }
        return .success((app, root))
    }

    /// 用新应用替换 target。新应用的 .app 名字不同时（例如 VocalStudio.app → XYZ VocalStudio.app），
    /// 顺便改成新名字；改不了（同名文件已存在等）就保留原来的名字。返回装好的应用位置。
    public static func install(_ app: URL, replacing target: URL) throws -> URL {
        let fm = FileManager.default
        _ = try fm.replaceItemAt(target, withItemAt: app, backupItemName: nil, options: [.usingNewMetadataOnly])
        let renamed = target.deletingLastPathComponent().appendingPathComponent(app.lastPathComponent)
        if renamed.lastPathComponent != target.lastPathComponent,
           !fm.fileExists(atPath: renamed.path),
           (try? fm.moveItem(at: target, to: renamed)) != nil {
            return renamed
        }
        return target
    }

    /// 能不能自动替换 target；不能时返回给用户看的原因
    public static func installBlocker(for target: URL, appName: String = "XYZ VocalStudio") -> String? {
        guard target.pathExtension == "app" else { return "只有打包好的 .app 才能自动更新。" }
        if target.path.contains("/AppTranslocation/") {
            return "\(appName) 现在是直接从“下载”等文件夹里打开的，系统不允许它更新自己。请先退出 \(appName)，把它拖进“应用程序”文件夹，再从那里打开。"
        }
        let fm = FileManager.default
        if !fm.isWritableFile(atPath: target.deletingLastPathComponent().path) || !fm.isWritableFile(atPath: target.path) {
            return "没有权限替换 \(target.path)。请到下载页面手动下载新版本。"
        }
        return nil
    }

    /// 运行一个命令，返回退出码；超过 timeout 秒就结束它并返回 -1
    static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval = 120) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return -1 }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            return -1
        }
        return p.terminationStatus
    }
}
