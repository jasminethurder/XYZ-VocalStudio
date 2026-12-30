import SwiftUI
import AppKit
import VocalCore

// 【D 负责】应用入口、菜单命令、快捷键。
// 注意：程序入口是 Entry.swift 里的 @main（为了支持 --snapshot 调试截图），这里不要加 @main。

struct VocalStudioApp: App {
    @NSApplicationDelegateAdaptor(VocalStudioAppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("XYZ VocalStudio", id: "main") {
            ContentView(state: appDelegate.state)
                .frame(minWidth: 1180, minHeight: 740)
        }
        .defaultSize(width: 1440, height: 900)
        .commands { VocalStudioCommands(state: appDelegate.state) }
    }
}

/// 应用代理：持有唯一的 AppState；处理退出前保存、从 Finder 打开文件、关窗即退出
@MainActor
final class VocalStudioAppDelegate: NSObject, NSApplicationDelegate {
    let state = AppState()
    private var keyMonitor: Any?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // 直接运行可执行文件（不是 .app）时也要有 Dock 图标和菜单栏
        NSApp.setActivationPolicy(.regular)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        keyMonitor = GlobalKeyShortcuts.install(state: state)
        let state = state
        // 正在分离/导出时不自动退出去装更新；装完重新打开时接着打开当前的工程
        Updater.shared.quitBlocker = { state.singing?.active == true ? "正在录音，请先停止并保存。" : Updater.busyReason(state.busy) }
        Updater.shared.documentToReopen = { state.hasProject ? state.projectURL : nil }
        Updater.shared.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// 有下载好的更新时，退出前换成新版本（换不成功就不退出，更新窗口里说明原因）
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Updater.shared.performPendingInstall() ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        state.prepareForQuit()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        guard state.singing == nil else { state.showNotice("请先退出录音室再打开其他文件。"); return }
        // 正在分离/导出时从 Finder 打开别的文件：不要悄悄取消当前任务
        if let busy = state.busy {
            state.showNotice("现在正在处理（\(busy.title.trimmingCharacters(in: CharacterSet(charactersIn: "…")))），"
                + "请等它完成或点“取消”以后，再打开“\(url.lastPathComponent)”。")
            return
        }
        state.openURL(url)
    }
}

/// 菜单栏命令。单字母/空格快捷键不放在菜单里（否则在输入框里打字也会触发），由 GlobalKeyShortcuts 处理。
struct VocalStudioCommands: Commands {
    let state: AppState

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("检查更新…") { Task { await Updater.shared.check(userInitiated: true) } }
        }
        CommandGroup(replacing: .newItem) {
            Group {
                Button("开始唱歌…") { state.openSingingRoom() }
                    .disabled(state.hasProject)
                Button("打开录音或工程…") { state.showOpenPanel() }
                    .keyboardShortcut("o")
                Divider()
                Button("导入带伴奏的录音（自动分离）…") { state.showImportPanel(containsBacking: true) }
                    .disabled(!state.separationAvailable)
                Button("导入人声录音…") { state.showImportPanel(containsBacking: false) }
                Button("分别导入人声和伴奏…") { state.showSeparateTracksPanel() }
                Button("打开工程…") { state.showOpenProjectPanel() }
            }
            .disabled(state.busy != nil || state.singing != nil)
        }
        CommandGroup(replacing: .saveItem) {
            Button("保存") { state.saveProject() }
                .keyboardShortcut("s")
                .disabled(!state.hasProject)
            Button("导出…") { state.showingExport = true }
                .keyboardShortcut("e")
                .disabled(!state.hasProject || state.busy != nil)
            Divider()
            Button("在 Finder 中显示工程") { state.revealProjectInFinder() }
                .disabled(!state.hasProject)
            Button("关闭工程") { state.closeProject() }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(!state.hasProject || state.busy != nil)
        }
        CommandGroup(replacing: .undoRedo) {
            // 正在输入框里打字时 ⌘Z 撤销的是文字，不能去撤销工程里的修改
            Button("撤销") {
                if let um = GlobalKeyShortcuts.textUndoManager() { if um.canUndo { um.undo() } } else { state.undo() }
            }
                .keyboardShortcut("z")
                .disabled(!state.canUndo)
            Button("重做") {
                if let um = GlobalKeyShortcuts.textUndoManager() { if um.canRedo { um.redo() } } else { state.redo() }
            }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!state.canRedo)
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("全选音符　⌘A") { state.selectAllNotes() }
                .disabled(!state.hasProject)
            Button("选中的音恢复自动　⌫") { state.resetSelectedNotes() }
                .disabled(state.selectedNoteIDs.isEmpty)
            Button("选中的音不修 / 恢复修音") { state.toggleBypassSelectedNotes() }
                .disabled(state.selectedNoteIDs.isEmpty)
        }
        CommandMenu("播放") {
            Button(state.transport.isPlaying ? "暂停　空格" : "播放　空格") { state.togglePlay() }
                .disabled(!state.hasProject)
            Button("回到开头　Home") { state.seekToStart() }
                .disabled(!state.hasProject)
            Divider()
            Toggle("循环播放　L", isOn: Binding(get: { state.transport.loopEnabled }, set: { state.setLoopEnabled($0) }))
                .disabled(!state.hasProject)
            Toggle("播放时画面跟随", isOn: Binding(get: { state.transport.followPlayhead }, set: { state.transport.followPlayhead = $0 }))
            Divider()
            Button(state.abMode == .processed ? "切到原声对比　B" : "切回处理后　B") { state.toggleAB() }
                .disabled(!state.hasProject)
            Toggle("人声静音", isOn: Binding(get: { state.vocalMuted }, set: { state.vocalMuted = $0 }))
                .disabled(!state.hasProject)
            Toggle("伴奏静音", isOn: Binding(get: { state.backingMuted }, set: { state.backingMuted = $0 }))
                .disabled(!state.hasProject || state.backing == nil)
        }
        CommandMenu("剪辑") {
            Button("在播放头处拆分") { state.splitClip() }
                .keyboardShortcut("b")
                .disabled(!state.canSplitAtPlayhead || state.busy != nil)
            Button("删除选中的片段　⌫") { state.deleteSelectedClips() }
                .disabled(!state.canDeleteSelectedClips)
            Button("只保留选中的片段") { state.keepOnlySelectedClips() }
                .disabled(state.selectedClipIndices.isEmpty || state.selectedClipIndices.count >= state.timelineClips.count)
            Divider()
            Button("恢复选中的删掉部分") {
                if let g = state.selectedGap { state.restoreGap(at: g.start + g.duration / 2) }
            }
                .disabled(state.selectedGap == nil)
            Button("恢复整段（取消所有剪辑）") { state.restoreAllClips() }
                .disabled(!state.isTimelineEdited)
        }
    }
}

/// 全局单键快捷键：空格 播放/暂停、L 循环、B A/B、Home 回到开头、⌘A 全选音符；
/// 剪辑轨上选着片段时 Delete 删除片段、Esc 取消选择（没选片段时这两个键交给音高编辑器）。
/// 正在输入框里打字时不拦截；有弹窗（导出面板等）时也不拦截。
@MainActor
enum GlobalKeyShortcuts {
    static func install(state: AppState) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak state] event in
            guard let state else { return event }
            return handle(event, state: state) ? nil : event
        }
    }

    /// 正在输入框里打字时，输入框自己的撤销管理器（菜单的 ⌘Z 转给它）
    static func textUndoManager() -> UndoManager? {
        guard let w = NSApp.keyWindow, isEditingText(in: w) else { return nil }
        return w.firstResponder?.undoManager
    }

    static func isEditingText(in window: NSWindow?) -> Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder is NSText { return true }               // 输入框的字段编辑器 / 文本视图
        if let tf = responder as? NSTextField, tf.isEditable { return true }
        return false
    }

    /// 返回 true 表示已处理（吞掉这个按键）
    static func handle(_ event: NSEvent, state: AppState) -> Bool {
        guard let window = event.window, window.isKeyWindow, window.attachedSheet == nil, !(window is NSPanel),
              window.sheetParent == nil else { return false }
        guard state.busy == nil, state.pendingImportURL == nil, !state.showingExport else { return false }
        if isEditingText(in: window) { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if mods == .command && key == "a" {
            guard state.hasProject, state.centerView == .pitchEditor else { return false }
            state.selectAllNotes()
            return true
        }
        guard mods.isEmpty, state.hasProject else { return false }
        switch event.keyCode {
        case 49:            // 空格
            if event.isARepeat { return true }
            state.togglePlay()
            return true
        case 115:           // Home
            state.seekToStart()
            return true
        case 51, 117:       // Delete / 向前删除：选着剪辑轨上的片段时删片段（否则交给音高编辑器：选中的音恢复自动）
            guard !state.selectedClipIndices.isEmpty else { return false }
            if event.isARepeat { return true }
            state.deleteSelectedClips()
            return true
        case 53:            // Esc：取消剪辑轨上的选择
            guard !state.selectedClipIndices.isEmpty || state.selectedGapTime != nil else { return false }
            state.clearTimelineSelection()
            return true
        default:
            break
        }
        switch key {
        case "l":
            if event.isARepeat { return true }
            state.toggleLoop()
            return true
        case "b":
            if event.isARepeat { return true }
            state.toggleAB()
            return true
        default:
            return false
        }
    }
}
