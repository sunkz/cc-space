import SwiftUI

struct SidebarView: View {
    @ObservedObject var appViewModel: AppViewModel
    @ObservedObject var workplaceStore: WorkplaceStore
    let syncStates: [RepositorySyncState]
    let hasUpdate: Bool
    let onCreateWorkplace: () -> Void
    let onTogglePinned: (Workplace) -> Void
    let onDuplicateWorkplace: (Workplace) -> Void
    let onToggleArchived: (Workplace) -> Void
    @State private var searchText = ""
    @State private var sortControlHovered = false
    @State private var createControlHovered = false
    /// 相对时间文案的刷新时钟:侧栏不随详情页轮询重渲染时,「刚刚」会一直停在旧文案。
    @State private var now = Date()
    @AppStorage("SidebarView.workplaceSortMode") private var workplaceSortMode: WorkplaceSortMode = .name

    private var presentationState: SidebarPresentationState {
        SidebarPresentationState(
            workplaces: workplaceStore.workplaces,
            searchText: searchText,
            sortMode: workplaceSortMode
        )
    }

    private var failedWorkplaceIDs: Set<UUID> {
        Set(syncStates.filter { $0.status == .failed }.map(\.workplaceID))
    }

    var body: some View {
        // presentationState 与 failedWorkplaceIDs 都是每次访问全量重算的计算属性:
        // body 顶部各取一次沿渲染路径复用,避免一次渲染重复过滤/排序、逐行重建 Set。
        let state = presentationState
        let failedIDs = failedWorkplaceIDs
        let currentTime = now
        return VStack(spacing: 0) {
            List(selection: $appViewModel.sidebarSelection) {
                Section {
                    ForEach(state.activeWorkplaces) { workplace in
                        workplaceRow(workplace, failedWorkplaceIDs: failedIDs, now: currentTime)
                            .tag(SidebarSelection.workplace(workplace.id))
                    }
                } header: {
                    HStack {
                        Text("工作区")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.primary)

                        Spacer()
                    }
                    .overlay(alignment: .trailing) {
                        HStack(spacing: 10) {
                            Menu {
                                Picker("排序方式", selection: $workplaceSortMode) {
                                    ForEach(WorkplaceSortMode.allCases) { mode in
                                        Text(mode.title).tag(mode)
                                    }
                                }
                            } label: {
                                Image(systemName: "arrow.up.arrow.down")
                                    .font(.system(size: 11, weight: .bold))
                                    // borderless Menu 的 label 不认 foregroundStyle(连显式 Color 都会被静默忽略,
                                    // 实测渲染成主色近黑),只认按钮级 tint;要与右侧新建按钮同色就得走 tint。
                                    .tint(.primary)
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .controlSize(.small)
                            .frame(width: 22, height: 22)
                            .ccspaceHeaderIconChip(isHovered: sortControlHovered)
                            .onHover { sortControlHovered = $0 }
                            .accessibilityLabel("排序方式")
                            .ccspaceQuickHelp("选择工作区排序方式")

                            Button {
                                onCreateWorkplace()
                            } label: {
                                Image(systemName: "folder.badge.plus")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(.primary)
                            }
                            .buttonStyle(.plain)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                            .ccspaceHeaderIconChip(isHovered: createControlHovered)
                            .onHover { createControlHovered = $0 }
                            // 不用 Cmd+N(macOS 惯例是"新建窗口",占用后用户按不出预期行为);Cmd+Shift+N 与"新增"语义一致。
                            .keyboardShortcut("n", modifiers: [.command, .shift])
                            .accessibilityLabel("新增工作区")
                            .ccspaceQuickHelp("创建工作区（⌘⇧N）")
                        }
                        // 修正 header 与行的尾随缩进差,使新建按钮与行尾置顶图标中心线上下对齐(-9 为离屏实测值)。
                        .offset(x: -9)
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 6)
                }

                if !state.archivedWorkplaces.isEmpty {
                    Section("已归档") {
                        ForEach(state.archivedWorkplaces) { workplace in
                            workplaceRow(workplace, failedWorkplaceIDs: failedIDs, now: currentTime)
                                .tag(SidebarSelection.workplace(workplace.id))
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            // 焦点探针必须是侧栏子树里的兄弟节点:它靠"最近的含列表祖先"定位工作区列表。
            .background {
                SidebarSearchFocusRelinquisher(selectedWorkplaceID: appViewModel.selectedWorkplaceID)
            }
            .searchable(text: $searchText, placement: .sidebar, prompt: "搜索工作区名称或分支")
            .toolbar {
                ToolbarItem {
                    Button {
                        appViewModel.showRoute(.settings)
                    } label: {
                        Image(systemName: "gearshape")
                            .overlay(alignment: .topTrailing) {
                                if hasUpdate {
                                    Circle()
                                        .fill(.orange)
                                        .frame(width: 6, height: 6)
                                        .offset(x: 2, y: -2)
                                        .accessibilityLabel("有可用更新")
                                }
                            }
                    }
                    // 菜单栏没有对应 App 菜单项,把 macOS 惯例的 ⌘, 挂在按钮上让它有落点(设置页已打开时为无害 no-op)。
                    .keyboardShortcut(",", modifiers: .command)
                    .help("设置")
                    .accessibilityLabel("设置")
                }
            }
        }
        .task {
            // 仅侧栏可见时每 30 秒刷新相对时间;不依赖详情页的分支轮询。
            while Task.isCancelled == false {
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    return
                }
                now = Date()
            }
        }
    }

    @ViewBuilder
    private func workplaceRow(
        _ workplace: Workplace,
        failedWorkplaceIDs: Set<UUID>,
        now: Date
    ) -> some View {
        let branchName = workplace.branch?.trimmingCharacters(in: .whitespacesAndNewlines)

        SidebarWorkplaceRowView(
            workplace: workplace,
            hasFailed: failedWorkplaceIDs.contains(workplace.id),
            now: now,
            branchName: branchName,
            onTogglePinned: onTogglePinned,
            onDuplicateWorkplace: onDuplicateWorkplace,
            onToggleArchived: onToggleArchived
        )
    }
}

private extension View {
    /// 悬浮底色。`.plain` 按钮与 borderless Menu 都不带任何按压/悬浮反馈,
    /// header 里只剩一个灰色小图标时会被当成不可点的装饰,补这层底色作可供性。
    func ccspaceHeaderIconChip(isHovered: Bool) -> some View {
        background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
        )
        .animation(.snappy(duration: 0.18), value: isHovered)
    }
}
