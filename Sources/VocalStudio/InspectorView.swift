import SwiftUI

// 【F 负责】右侧检查器：顶部五个页签（修音/音色/动态/空间/混音），修音页嵌入 E 的 PitchInspectorView，其余页由 F 实现。
// 切换到“音色”时把 state.centerView 设为 .eqCurve，切换到“修音”时设为 .pitchEditor。

struct InspectorView: View {
    @Bindable var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            InspectorTabBar(selection: state.inspectorTab) { select($0) }
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 9)
            Divider()
            if state.inspectorTab == .pitch {
                // 修音页（E）自带滚动视图，这里不再套一层
                VStack(alignment: .leading, spacing: 0) {
                    InspectorPageHeader(tab: .pitch)
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                    PitchInspectorView(state: state)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 10) {
                        InspectorPageHeader(tab: state.inspectorTab)
                        if state.project == nil {
                            HStack(spacing: 6) {
                                Image(systemName: "info.circle")
                                Text("还没有打开录音。导入后这里的参数才会生效。")
                            }
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        }
                        page
                            .disabled(state.project == nil)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.automatic)
                .onChange(of: EQFocus.shared.selectedBandID) { _, id in
                    // 在曲线上点了某个频段：检查器滚到它的卡片（已经看得到就不动）
                    guard state.inspectorTab == .tone, let id else { return }
                    withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id) }
                }
                }
                .id(state.inspectorTab)
            }
        }
        .frame(minWidth: 300, idealWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: state.inspectorTab) { _, tab in syncCenterView(tab) }
    }

    @ViewBuilder private var page: some View {
        switch state.inspectorTab {
        case .pitch: EmptyView()
        case .tone: InspectorTonePage(state: state)
        case .dynamics: InspectorDynamicsPage(state: state)
        case .space: InspectorSpacePage(state: state)
        case .mix: InspectorMixPage(state: state)
        }
    }

    private func select(_ tab: InspectorTab) {
        guard tab != state.inspectorTab else { return }
        state.inspectorTab = tab
        syncCenterView(tab)
    }

    private func syncCenterView(_ tab: InspectorTab) {
        switch tab {
        case .tone: if state.centerView != .eqCurve { state.centerView = .eqCurve }
        case .pitch: if state.centerView != .pitchEditor { state.centerView = .pitchEditor }
        default: break
        }
    }
}

// MARK: - 紧凑分段页签（图标 + 文字，选中项用强调色）

struct InspectorTabBar: View {
    let selection: InspectorTab
    let onSelect: (InspectorTab) -> Void
    @Namespace private var ns
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(InspectorTab.allCases) { tab in
                let on = tab == selection
                Button { withAnimation(.snappy(duration: 0.18)) { onSelect(tab) } } label: {
                    HStack(spacing: 4) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 11, weight: on ? .semibold : .regular))
                        Text(tab.rawValue)
                            .font(.system(size: 12, weight: on ? .semibold : .regular))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(on ? Color.vocalAccent : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
                    .background {
                        if on {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(scheme == .dark ? Color.vocalAccent.opacity(0.20) : Color.white)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(Color.vocalAccent.opacity(scheme == .dark ? 0.45 : 0.55), lineWidth: 1)
                                )
                                .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.08), radius: 1.5, y: 0.5)
                                .matchedGeometryEffect(id: "tab", in: ns)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(InspectorPageHeader.text(for: tab))
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(scheme == .dark ? 0.07 : 0.06))
        )
    }
}
