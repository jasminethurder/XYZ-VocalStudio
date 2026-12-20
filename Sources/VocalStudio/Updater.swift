import AppKit
import SwiftUI
import UpdateKit

// 【总负责人】检查更新与一键更新：更新信息（update.json）和更新包（XYZ-VocalStudio.zip）发布在 GitHub Releases 上，
// 更新包带有作者的 Ed25519 签名，用 Info.plist 里的公钥验证通过才会安装。验签、解压、替换在 UpdateKit 里（有单元测试）。
//
// 调试用环境变量（只在命令行启动时生效）：
//   VOCALSTUDIO_UPDATE_FEED=<url>        用这个地址代替 GitHub 上的 update.json
//   VOCALSTUDIO_UPDATE_AUTOINSTALL=1     （只在设置了 VOCALSTUDIO_UPDATE_FEED 时有效）发现新版本就直接下载安装，
//                                        供 scripts/update-check.sh 使用

@MainActor
@Observable
final class Updater {
    static let shared = Updater()

    enum Key {
        static let autoCheck = "updateAutoCheck"
        static let lastCheck = "updateLastCheck"
        static let skippedVersion = "updateSkippedVersion"
    }

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateManifest)
        case downloading(UpdateManifest, Double)
        /// 已下载并验证好，等退出时安装（或者等手头的分离/导出做完再点“安装并重新打开”）
        case ready(UpdateManifest)
        case installing(UpdateManifest)
        case failed(String)
    }

    private(set) var phase: Phase = .idle

    /// 现在不能退出时返回原因（例如“正在导出”）。由应用代理设置，一般是 `{ Updater.busyReason(state.busy) }`
    @ObservationIgnored var quitBlocker: (@MainActor () -> String?)?

    /// 正在分离/导出等后台任务时不能退出去装更新：返回“正在导出”这样的说明
    static func busyReason(_ busy: BusyState?) -> String? {
        guard let busy else { return nil }
        let title = busy.title.trimmingCharacters(in: CharacterSet(charactersIn: "…. "))
        return title.isEmpty ? "正在处理" : title
    }
    /// 重新打开新版本时要接着打开的工程。由应用代理设置
    @ObservationIgnored var documentToReopen: (@MainActor () -> URL?)?

    @ObservationIgnored private var staged: URL?
    @ObservationIgnored private var stagingRoot: URL?
    @ObservationIgnored private var relaunchAfterInstall = false
    @ObservationIgnored private var reopenAfterInstall: URL?
    @ObservationIgnored private var downloadTask: URLSessionDownloadTask?
    @ObservationIgnored private var progressObservation: NSKeyValueObservation?
    @ObservationIgnored private var timer: Timer?

    // MARK: - 配置

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }

    private static func infoString(_ key: String) -> String? {
        guard let s = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return s
    }

    private static let environment = ProcessInfo.processInfo.environment
    private static let feedOverride = environment["VOCALSTUDIO_UPDATE_FEED"].flatMap { $0.isEmpty ? nil : URL(string: $0) }
    private static let autoInstallForTesting = feedOverride != nil && environment["VOCALSTUDIO_UPDATE_AUTOINSTALL"] != nil

    /// 例如 https://github.com/<作者>/XYZ-VocalStudio/releases/latest/download/update.json
    static var feedURL: URL? {
        if let feedOverride { return feedOverride }
        guard let repo = infoString("VSUpdateRepository") else { return nil }
        return URL(string: "https://github.com/\(repo)/releases/latest/download/update.json")
    }

    static var releasesPage: URL? {
        guard let repo = infoString("VSUpdateRepository") else { return nil }
        return URL(string: "https://github.com/\(repo)/releases/latest")
    }

    var isBusy: Bool {
        switch phase {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    /// 发现了、正在下载或已经下载好的新版本号（顶栏和欢迎页用来提示）
    var pendingVersion: String? {
        switch phase {
        case .available(let m), .downloading(let m, _), .ready(let m), .installing(let m): return m.version
        default: return nil
        }
    }

    /// 只给 --snapshot 截图用：直接摆出某个状态
    func setPhaseForSnapshot(_ p: Phase) { phase = p }

    static let snapshotManifest = UpdateManifest(
        version: "1.2.0", build: "3", minimumSystemVersion: "14.0",
        url: URL(string: "https://example.com/XYZ-VocalStudio.zip")!, size: 9_800_000, signature: "",
        notes: "## 新功能\n- 剪辑：像剪视频一样拆分、删除片段\n- 界面统一成新的样式\n\n## 修复\n- 导出时偶尔多出的一小段静音")

    // MARK: - 检查

    /// 启动后调用：开着自动检查、并且距上次检查超过 20 小时才联网；窗口一直开着时每 6 小时再看一眼
    func start() {
        UserDefaults.standard.register(defaults: [Key.autoCheck: true])
        checkIfDue()
        let t = Timer(timeInterval: 6 * 3600, repeats: true) { _ in
            MainActor.assumeIsolated { Updater.shared.checkIfDue() }
        }
        t.tolerance = 30 * 60
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func checkIfDue() {
        let d = UserDefaults.standard
        guard d.bool(forKey: Key.autoCheck) else { return }
        guard Date().timeIntervalSince1970 - d.double(forKey: Key.lastCheck) > 20 * 3600 || Self.feedOverride != nil else { return }
        Task { await check(userInitiated: false) }
    }

    /// 顶栏 / 欢迎页上的“新版本”提示被点了：已经知道有新版本就直接打开更新窗口
    func showPending() {
        if pendingVersion != nil { UpdateWindowController.shared.show() } else { Task { await check(userInitiated: true) } }
    }

    func check(userInitiated: Bool) async {
        if isBusy || phase.isReady {
            if userInitiated { UpdateWindowController.shared.show() }
            return
        }
        guard let feed = Self.feedURL else {
            if userInitiated {
                phase = .failed("这个版本的 XYZ VocalStudio 没有设置更新地址。")
                UpdateWindowController.shared.show()
            }
            return
        }
        let known: UpdateManifest? = { if case .available(let m) = phase { return m } else { return nil } }()
        if userInitiated {
            phase = .checking
            UpdateWindowController.shared.show()
        }
        do {
            var req = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 20)
            req.setValue("XYZ-VocalStudio/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: req)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Key.lastCheck)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            if status == 404 {
                // 还没有发布过带更新信息的版本
                phase = userInitiated ? .upToDate : (known.map { .available($0) } ?? .idle)
                return
            }
            guard (200..<300).contains(status) else { throw UpdateError("服务器返回了错误（HTTP \(status)）。") }
            guard let manifest = try? UpdateManifest.decode(data) else { throw UpdateError("更新信息的格式不对。") }
            guard AppVersion.isNewer(manifest.version, than: Self.currentVersion) else {
                phase = userInitiated ? .upToDate : .idle
                return
            }
            if !userInitiated,
               UserDefaults.standard.string(forKey: Key.skippedVersion) == manifest.version {
                phase = .idle
                return
            }
            phase = .available(manifest)
            if Self.autoInstallForTesting {
                startUpdate()
            } else if userInitiated || known?.version != manifest.version {
                // 自动检查时，同一个版本只弹一次窗口；之后在顶栏和欢迎页上提示
                UpdateWindowController.shared.show()
            }
        } catch {
            phase = userInitiated ? .failed("检查更新失败：\(Self.describe(error))") : (known.map { .available($0) } ?? .idle)
        }
    }

    func skip(_ m: UpdateManifest) {
        UserDefaults.standard.set(m.version, forKey: Key.skippedVersion)
        phase = .idle
        UpdateWindowController.shared.close()
    }

    /// “以后再说”：关掉窗口，顶栏和欢迎页上继续提示有新版本
    func later() {
        UpdateWindowController.shared.close()
    }

    func dismiss() {
        switch phase {
        case .upToDate, .failed, .checking: phase = .idle
        default: break
        }
        UpdateWindowController.shared.close()
    }

    // MARK: - 下载与验证

    func startUpdate() {
        guard case .available(let m) = phase else { return }
        if let reason = UpdatePackage.installBlocker(for: Bundle.main.bundleURL) { phase = .failed(reason); return }
        if let min = m.minimumSystemVersion, !Self.systemIsAtLeast(min) {
            phase = .failed("XYZ VocalStudio \(m.version) 需要 macOS \(min) 或更高版本。")
            return
        }
        guard let key = Self.infoString("VSUpdatePublicKey") else {
            phase = .failed("这个版本的 XYZ VocalStudio 没有内置签名公钥，不能自动更新。请到下载页面手动下载新版本。")
            return
        }
        phase = .downloading(m, 0)
        var req = URLRequest(url: m.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 60)
        req.setValue("XYZ-VocalStudio/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        let task = URLSession.shared.downloadTask(with: req) { [weak self] tmp, response, error in
            // 临时文件在这个回调返回后就会被删除，先挪走
            let result: Result<URL, Error>
            if let error {
                result = .failure(error)
            } else if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
                result = .failure(UpdateError("服务器返回了错误（HTTP \(status)）。"))
            } else if let tmp {
                let dest = FileManager.default.temporaryDirectory
                    .appendingPathComponent("VocalStudio-update-\(UUID().uuidString).zip")
                do {
                    try FileManager.default.moveItem(at: tmp, to: dest)
                    result = .success(dest)
                } catch {
                    result = .failure(error)
                }
            } else {
                result = .failure(UpdateError("没有收到更新包。"))
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.downloadFinished(result, manifest: m, publicKey: key) }
            }
        }
        progressObservation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let f = progress.fractionCompleted
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, case .downloading(let current, _) = self.phase else { return }
                    self.phase = .downloading(current, f)
                }
            }
        }
        downloadTask = task
        task.resume()
    }

    func cancelDownload() {
        downloadTask?.cancel()
    }

    private func downloadFinished(_ result: Result<URL, Error>, manifest m: UpdateManifest, publicKey: String) {
        progressObservation = nil
        downloadTask = nil
        let zip: URL
        switch result {
        case .failure(let e as URLError) where e.code == .cancelled:
            phase = .available(m)
            return
        case .failure(let e):
            phase = .failed("下载失败：\(Self.describe(e))")
            return
        case .success(let url):
            zip = url
        }
        let target = Bundle.main.bundleURL
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let current = Self.currentVersion
        Task {
            let prepared = await Task.detached(priority: .userInitiated) {
                UpdatePackage.prepare(zip: zip, manifest: m, publicKey: publicKey, target: target,
                                      bundleID: bundleID, currentVersion: current)
            }.value
            try? FileManager.default.removeItem(at: zip)
            switch prepared {
            case .success(let s):
                staged = s.app
                stagingRoot = s.root
                phase = .ready(m)
                // 手头有分离或导出在跑就先不退出：窗口里提示做完再装（退出时也会自动装）
                if quitBlocker?() == nil {
                    installNow()
                } else {
                    UpdateWindowController.shared.show()
                }
            case .failure(let e):
                phase = .failed(e.message)
            }
        }
    }

    // MARK: - 安装

    /// 保存工程、退出 XYZ VocalStudio，退出时换成新版本，再重新打开（接着打开刚才的工程）
    func installNow() {
        guard staged != nil, case .ready(let manifest) = phase else { return }
        guard quitBlocker?() == nil else { return }
        phase = .installing(manifest)
        relaunchAfterInstall = true
        reopenAfterInstall = documentToReopen?()
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    /// 由应用代理的 applicationShouldTerminate 调用。没有待安装的更新、或安装成功时返回 true
    func performPendingInstall() -> Bool {
        guard let app = staged else { return true }
        let target = Bundle.main.bundleURL
        let manifest: UpdateManifest? = {
            switch phase {
            case .installing(let m), .ready(let m): return m
            default: return nil
            }
        }()
        let installed: URL
        do {
            installed = try UpdatePackage.install(app, replacing: target)
        } catch {
            staged = nil
            cleanUpStaging()
            relaunchAfterInstall = false
            phase = .failed("安装 XYZ VocalStudio \(manifest?.version ?? "") 失败：\(error.localizedDescription)")
            UpdateWindowController.shared.show()
            return false
        }
        staged = nil
        cleanUpStaging()
        if relaunchAfterInstall { Self.relaunch(installed, reopening: reopenAfterInstall) }
        return true
    }

    private func cleanUpStaging() {
        if let root = stagingRoot { try? FileManager.default.removeItem(at: root) }
        stagingRoot = nil
    }

    /// 等当前进程退出后重新打开（最多等 30 秒，超时就不打开）；有工程时用新版本打开这个工程
    private static func relaunch(_ app: URL, reopening document: URL?) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let open = document == nil ? "/usr/bin/open \"$0\"" : "/usr/bin/open -a \"$0\" \"$1\""
        let script = "i=0; while kill -0 \(pid) 2>/dev/null && [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done; "
            + "kill -0 \(pid) 2>/dev/null || \(open)"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, app.path] + (document.map { [$0.path] } ?? [])
        // open 会把环境变量带给新打开的应用；调试用的更新地址不能留给新版本
        var env = ProcessInfo.processInfo.environment
        env["VOCALSTUDIO_UPDATE_FEED"] = nil
        env["VOCALSTUDIO_UPDATE_AUTOINSTALL"] = nil
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    private static func systemIsAtLeast(_ version: String) -> Bool {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let current = "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        return !AppVersion.isNewer(version, than: current)
    }

    private static func describe(_ error: Error) -> String {
        if let e = error as? UpdateError { return e.message }
        if let e = error as? URLError {
            switch e.code {
            case .notConnectedToInternet, .networkConnectionLost: return "没有连接到网络。"
            case .timedOut: return "连接超时，请稍后再试。"
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed: return "连不上 GitHub，请检查网络后再试。"
            default: break
            }
        }
        return error.localizedDescription
    }
}

private extension Updater.Phase {
    var isReady: Bool { if case .ready = self { return true } else { return false } }
}

// MARK: - 窗口

@MainActor
final class UpdateWindowController: NSWindowController {
    static let shared = UpdateWindowController()

    private init() {
        let host = NSHostingController(rootView: UpdateView())
        host.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable]
        window.title = "软件更新"
        window.isReleasedWhenClosed = false
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show() {
        if window?.isVisible != true { window?.center() }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

struct UpdateView: View {
    private let updater = Updater.shared
    @AppStorage(Updater.Key.autoCheck) private var autoCheck = true

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
            VStack(alignment: .leading, spacing: 10) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(20)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var content: some View {
        switch updater.phase {
        case .idle, .checking:
            title("正在检查更新…")
            ProgressView().progressViewStyle(.linear)
            HStack {
                Spacer()
                Button("取消") { updater.dismiss() }.buttonStyle(.soft)
            }
        case .upToDate:
            title("XYZ VocalStudio 已是最新版本")
            secondary("当前版本 \(Updater.currentVersion)。")
            autoCheckToggle
            HStack {
                Spacer()
                Button("好") { updater.dismiss() }.buttonStyle(.accent).keyboardShortcut(.defaultAction)
            }
        case .available(let m):
            title("XYZ VocalStudio \(m.version) 可用")
            secondary("你现在用的是 \(Updater.currentVersion)。点“立即更新”后会下载新版本，保存工程，自动替换并重新打开，接着打开刚才的工程。")
            notes(m)
            autoCheckToggle
            HStack {
                Button("跳过这个版本") { updater.skip(m) }.buttonStyle(.soft)
                Spacer()
                Button("以后再说") { updater.later() }.buttonStyle(.soft)
                Button("立即更新") { updater.startUpdate() }.buttonStyle(.accent).keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        case .downloading(let m, let fraction):
            title("正在下载 XYZ VocalStudio \(m.version)…")
            ProgressView(value: fraction).tint(Color.vocalAccent)
            if let size = m.size {
                secondary("\(Self.megabytes(Double(size) * fraction)) / \(Self.megabytes(Double(size)))")
            }
            HStack {
                Spacer()
                Button("取消") { updater.cancelDownload() }.buttonStyle(.soft)
            }
        case .ready(let m):
            let blocker = updater.quitBlocker?()
            title("XYZ VocalStudio \(m.version) 已经下载好了")
            if let blocker {
                secondary("现在\(blocker)，做完以后再点“安装并重新打开”。也可以先不管，退出 XYZ VocalStudio 时会自动换成新版本。")
            } else {
                secondary("退出 XYZ VocalStudio 时会自动换成新版本。也可以现在就安装并重新打开（会先保存工程）。")
            }
            HStack {
                Spacer()
                Button("稍后") { UpdateWindowController.shared.close() }.buttonStyle(.soft)
                Button("安装并重新打开") { updater.installNow() }
                    .buttonStyle(.accent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(blocker != nil)
            }
        case .installing(let m):
            title("正在安装 XYZ VocalStudio \(m.version)…")
            ProgressView().progressViewStyle(.linear)
            secondary("XYZ VocalStudio 会自动退出并重新打开。")
        case .failed(let message):
            title("无法完成更新")
            secondary(message).textSelection(.enabled)
            HStack {
                if let page = Updater.releasesPage {
                    Button("打开下载页面") { NSWorkspace.shared.open(page) }.buttonStyle(.soft)
                }
                Spacer()
                Button("好") { updater.dismiss() }.buttonStyle(.accent).keyboardShortcut(.defaultAction)
            }
        }
    }

    private var autoCheckToggle: some View {
        Toggle("每天自动检查更新", isOn: $autoCheck)
            .toggleStyle(.accentSwitch)
            .controlSize(.small)
            .font(.system(size: 12))
    }

    private func title(_ s: String) -> some View {
        Text(s).font(.system(size: 15, weight: .semibold))
    }

    @ViewBuilder
    private func notes(_ m: UpdateManifest) -> some View {
        let text = ReleaseNotes.plainText(m.notes ?? "")
        if !text.isEmpty {
            ScrollView {
                Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                        ?? AttributedString(text))
                    .font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .frame(maxHeight: 200)
            .fixedSize(horizontal: false, vertical: true)
            .background(RoundedRectangle(cornerRadius: VocalStyle.radiusMedium, style: .continuous).fill(VocalStyle.well))
        }
    }

    private func secondary(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func megabytes(_ bytes: Double) -> String {
        String(format: "%.1f MB", bytes / 1_048_576)
    }
}

/// 顶栏和欢迎页上的“有新版本”小胶囊：点了打开更新窗口
struct UpdateAvailableBadge: View {
    let version: String
    @State private var hover = false

    var body: some View {
        Button { Updater.shared.showPending() } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                Text("新版本 \(version)")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(Color.vocalAccent)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(Capsule().fill(Color.vocalAccent.opacity(hover ? 0.20 : 0.13)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("XYZ VocalStudio \(version) 可用，点这里更新")
    }
}
