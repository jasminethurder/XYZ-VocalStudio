import SwiftUI
import AppKit
import VocalCore

struct SingingView: View {
    @Bindable var state: AppState
    @Bindable var room: SingingRoom
    @State private var filter = ""
    @State private var trash: LocalBacking?
    @FocusState private var searching: Bool

    var body: some View {
        ZStack {
            Color(red: 0.066, green: 0.065, blue: 0.088)
            RadialGradient(colors: [Color.vocalAccent.opacity(0.19), .clear], center: .top,
                           startRadius: 0, endRadius: 670)
            RadialGradient(colors: [Color.indigo.opacity(0.14), .clear], center: .trailing,
                           startRadius: 0, endRadius: 640)
            Group {
                if room.draft == nil { library } else { RecordingStage(state: state, room: room) }
            }
            .disabled(!room.loading.isEmpty || state.busy != nil)
            if !room.loading.isEmpty {
                Color.black.opacity(0.55)
                VStack(spacing: 18) {
                    if let percent = room.downloadPercent, percent > 0 {
                        ProgressView(value: Double(percent), total: 100).progressViewStyle(.linear).frame(width: 238)
                        Text("\(room.loading) \(percent)%").font(.headline).monospacedDigit()
                    } else {
                        ProgressView().controlSize(.small)
                        Text(room.loading).font(.headline)
                    }
                    Button("取消") { room.cancel() }.buttonStyle(SoftButtonStyle())
                }
                .padding(32)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            }
        }
        .confirmationDialog("将这份伴奏移到废纸篓？原始文件和录音草稿会保留。", isPresented: Binding(
            get: { trash != nil }, set: { if !$0 { trash = nil } }), titleVisibility: .visible, presenting: trash) { item in
                Button("移到废纸篓", role: .destructive) { room.removeLocal(item) }
                Button("取消", role: .cancel) {}
            }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .alert("录音室", isPresented: Binding(get: { room.error != nil }, set: { if !$0 { room.error = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(room.error ?? "") }
    }

    private var library: some View {
        VStack(spacing: 24) {
            HStack(spacing: 18) {
                Button { room.shutdown(); state.singing = nil } label: { Label("首页", systemImage: "chevron.left") }
                    .buttonStyle(SoftButtonStyle(height: 32))
                Label("录音室", systemImage: "waveform.and.mic")
                    .font(.system(size: 21, weight: .bold))
                Spacer()
                HStack(spacing: 4) {
                    ForEach(SingingRoom.Shelf.allCases, id: \.self) { tab in
                        Button { room.shelf = tab } label: {
                            Text(tab.rawValue)
                                .font(.system(size: 13, weight: .semibold))
                                .padding(.horizontal, 18).frame(height: 32)
                                .background(.white.opacity(room.shelf == tab ? 0.15 : 0), in: Capsule())
                                .foregroundStyle(.white.opacity(room.shelf == tab ? 1 : 0.65))
                                .contentShape(Capsule())
                        }.buttonStyle(.plain).accessibilityAddTraits(tab == room.shelf ? .isSelected : [])
                    }
                }.padding(4).background(.white.opacity(0.045), in: Capsule())
            }
            HStack(alignment: .top, spacing: 26) {
                VStack(alignment: .leading, spacing: 19) {
                    if room.shelf == .online {
                        HStack(alignment: .center) {
                            Text("今天想唱什么？").font(.system(size: 29, weight: .bold))
                            Spacer()
                            Picker("搜索类型", selection: $room.searchOriginals) {
                                Text("找免费原曲").tag(true)
                                Text("找现成伴奏").tag(false)
                            }.labelsHidden().pickerStyle(.segmented).frame(width: 208)
                                .onChange(of: room.searchOriginals) {
                                    if room.searched { search() }
                                }
                        }
                        searchBar
                        if room.searched {
                            HStack(spacing: 12) {
                                Text(room.extractionResults ? "可提取版本  ·  \(room.results.count)" : "伴奏  ·  \(room.results.count)").font(.headline)
                                if !room.resultNote.isEmpty {
                                    Text(room.resultNote).font(.callout).foregroundStyle(.orange).lineLimit(2)
                                }
                                Spacer()
                            }
                            shelfContent
                        } else if !room.local.isEmpty {
                            HStack {
                                Text("最近提取").font(.headline)
                                Spacer()
                                Button("全部伴奏  ›") { room.shelf = .library }.buttonStyle(.plain).foregroundStyle(.secondary)
                            }.padding(.top, 6)
                            localList(Array(room.local.prefix(4)))
                        } else {
                            empty("music.note.list", "输入歌名和歌手，匹配免费版本",
                                  "选好版本并提取，伴奏和同步歌词会保存到本地曲库。")
                        }
                    } else if room.shelf == .library {
                        HStack {
                            Text("本地曲库").font(.system(size: 27, weight: .bold))
                            Text("\(room.local.count) 首").foregroundStyle(.secondary)
                            Spacer()
                            Button { reveal(room.libraryRoot) } label: { Label("打开文件夹", systemImage: "folder") }
                                .buttonStyle(SoftButtonStyle())
                        }
                        HStack(spacing: 12) {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField("筛选歌曲、歌手或和声版本", text: $filter).textFieldStyle(.plain).font(.title3)
                            if !filter.isEmpty { Button { filter = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain) }
                        }.padding(15).background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                        let matches = room.local.filter { item in
                            filter.isEmpty || [item.title, item.song?.artist ?? "", item.mode.label].joined(separator: " ").localizedCaseInsensitiveContains(filter)
                        }
                        if matches.isEmpty {
                            empty("music.note.house", filter.isEmpty ? "还没有本地伴奏" : "未找到匹配的伴奏",
                                  filter.isEmpty ? "在线找歌或导入原曲，提取后自动保存。" : "试试其他关键词。")
                        } else { localList(matches) }
                    } else {
                        HStack {
                            Text(room.shelf.rawValue).font(.system(size: 27, weight: .bold))
                            Spacer()
                            if room.shelf == .drafts {
                                Button { reveal(room.root) } label: { Label("打开草稿文件夹", systemImage: "folder") }
                                    .buttonStyle(SoftButtonStyle())
                            }
                        }
                        shelfContent
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                extractionPanel
            }
            HStack {
                Text("音源来自网易云音乐和伴奏之家，歌词来自网易云音乐或 LRCLIB。请使用有权录制和混音的音乐。")
                Spacer()
                Label("音频在本机处理", systemImage: "lock")
            }.font(.system(size: 11)).foregroundStyle(.white.opacity(0.60))
        }
        .frame(maxWidth: 1160).padding(.horizontal, 42).padding(.vertical, 30)
    }

    private func search() {
        room.search(extract: room.searchOriginals && room.linkID == nil)
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(.secondary)
            TextField(room.searchOriginals ? "歌名 + 歌手，例如 玻璃 + 汤令山" : "歌名、歌手或伴奏之家曲目链接", text: $room.query)
                .textFieldStyle(.plain).font(.system(size: 16)).focused($searching)
                .onSubmit { search() }
                .onChange(of: room.query) {
                    if room.searchedKey != SongQuery(room.query).text { room.searched = false }
                }
            if !room.query.isEmpty {
                Button { room.query = ""; room.results = []; room.searched = false; searching = true } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain).help("清除搜索")
            }
            Button(room.linkID == nil ? (room.searchOriginals ? "搜索原曲" : "搜索伴奏") : "载入试听版") { search() }
                .buttonStyle(AccentButtonStyle(height: 38, horizontalPadding: 22))
                .disabled(room.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.leading, 18).padding(.trailing, 9).frame(height: 58)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(searching ? Color.vocalAccent : .white.opacity(0.13)))
    }

    private var extractionPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("AI 伴奏提取", systemImage: "sparkles").font(.system(size: 18, weight: .bold))
            ForEach(BackingMode.allCases, id: \.self) { mode in
                let chosen = room.backingMode == mode
                Button { room.backingMode = mode } label: {
                    HStack(spacing: 12) {
                        Image(systemName: mode.symbol).font(.system(size: 19)).frame(width: 26)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(mode.label).font(.system(size: 14, weight: .semibold))
                            Text(mode == .instrumental ? "去除主唱和背景人声" : "去除主唱，尽量留下伴唱")
                                .font(.callout).foregroundStyle(.white.opacity(0.7))
                        }
                        Spacer(minLength: 0)
                        Image(systemName: chosen ? "checkmark.circle.fill" : "circle").font(.title3)
                            .foregroundStyle(chosen ? Color.studioBlue : .white.opacity(0.45))
                    }.padding(14)
                        .background(chosen ? Color.vocalAccent.opacity(0.18) : .white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(chosen ? Color.studioBlue.opacity(0.85) : .clear))
                }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
            }
            Text(!state.separationAvailable ? "请先安装本机 Demucs 分离引擎。" :
                    room.backingMode == .harmony && !SeparationEngine.karaokeInstalled ? "首次使用需下载约 87 MB 的和声模型和运行库。" :
                    "\(room.backingMode.model)  ·  提取后自动保存至本地曲库")
                .foregroundStyle(.secondary).font(.callout).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
            Divider().padding(.vertical, 4)
            Text("本地导入").font(.headline)
            localButton("从原曲提取", "使用上方选择的版本", "waveform.badge.minus") { room.chooseAudio(extract: true) }
                .disabled(!state.separationAvailable).opacity(state.separationAvailable ? 1 : 0.5)
            localButton("导入现成伴奏", "也可以直接拖入音频", "folder.badge.plus") { room.chooseAudio(extract: false) }
            Spacer(minLength: 0)
            if room.shelf == .online && !room.searchOriginals {
                Text("伴奏之家的网页试听版带有水印，完整版本请在原站获取。")
                    .font(.callout).foregroundStyle(.secondary).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(22).frame(width: 304)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.085)))
    }

    private func reveal(_ directory: URL) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(directory)
        } catch { room.error = error.localizedDescription }
    }

    private func localList(_ list: [LocalBacking]) -> some View {
        ScrollView {
            LazyVStack(spacing: 9) {
                ForEach(list) { item in
                    HStack(spacing: 14) {
                        let shade: Color = item.mode == .harmony ? .mint : .studioBlue
                        Image(systemName: item.mode.symbol).font(.system(size: 21)).foregroundStyle(shade)
                            .frame(width: 48, height: 48).background(shade.opacity(0.13), in: RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                            HStack(spacing: 8) {
                                Text(item.mode.label).foregroundStyle(shade)
                                Text(item.song?.artist ?? "本地导入").lineLimit(1)
                                Text(TimeFormat.clock(item.duration)).monospacedDigit()
                            }.font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        StudioWaveform(values: item.waveform, progress: 1, tint: shade)
                            .frame(minWidth: 40, maxWidth: 120, minHeight: 28, maxHeight: 28).opacity(0.7).layoutPriority(-1)
                        Button { room.openLocal(item, preview: true) } label: { Image(systemName: "play.fill") }
                            .buttonStyle(SoftButtonStyle(height: 32)).help("试听伴奏")
                        Button("开唱") { room.openLocal(item) }.buttonStyle(AccentButtonStyle(height: 32, horizontalPadding: 15))
                        Menu {
                            let reference = item.directory(in: room.libraryRoot).appendingPathComponent(TimingReference.audioName)
                            if FileManager.default.fileExists(atPath: reference.path) {
                                Button("在访达中显示参考人声") { NSWorkspace.shared.activateFileViewerSelecting([reference]) }
                            }
                            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([item.file(in: room.libraryRoot)]) }
                            if let song = item.song { Link("查看歌曲来源", destination: song.page) }
                            Divider()
                            Button("移到废纸篓", role: .destructive) { trash = item }
                        } label: { Image(systemName: "ellipsis") }.menuIndicator(.hidden).menuStyle(.borderlessButton).frame(width: 20)
                    }.padding(.horizontal, 15).frame(height: 80)
                        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }

    @ViewBuilder private var shelfContent: some View {
        if room.shelf == .drafts {
            if room.drafts.isEmpty {
                empty("clock", "还没有录音", "每次停录都会保存草稿，下次可以接着唱。")
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(room.drafts, id: \.folder) { item in
                            HStack(spacing: 14) {
                                Image(systemName: "waveform").foregroundStyle(Color.vocalAccent)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.draft.title).font(.headline).lineLimit(1)
                                    Text("\(item.draft.versions) 个版本  ·  \(TimeFormat.clock(item.draft.duration))").foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("继续录音") { room.restore(item.folder) }.buttonStyle(SoftButtonStyle())
                            }.padding(14).background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
        } else {
            let online = room.shelf == .online
            let items = online ? room.results : room.favorites
            if items.isEmpty {
                if !online { empty("heart", "还没有收藏", "点搜索结果旁的爱心，保存喜欢的版本。") }
                else if room.searched {
                    empty("magnifyingglass", room.extractionResults ? "没有可用于提取的歌曲" : "没有匹配的伴奏",
                          room.extractionResults ? "试试只输入歌名，或从本地原曲提取。" : "切换到“找免费原曲”，或粘贴伴奏之家链接。")
                }
                else { empty("music.note.list", "搜索伴奏，选一个喜欢的版本", "点击试听会打开录音室，自动匹配滚动歌词。") }
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(items, id: \.key) { song in
                            HStack(spacing: 16) {
                                let saved = room.favorites.contains(where: { $0.key == song.key })
                                Button { room.favorite(song) } label: {
                                    Image(systemName: saved ? "heart.fill" : "heart").font(.title3)
                                        .foregroundStyle(saved ? Color.vocalAccent : .white.opacity(0.6))
                                }.buttonStyle(.plain).help(saved ? "取消收藏" : "收藏伴奏")
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(song.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                                    HStack(spacing: 7) {
                                        if song.source == .practice {
                                            Text("伴奏之家 · 带水印试听版").foregroundStyle(.orange)
                                        } else {
                                            Text(song.source == .separate ? (song.isCover ? "翻唱" : "免费音源") : "网易云")
                                                .foregroundStyle(song.isCover ? Color.mint : .white.opacity(0.65))
                                        }
                                        if song.artist != song.origin {
                                            Text(song.artist).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }.font(.callout)
                                }
                                Spacer(minLength: 6)
                                Text(TimeFormat.clock(song.duration)).monospacedDigit().foregroundStyle(.secondary)
                                if song.source == .separate {
                                    let ready = room.existing(song) != nil
                                    Button(ready ? "已入库 · 开唱" : room.backingMode == .harmony ? "留和声提取" : "提取纯伴奏") { room.load(song: song) }
                                        .buttonStyle(AccentButtonStyle(height: 32, horizontalPadding: 14))
                                        .disabled(!state.separationAvailable && !ready)
                                } else {
                                    Button { room.load(song: song, preview: true) } label: {
                                        Label("试听", systemImage: "play.fill")
                                    }.buttonStyle(SoftButtonStyle(height: 31))
                                    Button(song.source == .practice ? "练唱" : "开唱") { room.load(song: song) }
                                        .buttonStyle(AccentButtonStyle(height: 31))
                                }
                            }
                            .padding(.horizontal, 15).frame(height: 64)
                            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                            .contextMenu { Link("在\(song.origin)查看", destination: song.page) }
                        }
                    }
                }
            }
        }
    }

    private func empty(_ icon: String, _ title: String, _ hint: String) -> some View {
        VStack(spacing: 13) {
            Image(systemName: icon).font(.system(size: 38, weight: .light)).foregroundStyle(Color.vocalAccent)
                .padding(.bottom, 8)
            Text(title).font(.system(size: 17, weight: .medium))
            Text(hint).font(.callout).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func localButton(_ title: String, _ detail: String, _ icon: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.title2).foregroundStyle(Color.vocalAccent)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.headline)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }.padding(14).background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 11))
        }.buttonStyle(.plain)
    }
}
