import SwiftUI
import AppKit

// 程序入口（总负责人维护）。正常启动走 SwiftUI；带 --snapshot 参数时只把某个视图渲染成 PNG 后退出，
// 用于在没有人看屏幕的情况下检查界面：
//   VocalStudio --snapshot out.png --view main [--project /path/x.vocalstudio] [--size 1400x900] [--wait 2]
// --view 的名字在 DebugViews 的注册表里（D/E/F 各自在 DebugViews+D/E/F.swift 里登记自己的视图和准备函数）。

@main
enum Entry {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            MainActor.assumeIsolated { SnapshotRunner.run(args: args, output: args[i + 1]) }
            return
        }
        VocalStudioApp.main()
    }
}

/// 调试视图注册表：名字 → (准备 AppState 的函数, 生成视图的函数)
struct DebugViewEntry {
    var prepare: @MainActor (AppState) -> Void = { _ in }
    var make: @MainActor (AppState) -> AnyView
}

@MainActor
enum DebugViews {
    static var all: [String: DebugViewEntry] {
        var r: [String: DebugViewEntry] = [:]
        for (k, v) in d { r[k] = v }
        for (k, v) in e { r[k] = v }
        for (k, v) in f { r[k] = v }
        return r
    }
}

@MainActor
enum SnapshotRunner {
    static func value(_ flag: String, _ args: [String]) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static func spin(_ seconds: Double) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
    }

    static func run(args: [String], output: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let name = value("--view", args) ?? "main"
        var width: CGFloat = 1400, height: CGFloat = 900
        if let s = value("--size", args) {
            let p = s.split(separator: "x").compactMap { Double($0) }
            if p.count == 2 { width = p[0]; height = p[1] }
        }
        let wait = Double(value("--wait", args) ?? "1.5") ?? 1.5
        let state = AppState()
        if let proj = value("--project", args) {
            state.openProject(url: URL(fileURLWithPath: proj))
            let deadline = Date().addingTimeInterval(120)
            while (state.project == nil || state.busy != nil) && Date() < deadline && state.errorMessage == nil {
                spin(0.1)
            }
            if let err = state.errorMessage { FileHandle.standardError.write("snapshot: 打开工程出错：\(err)\n".data(using: .utf8)!) }
        }
        guard let entry = DebugViews.all[name] else {
            FileHandle.standardError.write("snapshot: 没有名为 \(name) 的视图。可用：\(DebugViews.all.keys.sorted().joined(separator: ", "))\n".data(using: .utf8)!)
            exit(2)
        }
        entry.prepare(state)
        if args.contains("--dark") { app.appearance = NSAppearance(named: .darkAqua) } else { app.appearance = NSAppearance(named: .aqua) }
        let hosting = NSHostingView(rootView: entry.make(state).frame(width: width, height: height))
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderFrontRegardless()
        spin(wait)
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { exit(3) }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { exit(4) }
        do {
            try png.write(to: URL(fileURLWithPath: output))
            print("snapshot: 已保存 \(output)")
        } catch {
            FileHandle.standardError.write("snapshot: 写文件失败 \(error)\n".data(using: .utf8)!)
            exit(5)
        }
        window.orderOut(nil)
        exit(0)
    }
}
