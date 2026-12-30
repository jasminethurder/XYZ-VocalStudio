import SwiftUI
import AppKit
import VocalCore

// 【D 负责】欢迎页（没有打开工程时）：拖放区 + 四个入口 + 最近工程。

struct WelcomeView: View {
    @Bindable var state: AppState
    var dropTargeted: Bool

    var body: some View {
        GeometryReader { g in
            ScrollView(.vertical) {
                VStack(spacing: 22) {
                    header
                    WelcomeSteps()
                        .frame(width: 952)
                    HStack(alignment: .top, spacing: 22) {
                        VStack(spacing: 14) {
                            Button { state.openSingingRoom() } label: {
                                HStack(spacing: 16) {
                                    Image(systemName: "music.mic").font(.system(size: 28, weight: .medium))
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("开始唱歌").font(.system(size: 18, weight: .bold))
                                        Text("找伴奏、跟着歌词录音，唱完直接修音混音").font(.system(size: 12))
                                    }
                                    Spacer()
                                    Image(systemName: "arrow.right").font(.system(size: 17, weight: .medium))
                                }
                                .padding(.horizontal, 24).frame(height: 80)
                                .foregroundStyle(.white)
                                .background(VocalStyle.accentGradient, in: RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                            WelcomeDropZone(targeted: dropTargeted) { state.showOpenPanel() }
                            actionGrid
                            if state.separationChecked && !state.separationAvailable {
                                separationNotice
                            }
                        }
                        .frame(width: 600)
                        RecentProjectsPanel(state: state)
                            .frame(width: 330)
                    }
                }
                .padding(.vertical, 30)
                .padding(.horizontal, 30)
                .frame(maxWidth: .infinity, minHeight: g.size.height)
            }
        }
        .background(
            LinearGradient(colors: [Color.vocalAccent.opacity(0.07), Color.clear],
                           startPoint: .top, endPoint: .center)
        )
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(LinearGradient(colors: [Color.vocalAccent, Color.vocalAccentDeep],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "waveform.and.mic")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 56, height: 56)
            .shadow(color: Color.vocalAccent.opacity(0.35), radius: 10, y: 4)
            VStack(alignment: .leading, spacing: 4) {
                Text("XYZ VocalStudio")
                    .font(.system(size: 26, weight: .bold))
                Text("给自己的翻唱修音、调音色、加混响，让歌声更好听")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if let v = Updater.shared.pendingVersion {
                UpdateAvailableBadge(version: v)
            } else {
                Button { Task { await Updater.shared.check(userInitiated: true) } } label: {
                    Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(SoftButtonStyle(height: 24, horizontalPadding: 10))
                .foregroundStyle(.secondary)
                .help("检查有没有新版本（当前 \(Updater.currentVersion)）")
            }
        }
        .frame(width: 952, alignment: .leading)
    }

    private var actionGrid: some View {
        let cols = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
        return LazyVGrid(columns: cols, spacing: 12) {
            WelcomeActionCard(systemImage: "music.mic", title: "打开录音（带伴奏）",
                              subtitle: state.separationAvailable || !state.separationChecked
                                ? "人声和伴奏混在一起，自动分离" : "需要人声分离引擎（暂不可用）") {
                state.showImportPanel(containsBacking: true)
            }
            .disabled(!state.separationAvailable)
            WelcomeActionCard(systemImage: "mic", title: "只有人声",
                              subtitle: "清唱、干声或分离好的人声") {
                state.showImportPanel(containsBacking: false)
            }
            WelcomeActionCard(systemImage: "square.stack.3d.up", title: "分别导入人声和伴奏",
                              subtitle: "已经有分开的两个文件") {
                state.showSeparateTracksPanel()
            }
            WelcomeActionCard(systemImage: "folder", title: "打开工程",
                              subtitle: "继续上次没做完的 .vocalstudio") {
                state.showOpenProjectPanel()
            }
        }
    }

    private var separationNotice: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 15))
            VStack(alignment: .leading, spacing: 3) {
                Text("没有找到人声分离引擎")
                    .font(.system(size: 12, weight: .semibold))
                Text("这台电脑上暂时不能把伴奏自动分开。清唱/干声录音请用“只有人声”；如果已经有分开的人声和伴奏，用“分别导入人声和伴奏”。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.25)))
    }
}

/// 三步说明：拖入录音 → 修音 / 调音色 / 加混响 → 导出
struct WelcomeSteps: View {
    static let steps: [(icon: String, title: String, detail: String)] = [
        ("music.mic", "唱歌或拖入录音", "跟着伴奏录歌，也能直接打开已有的录音"),
        ("wand.and.stars", "修音 · 调音色 · 加混响", "选个预设就有效果，想细调再动参数"),
        ("square.and.arrow.up", "导出", "存成 WAV 或 M4A，响度自动调好"),
    ]

    var body: some View {
        HStack(spacing: 10) {
            ForEach(Array(Self.steps.enumerated()), id: \.offset) { i, step in
                if i > 0 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                WelcomeStepCard(number: i + 1, systemImage: step.icon, title: step.title, detail: step.detail)
                    .frame(maxHeight: .infinity)
            }
        }
        .fixedSize(horizontal: false, vertical: true)   // 三张卡片一样高
    }
}

struct WelcomeStepCard: View {
    let number: Int
    let systemImage: String
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(Color.vocalAccent)
                Text("\(number)")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
            .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.vocalAccent)
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                }
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 11).fill(Color.vocalAccent.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.vocalAccent.opacity(0.18)))
        .accessibilityElement(children: .combine)
    }
}

/// 大面积拖放区
struct WelcomeDropZone: View {
    var targeted: Bool
    let onClick: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: onClick) {
            VStack(spacing: 12) {
                Image(systemName: targeted ? "tray.and.arrow.down.fill" : "waveform.badge.plus")
                    .font(.system(size: 46, weight: .light))
                    .foregroundStyle(Color.vocalAccent)
                    .symbolRenderingMode(.hierarchical)
                Text(targeted ? "松手就开始" : "把唱歌录音拖到这里")
                    .font(.system(size: 19, weight: .semibold))
                Text("WAV、AIFF、M4A、MP3、FLAC 都可以；拖入 .vocalstudio 工程会直接打开")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text("或者点这里选择文件")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.vocalAccent)
                    .padding(.top, 2)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 154)
            .background(RoundedRectangle(cornerRadius: 16)
                .fill(targeted ? Color.vocalAccent.opacity(0.12) : Color.primary.opacity(hover ? 0.045 : 0.025)))
            .overlay(RoundedRectangle(cornerRadius: 16)
                .strokeBorder(targeted ? Color.vocalAccent : Color.primary.opacity(0.18),
                              style: StrokeStyle(lineWidth: targeted ? 2.5 : 1.5, dash: [8, 6])))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: targeted)
    }
}

struct WelcomeActionCard: View {
    let systemImage: String
    let title: String
    let subtitle: String
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(enabled ? Color.vocalAccent : Color.secondary)
                    .frame(width: 38, height: 38)
                    .background(RoundedRectangle(cornerRadius: 9).fill((enabled ? Color.vocalAccent : Color.secondary).opacity(0.13)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(enabled ? Color.primary : Color.secondary)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(height: 62)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(VocalStyle.cardFill)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.vocalAccent.opacity(hover && enabled ? 0.05 : 0))))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(hover && enabled ? Color.vocalAccent.opacity(0.5) : VocalStyle.cardStroke))
            .shadow(color: .black.opacity(0.04), radius: 2, y: 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// 最近的工程
struct RecentProjectsPanel: View {
    @Bindable var state: AppState

    var body: some View {
        let items = state.recentProjects
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("我的作品 · 最近工程")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button {
                    NSWorkspace.shared.open(ensureProjectsDirectory())
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("在 Finder 中打开工程文件夹")
            }
            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 26))
                        .foregroundStyle(.tertiary)
                    Text("还没有工程")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("导入一段录音后，会自动建好工程放在这里，下次点一下就能接着做。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
                .padding(.horizontal, 14)
            } else {
                ScrollView(.vertical) {
                    VStack(spacing: 2) {
                        ForEach(items, id: \.path) { url in
                            RecentProjectRow(url: url) { state.openProject(url: url) }
                                .contextMenu {
                                    Button("打开") { state.openProject(url: url) }
                                    Button("在 Finder 中显示") { state.revealInFinder(url) }
                                    Divider()
                                    Button("从列表中移除") { state.removeRecent(url) }
                                }
                        }
                    }
                }
                .scrollIndicators(.automatic)
            }
            Spacer(minLength: 0)
            Text("工程默认保存在：音乐 › XYZ VocalStudio")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .frame(height: 398, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(VocalStyle.cardFill))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(VocalStyle.cardStroke))
        .shadow(color: .black.opacity(0.04), radius: 2, y: 1)
    }

    private func ensureProjectsDirectory() -> URL {
        let dir = state.projectsDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

struct RecentProjectRow: View {
    let url: URL
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Color.vocalAccent.opacity(0.85))
                VStack(alignment: .leading, spacing: 2) {
                    Text(url.deletingPathExtension().lastPathComponent)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(Self.modifiedText(url))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if hover {
                    Image(systemName: "arrow.right.circle")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(hover ? 0.07 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(url.path)
    }

    static func modifiedText(_ url: URL) -> String {
        let json = url.appendingPathComponent("project.json")
        let attrs = (try? FileManager.default.attributesOfItem(atPath: json.path))
            ?? (try? FileManager.default.attributesOfItem(atPath: url.path))
        guard let date = attrs?[.modificationDate] as? Date else { return url.deletingLastPathComponent().path }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.doesRelativeDateFormatting = true
        f.dateStyle = .medium
        f.timeStyle = .short
        return "上次修改：" + f.string(from: date)
    }
}
