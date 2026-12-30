import SwiftUI
import AppKit

private enum WorkplaceDetailRefreshInterval {
    static let activeGitStatus: TimeInterval = 5
    /// 分支快照最小重载间隔:每次重载对每个本地仓库各起一个 git 进程,不跟 5 秒心跳走
    /// (角标延迟 30 秒可接受,进程数降到 1/6)。
    static let branchSnapshotReload: TimeInterval = 30
    /// 聚焦类事件的最小刷新间隔。聚焦刷新只跑 statusOnly(每仓 1 个进程),5 秒足以吸收
    /// 切窗口/切 App 连发的 didBecomeKey,又不至于让 IDE↔终端来回切换时反复全量扫描。
    static let minFocusEventInterval: TimeInterval = 5
}

struct WorkplaceDetailActions {
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onRetry: (RepositoryConfig) -> Void
    let onPullAll: () -> Void
    let onPush: () -> Void
    let onPull: (RepositoryConfig) -> Void
    let onPushRepository: (RepositorySyncState, String) -> Void
    let onSwitchBranch: (RepositorySyncState, String, String) -> Void
    /// 新建分支:末参为基线种类(分支行尾 ➕ 所在分支,本地/远端两页签均可创建),
    /// `.currentHead` 表示基于当前 HEAD。
    let onCreateBranch: (RepositorySyncState, String, String, BranchBaseKind) -> Void
    let onDeleteBranch: (RepositorySyncState, String, String, String?) -> Void
    let onDeleteRemoteBranch: (RepositorySyncState, String, String) -> Void
    let onSwitchRepositoryToDefaultBranch: (RepositorySyncState, String) -> Void
    let onSwitchRepositoryToWorkBranch: (RepositorySyncState, String) -> Void
    let onMergeRepositoryDefaultBranchIntoCurrent: (RepositorySyncState, String) -> Void
    let onCreateMergeRequest: (RepositorySyncState, RepositoryConfig, String?) -> Void
    /// 分支面板行内"向该分支创建 MR"（目标分支为末参，当前分支为源，不 Push）。
    let onCreateMergeRequestForBranch: (RepositorySyncState, RepositoryConfig, String) -> Void
    let onOpenRepositoryWeb: (RepositorySyncState, RepositoryConfig) -> Void
    let onDeleteRepository: (RepositorySyncState, String) -> Void
    let onTogglePinnedRepository: (RepositorySyncState) -> Void
    let onStashChanges: (RepositorySyncState, String) -> Void
    let onPopStash: (RepositorySyncState, GitStashEntry, String) -> Void
    let onDropStash: (RepositorySyncState, GitStashEntry, String) -> Void
    let onAbortInterruptedOperation: (RepositorySyncState, String) -> Void
    let onSwitchAllRepositoriesToDefaultBranch: () -> Void
    let onSwitchAllRepositoriesToWorkBranch: () -> Void
    let onRefreshStatuses: () -> Void
    /// 扫描工作区目录,把用户手动拷入、列表里还没有的 Git 仓库纳入进来。
    let onDiskRefresh: () -> Void
    let onCancelAction: () -> Void
}

struct WorkplaceDetailView: View {
    @Environment(\.scenePhase) private var scenePhase
    /// README 截图场景:该名字的仓库行挂载后自动展开分支面板(见 `CCSpaceLaunchConfiguration.branchPanelRepositoryName`)。
    @Environment(\.ccspaceScreenshotBranchRepo) private var screenshotBranchRepo
    let workplace: Workplace
    let repositories: [RepositoryConfig]
    let syncStates: [RepositorySyncState]
    let actions: WorkplaceDetailActions
    let isPerformingAction: Bool
    let branchRefreshSeed: Int
    let gitService: GitServicing
    let installedEditors: [ExternalEditor]
    let installedTerminals: [ExternalEditor]
    let preferredOpenActionID: String?
    let onSelectOpenAction: (String) -> Void
    let branchSnapshotCache: WorkplaceBranchSnapshotCache
    @Binding var feedback: CCSpaceFeedback?
    @State private var branchSnapshots: [RepositoryBranchCacheKey: RepositoryBranchSnapshot] = [:]
    /// 本视图实例的挂载首轮是否已判过一次缓存复用;`.id(workplace.id)` 保证每次切换都是新实例、复位为 false。
    @State private var hasCheckedCacheAtMount = false
    @State private var showingDeleteConfirmation = false
    /// 删除确认弹窗内容:在删除按钮触发时刻做一次目录探测后写入。不能按 body 求值现算——
    /// `.alert` 参数直接读计算属性等于每帧一次主线程 stat。
    @State private var deleteConfirmation: WorkplaceDeleteConfirmationState?
    @State private var periodicRefreshSeed = 0
    @State private var manualRefreshSeed = 0
    @State private var pendingRefreshFeedback: CCSpaceFeedback?
    @State private var branchRefreshTask: Task<Void, Never>?
    /// 分支刷新任务代际:任务体末尾只在"自己仍是最新一次排程"时才复位句柄,否则被取消的旧任务晚于
    /// 新任务收尾会把**新任务**句柄抹成 nil,下次排程再起一个并发加载器(同 RootSplitView 的 refreshGeneration)。
    @State private var branchRefreshGeneration: UInt64 = 0
    @State private var hasQueuedBranchRefresh = false
    /// 上次"因活动刷新状态"的时刻。默认取挂载此刻:挂载本身就排了一轮快照扫描,
    /// 启动/切换时连着到达的 `didBecomeKey` 若按 nil 处理会绕过节流,再补一整轮。
    @State private var lastFocusRefreshTime = Date()
    /// 最近一次真正排定快照扫描/轮询派发的时刻:轮询循环与聚焦刷新共享,避免聚焦刷新刚扫完
    /// 5 秒心跳又立刻补一轮全量扫描。
    @State private var lastSnapshotReloadTime = Date()
    /// 下一次排程要跑的快照档位。在途轮次收尾时回到 `.statusOnly`,直到收到 full 请求。
    @State private var pendingBranchRefreshMode: BranchSnapshotRefreshMode = .full
    @State private var hostWindow: NSWindow?
    @State private var periodicRefreshTask: Task<Void, Never>?
    /// scenePhase 的 @State 镜像:长驻任务捕获首帧视图拷贝,@Environment 的值在拷贝上是冻结快照(同 RootSplitView)。
    @State private var mirroredScenePhase: ScenePhase = .active
    /// syncStates 的本地目录镜像:@State 走外部存储,长驻闭包里读到当前值而非首帧快照。
    @State private var localDirectoryMirror = WorkplaceDetailLocalDirectoryMirror(syncStates: [])
    /// 工作区目录探测结果:仅在没有任何同步态行时供"打开目录"可用性兜底;后台异步写回,
    /// body 求值链零磁盘 IO(网盘/外置盘会卡主线程)。
    @State private var probedWorkplaceDirectoryExists = false
    /// presentationState.isActionLocked 的镜像:分支加载任务闭包读当前锁状态。
    @State private var mirroredIsActionLocked = false
    /// 行视图共用的仓库信息服务。struct View 无稳定生命周期:SwiftUI 每次父视图重渲染都重跑 init 重建实例
    /// (纯值、Sendable,行为无害),这里只避免同一次求值内每行各建一份,不是有状态的长期持有物。
    private let repositoryInfoService: RepositoryInfoService

    private var repositoryByID: [UUID: RepositoryConfig] {
        // 导入的备份 JSON 理论上可能含重复 id,uniqueKeysWithValues 会直接 trap;循环构建时后者覆盖前者。
        var lookup = Dictionary<UUID, RepositoryConfig>(minimumCapacity: repositories.count)
        for repository in repositories {
            lookup[repository.id] = repository
        }
        return lookup
    }

    private var sortedWorkplaceSyncStates: [RepositorySyncState] {
        WorkplaceRepositorySorting.sortRepositorySyncStates(
            syncStates,
            pinnedRepositoryIDs: workplace.pinnedRepositoryIDs
        )
    }

    private var actionState: WorkplaceActionState {
        WorkplaceActionState(
            workplace: workplace,
            syncStates: syncStates,
            probedWorkplaceDirectoryExists: probedWorkplaceDirectoryExists
        )
    }

    private var openActions: [OpenActionItem] {
        WorkplaceSystemActions.allOpenActions(
            editors: installedEditors,
            terminals: installedTerminals
        )
    }

    private var preferredOpenAction: OpenActionItem {
        WorkplaceSystemActions.preferredOpenAction(
            id: preferredOpenActionID,
            editors: installedEditors,
            terminals: installedTerminals
        )
    }

    private var presentationState: WorkplaceDetailPresentationState {
        WorkplaceDetailPresentationState(
            actionState: actionState,
            isPerformingAction: isPerformingAction
        )
    }

    @ViewBuilder
    private var feedbackBanner: some View {
        if let shownFeedback = feedback {
            CCSpaceFeedbackBanner(feedback: shownFeedback, onClose: { self.feedback = nil })
                .transition(.move(edge: .top).combined(with: .opacity))
                .ccspaceAutoDismissFeedback($feedback)
        }
    }

    private var branchRefreshToken: Int {
        var hasher = Hasher()
        for state in syncStates {
            hasher.combine(state.repositoryID)
            hasher.combine(state.localPath)
            hasher.combine(state.status)
            hasher.combine(state.lastError)
            hasher.combine(state.lastSyncedAt)
            // 启动校正可能只把 hasLocalDirectory 从 false 改 true,其它字段不变;漏了它就不会触发分支加载。
            hasher.combine(state.hasLocalDirectory)
        }
        hasher.combine(workplace.branch)
        hasher.combine(branchRefreshSeed)
        hasher.combine(manualRefreshSeed)
        return hasher.finalize()
    }

    private func repoDisplayName(
        for state: RepositorySyncState,
        lookup: [UUID: RepositoryConfig]
    ) -> String {
        if let config = lookup[state.repositoryID] {
            return config.effectiveDirectoryName
        }
        return URL(fileURLWithPath: state.localPath).lastPathComponent
    }

    init(
        workplace: Workplace,
        repositories: [RepositoryConfig],
        syncStates: [RepositorySyncState],
        gitService: GitServicing,
        actions: WorkplaceDetailActions,
        isPerformingAction: Bool = false,
        branchRefreshSeed: Int = 0,
        feedback: Binding<CCSpaceFeedback?> = .constant(nil),
        installedEditors: [ExternalEditor],
        installedTerminals: [ExternalEditor],
        preferredOpenActionID: String?,
        branchSnapshotCache: WorkplaceBranchSnapshotCache,
        repositoryInfoService: RepositoryInfoService? = nil,
        onSelectOpenAction: @escaping (String) -> Void
    ) {
        self.workplace = workplace
        self.repositories = repositories
        self.syncStates = syncStates
        self.gitService = gitService
        self.actions = actions
        self.isPerformingAction = isPerformingAction
        self.branchRefreshSeed = branchRefreshSeed
        self._feedback = feedback
        self.installedEditors = installedEditors
        self.installedTerminals = installedTerminals
        self.preferredOpenActionID = preferredOpenActionID
        self.onSelectOpenAction = onSelectOpenAction
        self.branchSnapshotCache = branchSnapshotCache
        // 视图带 `.id(workplace.id)`,切换即新建身份,这个初值每次切换都会真正生效;
        // 同一工作区内的重复求值由 State 的"只在身份新建时取初值"挡掉,不会覆盖已回填的快照。
        _branchSnapshots = State(initialValue: branchSnapshotCache.snapshots(for: workplace.id))
        self.repositoryInfoService = repositoryInfoService ?? RepositoryInfoService(gitService: gitService)
    }

    var body: some View {
        // 每轮 body 求值只构建一次,沿渲染路径下发给每一行/toolbar。
        // 排序含 localizedStandardCompare、presentationState 遍历全部 syncStates,同样不能现算多份。
        let lookup = repositoryByID
        let sortedStates = sortedWorkplaceSyncStates
        let openActionItems = openActions
        let preferredAction = preferredOpenAction
        let state = presentationState
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                repositorySection(
                    sortedStates: sortedStates,
                    lookup: lookup,
                    detailState: state,
                    openActionItems: openActionItems,
                    preferredAction: preferredAction
                )
            }
            .frame(maxWidth: 980, alignment: .topLeading)
            .padding(12)
        }
        .overlay(alignment: .top) {
            feedbackBanner
                .fixedSize(horizontal: true, vertical: false)
                .padding(.top, 6)
                .animation(.snappy(duration: 0.25), value: feedback)
        }
        .ccspaceScreenBackground()
        .navigationTitle(workplace.name)
        .toolbar {
            operationProgressToolbarItem(state)
            editToolbarItem(state)
            refreshToolbarItem(state)
            pullToolbarItem(state)
            pushToolbarItem(state)
            branchToolbarItems(state)
            openActionToolbarItem(
                state,
                openActions: openActionItems,
                preferredOpenAction: preferredAction
            )
            deleteToolbarItem(state)
        }
        .animation(.snappy(duration: 0.22), value: repositories.count)
        .animation(.snappy(duration: 0.22), value: syncStates.count)
        .alert(
            deleteConfirmation?.title ?? "",
            isPresented: $showingDeleteConfirmation
        ) {
            Button(deleteConfirmation?.confirmLabel ?? "确认删除", role: .destructive) {
                actions.onDelete()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(deleteConfirmation?.message ?? "")
        }
        // 定时轮询用 .task 长循环驱动;Timer.publish 写在 body 里会随每次渲染重建、倒计时归零,轮询被无限推迟。
        .onAppear {
            // 镜像先于周期任务对齐(onChange 只在**变化**时触发,首帧必须补一次):分支刷新任务可能在 .task 之前就创建。
            mirroredScenePhase = scenePhase
        }
        .task {
            // @Environment 的值在 .task 执行时刻仍是当前值(闭包每次渲染重建),先同步镜像再启停;
            // 此后长驻循环只读镜像,不碰冻结的首帧拷贝。
            mirroredScenePhase = scenePhase
            syncPeriodicStatusRefresh()
        }
        .task(id: workplace.path) {
            let path = workplace.path
            let exists = await Task.detached(priority: .utility) {
                FileManager.default.fileExists(atPath: path)
            }.value
            guard Task.isCancelled == false else { return }
            probedWorkplaceDirectoryExists = exists
        }
        .onChange(of: scenePhase) { _, newPhase in
            mirroredScenePhase = newPhase
            guard newPhase == .active else {
                stopPeriodicStatusRefresh()
                return
            }
            triggerFocusDrivenStatusRefresh()
            syncPeriodicStatusRefresh()
        }
        // 长驻/异步闭包(轮询循环、分支加载任务)只读这两个 @State 镜像,不读视图拷贝上的 syncStates/presentationState 冻结快照;
        // initial 保证挂载首帧就同步。
        .onChange(of: syncStates, initial: true) { _, states in
            localDirectoryMirror = WorkplaceDetailLocalDirectoryMirror(syncStates: states)
            syncActionLockedMirror(syncStates: states, isPerformingAction: isPerformingAction)
        }
        // isActionLocked(= isPerformingAction || isBusy)的全部变化源就是 syncStates、
        // workplace.selectedRepositoryIDs 与 isPerformingAction;下游只观察镜像,直接读 presentationState 会让它每帧多构造一次。
        .onChange(of: isPerformingAction, initial: true) { _, performing in
            syncActionLockedMirror(syncStates: syncStates, isPerformingAction: performing)
        }
        // 显式观察选中集合,不依赖"选中变化 ⇒ syncStates 行集合变化"这条未写明的 Store 不变量。
        .onChange(of: workplace.selectedRepositoryIDs, initial: true) { _, _ in
            syncActionLockedMirror(syncStates: syncStates, isPerformingAction: isPerformingAction)
        }
        // 本窗口重新获得焦点(如在 IDE/终端提交后切回)立即刷新;按 hostWindow 过滤,
        // 避免 Diff 等其他窗口成为 key 时触发全量刷新。
        .background(HostWindowReader { hostWindow = $0 })
        .onReceive(
            NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
        ) { note in
            guard (note.object as? NSWindow) == hostWindow else { return }
            triggerFocusDrivenStatusRefresh()
        }
        // 分支名单变更源(挂载/动作完成/手动刷新/工作分支改动)→ full 快照(status + for-each-ref)。
        .onChange(of: branchRefreshToken, initial: true) { _, _ in
            scheduleBranchSnapshotRefresh(mode: .full)
        }
        // 30s 周期轮询与聚焦刷新 → 只更新状态角标(statusOnly),分支名单沿用上一轮。
        .onChange(of: periodicRefreshSeed) { _, _ in
            scheduleBranchSnapshotRefresh(mode: .statusOnly)
        }
        // 兜底:锁释放瞬间补一次快照重载。动作完成时的 invalidate 若恰在 isActionLocked 仍为 true 的渲染帧里
        // 被消费,loadBranches 会被守卫跳过且不再有第二次 token 变化(故观察镜像,避免每帧多构造 presentationState)。
        .onChange(of: mirroredIsActionLocked) { _, locked in
            guard locked == false else { return }
            // branchRefreshToken 变化通常已单独触发一次加载;这里只在没有在途任务时兜底,
            // 否则同一次提交里的两个 onChange 会把全量分支扫描排队跑两轮。
            guard branchRefreshTask == nil else { return }
            scheduleBranchSnapshotRefresh(mode: .full)
        }
        .onDisappear {
            stopPeriodicStatusRefresh()
            branchRefreshTask?.cancel()
            branchRefreshTask = nil
            hasQueuedBranchRefresh = false
            // 不要跨视图生命周期强持有 NSWindow。
            hostWindow = nil
        }
    }

    private func syncPeriodicStatusRefresh() {
        guard mirroredScenePhase == .active else {
            stopPeriodicStatusRefresh()
            return
        }
        guard periodicRefreshTask == nil else { return }
        periodicRefreshTask = Task { await runPeriodicStatusRefresh() }
    }

    private func stopPeriodicStatusRefresh() {
        periodicRefreshTask?.cancel()
        periodicRefreshTask = nil
    }

    /// 只由上面三条带 initial 的 onChange 调用,不在 body 热路径求值;式子与 PresentationState.isActionLocked
    /// 同源(= isPerformingAction || isBusy),显式接收最新入参而非读闭包捕获的视图拷贝。
    private func syncActionLockedMirror(
        syncStates states: [RepositorySyncState],
        isPerformingAction performing: Bool
    ) {
        mirroredIsActionLocked = performing || WorkplaceActionState(
            workplace: workplace,
            syncStates: states
        ).isBusy
    }

    /// 契约:循环内只读 @State 镜像(外部存储,任何时刻都是当前值),不读 @Environment 或视图拷贝上的存储属性——
    /// 那在长驻任务捕获的首帧拷贝上是冻结快照。@MainActor:每拍直写 @State 须落主执行器;Task.sleep 异步等待不阻塞主线程。
    @MainActor
    private func runPeriodicStatusRefresh() async {
        // 基线由 @State lastSnapshotReloadTime 承载(初值=挂载此刻):与聚焦刷新/实际扫描共享,
        // 聚焦刷新刚扫过时轮询不会紧接着再补一轮。
        while true {
            do {
                try await Task.sleep(for: .seconds(WorkplaceDetailRefreshInterval.activeGitStatus))
            } catch {
                return
            }
            guard localDirectoryMirror.hasAnyLocalDirectory else { continue }
            let now = Date()
            guard now.timeIntervalSince(lastSnapshotReloadTime)
                >= WorkplaceDetailRefreshInterval.branchSnapshotReload else { continue }
            lastSnapshotReloadTime = now
            periodicRefreshSeed += 1
        }
    }

    private func editToolbarItem(_ state: WorkplaceDetailPresentationState) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                actions.onEdit()
            } label: {
                Image(systemName: "square.and.pencil")
            }
            .accessibilityLabel("编辑工作区")
            .ccspaceToolbarActionButton()
            .disabled(!state.canEditWorkplace)
            .ccspaceQuickHelp(state.editHelp)
        }
    }

    @ToolbarContentBuilder
    private func operationProgressToolbarItem(_ state: WorkplaceDetailPresentationState) -> some ToolbarContent {
        if state.showsOperationProgress {
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.small)
                    Button {
                        actions.onCancelAction()
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .ccspaceQuickHelp("取消当前操作", providesLabel: true)
                }
                .frame(minWidth: 30, minHeight: 28)
                .padding(.horizontal, 2)
            }
        }
    }

    private func pushToolbarItem(_ state: WorkplaceDetailPresentationState) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                actions.onPush()
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .accessibilityLabel("Push 所有仓库")
            .ccspaceToolbarActionButton()
            .disabled(!state.canPushAllRepositories)
            .ccspaceQuickHelp(state.pushHelp)
        }
    }

    private func refreshToolbarItem(_ state: WorkplaceDetailPresentationState) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                requestStatusRefresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .accessibilityLabel("刷新全部仓库状态")
            .ccspaceToolbarActionButton()
            .disabled(!state.canRefreshAllRepositories)
            .ccspaceQuickHelp(state.refreshHelp)
        }
    }

    private func pullToolbarItem(_ state: WorkplaceDetailPresentationState) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                actions.onPullAll()
            } label: {
                Image(systemName: "square.and.arrow.down")
            }
            .accessibilityLabel("Pull 所有仓库")
            .ccspaceToolbarActionButton()
            .disabled(!state.canSyncAllRepositories)
            .ccspaceQuickHelp(state.syncHelp)
        }
    }

    /// 分支相关的一组工具栏按钮;单独成组避免 toolbar 构建器子项超限。
    @ToolbarContentBuilder
    private func branchToolbarItems(_ state: WorkplaceDetailPresentationState) -> some ToolbarContent {
        switchAllToDefaultBranchToolbarItem(state)
        switchAllToWorkBranchToolbarItem(state)
    }

    private func switchAllToDefaultBranchToolbarItem(_ state: WorkplaceDetailPresentationState) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                actions.onSwitchAllRepositoriesToDefaultBranch()
            } label: {
                Label("切到默认分支", systemImage: "arrow.uturn.backward.circle")
            }
            .ccspaceToolbarActionButton()
            .disabled(!state.canSwitchRepositoriesToDefaultBranch)
            .ccspaceQuickHelp(state.switchDefaultBranchHelp)
        }
    }

    private func switchAllToWorkBranchToolbarItem(_ state: WorkplaceDetailPresentationState) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                actions.onSwitchAllRepositoriesToWorkBranch()
            } label: {
                Label("切到工作分支", systemImage: "hammer.circle")
            }
            .ccspaceToolbarActionButton()
            .disabled(!state.canSwitchRepositoriesToWorkBranch)
            .ccspaceQuickHelp(state.switchWorkBranchHelp)
        }
    }

    private func openActionToolbarItem(
        _ state: WorkplaceDetailPresentationState,
        openActions: [OpenActionItem],
        preferredOpenAction: OpenActionItem
    ) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                ForEach(openActions) { action in
                    Button {
                        handleOpenAction(action, at: workplace.path)
                    } label: {
                        Label {
                            Text(action.displayName)
                        } icon: {
                            Image(nsImage: action.icon)
                        }
                    }
                }
                // macOS 26 菜单默认不渲染 Label 图标,显式要求标题+图标。
                .labelStyle(.titleAndIcon)
            } label: {
                Image(nsImage: preferredOpenAction.icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 15, height: 15)
            } primaryAction: {
                handleOpenAction(preferredOpenAction, at: workplace.path)
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel("在 \(preferredOpenAction.displayName) 中打开")
            .ccspaceToolbarActionButton()
            .disabled(!state.canOpenDirectory)
            .ccspaceQuickHelp("在 \(preferredOpenAction.displayName) 中打开")
        }
    }

    private func deleteToolbarItem(_ state: WorkplaceDetailPresentationState) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button(role: .destructive) {
                // 目录探测收敛到触发时刻且移出主线程:网盘/外置盘单次 stat 可阻塞数秒。
                let path = workplace.path
                let workplace = workplace
                Task { @MainActor in
                    let directoryPath = await Task.detached(priority: .userInitiated) {
                        existingDirectoryPath(path)
                    }.value
                    deleteConfirmation = WorkplaceDeleteConfirmationState(
                        workplace: workplace,
                        directoryPath: directoryPath
                    )
                    showingDeleteConfirmation = true
                }
            } label: {
                Image(systemName: "trash")
            }
            .accessibilityLabel("删除工作区")
            .ccspaceToolbarActionButton()
            .disabled(!state.canDeleteWorkplace)
            .ccspaceQuickHelp(state.deleteHelp)
        }
    }

    /// @MainActor:await 回来后直写 @State(branchSnapshots)需在主执行器落笔,快照加载本体仍在后台。
    /// 返回值表示本轮是否真正完成加载:被动作锁/非活跃跳过的轮次不得据此展示"已刷新"提示。
    @MainActor
    private func loadBranches(mode: BranchSnapshotRefreshMode) async -> Bool {
        let localSyncStates = localDirectoryMirror.localDirectoryStates
        let attemptedKeys = localSyncStates.map { RepositoryBranchCacheKey(state: $0) }
        guard localSyncStates.isEmpty == false else {
            if branchSnapshots.isEmpty == false {
                branchSnapshots = [:]
            }
            branchSnapshotCache.record([:], for: workplace.id)
            return true
        }
        guard mirroredScenePhase == .active else { return false }
        guard mirroredIsActionLocked == false else { return false }

        // 挂载首轮先试缓存:来回切是连续操作,每次都重扫会白付一遍 git 进程风暴(每仓 2 个进程)
        // 与"空列表 → 数百毫秒后回填"的跳动。年龄上限沿用 `branchSnapshotReload`:角标允许 30s 延迟,
        // 缓存复用就不是新的宽松口径;窗口重新获得焦点(didBecomeKey)另有节流,不受这里影响。
        if mode == .full, hasCheckedCacheAtMount == false {
            hasCheckedCacheAtMount = true
            if branchSnapshotCache.canReuse(
                for: workplace.id,
                maxAge: WorkplaceDetailRefreshInterval.branchSnapshotReload,
                covering: attemptedKeys
            ) {
                return true
            }
        }

        // 本轮扫描已开始,视同刚做过一次聚焦刷新:挂载后紧接着到达的 `didBecomeKeyNotification`
        // 走的是同一条节流窗,不该让它把同一份工作再排一遍;轮询循环也据此顺延 30s。
        lastFocusRefreshTime = Date()
        lastSnapshotReloadTime = Date()

        let snapshots = await WorkplaceBranchLoader.loadBranchSnapshots(
            for: localSyncStates,
            gitService: gitService,
            mode: mode
        )
        guard Task.isCancelled == false else { return false }
        let merged: [RepositoryBranchCacheKey: RepositoryBranchSnapshot]
        switch mode {
        case .full:
            merged = WorkplaceBranchSnapshotMerge.merge(
                attemptedKeys: attemptedKeys,
                fresh: snapshots,
                previous: branchSnapshots
            )
        case .statusOnly:
            // statusOnly 新快照的 branches 为空:沿用上一轮 full 快照的名单,只更新状态与当前分支。
            merged = WorkplaceBranchSnapshotMerge.mergeStatusOnly(
                attemptedKeys: attemptedKeys,
                fresh: snapshots,
                previous: branchSnapshots
            )
        }
        // 30s 轮询里状态绝大多数时候没变:同值写回 @State 仍会整页重建(含 toolbar 玻璃容器),
        // 比较后仅在内容变化时写回;缓存仍照常记账更新时间戳以维持复用窗口。
        if merged != branchSnapshots {
            branchSnapshots = merged
        }
        branchSnapshotCache.record(merged, for: workplace.id)
        return true
    }

    private func scheduleBranchSnapshotRefresh(mode: BranchSnapshotRefreshMode = .full) {
        // 在途/排队请求合并档位:full 覆盖 statusOnly,statusOnly 不降级已排的 full。
        if mode == .full || pendingBranchRefreshMode != .full {
            pendingBranchRefreshMode = mode
        }
        guard branchRefreshTask == nil else {
            hasQueuedBranchRefresh = true
            return
        }

        branchRefreshGeneration += 1
        let generation = branchRefreshGeneration
        branchRefreshTask = Task { @MainActor in
            var didLoadSnapshots = false
            repeat {
                hasQueuedBranchRefresh = false
                let currentMode = pendingBranchRefreshMode
                // 本轮之后默认回到轻量档,除非期间又收到 full 请求把它抬回 .full。
                pendingBranchRefreshMode = .statusOnly
                didLoadSnapshots = await loadBranches(mode: currentMode) || didLoadSnapshots
            } while hasQueuedBranchRefresh && Task.isCancelled == false

            // 手动刷新的反馈在真正完成后展示,本轮全被动作锁/非活跃跳过时不展示;任务被取消时保留待展示反馈,
            // 交给下一次排队加载消费。反馈与句柄复位都以"未取消 + 仍是最新代际"为前提:旧任务不得回写 @State、更不能抹掉新任务句柄。
            if Task.isCancelled == false, generation == branchRefreshGeneration {
                if let pending = pendingRefreshFeedback {
                    if didLoadSnapshots {
                        feedback = pending
                    }
                    pendingRefreshFeedback = nil
                }
                branchRefreshTask = nil
            }
        }
    }

    /// 聚焦类事件驱动的立即刷新;做最小间隔节流,重复触发时依赖分支加载任务的排队去重。
    private func triggerFocusDrivenStatusRefresh() {
        guard syncStates.contains(where: \.hasLocalDirectory) else { return }
        let now = Date.now
        if now.timeIntervalSince(lastFocusRefreshTime)
            < WorkplaceDetailRefreshInterval.minFocusEventInterval {
            return
        }
        lastFocusRefreshTime = now
        lastSnapshotReloadTime = now
        periodicRefreshSeed += 1
    }

    private func repositorySection(
        sortedStates: [RepositorySyncState],
        lookup: [UUID: RepositoryConfig],
        detailState: WorkplaceDetailPresentationState,
        openActionItems: [OpenActionItem],
        preferredAction: OpenActionItem
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if syncStates.isEmpty {
                CCSpaceEmptyStateCard(
                    title: "暂无仓库",
                    subtitle: "点击编辑按钮添加仓库到此工作区",
                    systemImage: "shippingbox"
                ) {
                    Button("编辑") {
                        actions.onEdit()
                    }
                    .ccspacePrimaryActionButton()
                }
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(sortedStates) { state in
                        repositoryRow(
                            for: state,
                            lookup: lookup,
                            detailState: detailState,
                            openActionItems: openActionItems,
                            preferredAction: preferredAction
                        )
                            .transition(.opacity.combined(with: .scale(scale: 0.95)))
                    }
                }
            }
        }
    }

    /// 单行仓库卡片;参数较多,独立成函数避免 ViewBuilder 表达式类型检查超时。
    /// lookup/state/openActions 由调用方沿渲染路径传入,否则 ForEach 每行各建一份字典/状态/动作表。
    private func repositoryRow(
        for state: RepositorySyncState,
        lookup: [UUID: RepositoryConfig],
        detailState: WorkplaceDetailPresentationState,
        openActionItems: [OpenActionItem],
        preferredAction: OpenActionItem
    ) -> some View {
        let branchSnapshot = branchSnapshots[RepositoryBranchCacheKey(state: state)]
        let repository = lookup[state.repositoryID]
        let workBranch = workplace.branch?.trimmingCharacters(in: .whitespacesAndNewlines)
        let repositoryName = repoDisplayName(for: state, lookup: lookup)
        return WorkplaceRepositoryRowView(
            state: state,
            repository: repository,
            displayName: repositoryName,
            isPinned: workplace.pinnedRepositoryIDs.contains(state.repositoryID),
            currentBranch: branchSnapshot?.currentBranch,
            branchStatus: branchSnapshot?.status,
            availableBranches: branchSnapshot?.branches ?? [],
            autoPresentsBranchPanel: screenshotBranchRepo == repositoryName,
            retryRepository: repository,
            pullRepository: repository,
            allowsDeleteRepository: workplace.selectedRepositoryIDs.count > 1,
            onRetry: actions.onRetry,
            onRefreshStatus: {
                requestStatusRefresh(repositoryName: repositoryName)
            },
            onPull: actions.onPull,
            onPush: {
                actions.onPushRepository(state, repositoryName)
            },
            onSwitchBranch: { branch in
                actions.onSwitchBranch(state, repositoryName, branch)
            },
            onCreateBranch: { branch, base in
                actions.onCreateBranch(state, repositoryName, branch, base)
            },
            onDeleteBranch: { branch, remoteBranch in
                actions.onDeleteBranch(state, repositoryName, branch, remoteBranch)
            },
            onDeleteRemoteBranch: { branch in
                actions.onDeleteRemoteBranch(state, repositoryName, branch)
            },
            onSwitchToDefaultBranch: {
                actions.onSwitchRepositoryToDefaultBranch(state, repositoryName)
            },
            onSwitchToWorkBranch: {
                guard let workBranch, workBranch.isEmpty == false else { return }
                actions.onSwitchRepositoryToWorkBranch(state, repositoryName)
            },
            showsWorkBranchAction: workBranch?.isEmpty == false,
            onMergeDefaultBranchIntoCurrent: {
                actions.onMergeRepositoryDefaultBranchIntoCurrent(state, repositoryName)
            },
            onCreateMergeRequest: { repository, targetBranch in
                actions.onCreateMergeRequest(state, repository, targetBranch)
            },
            onCreateMergeRequestForBranch: { repository, targetBranch in
                actions.onCreateMergeRequestForBranch(state, repository, targetBranch)
            },
            onOpenRepositoryWeb: { repository in
                actions.onOpenRepositoryWeb(state, repository)
            },
            actionsDisabled: detailState.isActionLocked,
            openActions: openActionItems,
            preferredOpenAction: preferredAction,
            onOpenAction: handleOpenAction,
            infoService: repositoryInfoService,
            onDelete: {
                actions.onDeleteRepository(state, repositoryName)
            },
            onTogglePinned: {
                actions.onTogglePinnedRepository(state)
            },
            onStash: {
                actions.onStashChanges(state, repositoryName)
            },
            onPopStash: { entry in
                actions.onPopStash(state, entry, repositoryName)
            },
            onDropStash: { entry in
                actions.onDropStash(state, entry, repositoryName)
            },
            onAbortInterruptedOperation: {
                actions.onAbortInterruptedOperation(state, repositoryName)
            }
        )
    }
    
    private func handleOpenAction(_ action: OpenActionItem, at path: String) {
        onSelectOpenAction(action.id)
        do {
            try WorkplaceSystemActions.performOpenAction(action, at: path)
        } catch {
            feedback = WorkplaceDetailFeedbackFactory.actionError(
                action: "打开 \(action.displayName)",
                error: error
            )
        }
    }

    private func requestStatusRefresh(repositoryName: String? = nil) {
        guard presentationState.canRefreshAllRepositories else { return }
        if let repositoryName {
            pendingRefreshFeedback = WorkplaceDetailFeedbackFactory.refreshRepositoryStatus(
                repositoryName: repositoryName
            )
        } else {
            pendingRefreshFeedback = WorkplaceDetailFeedbackFactory.refreshAllRepositoryStatuses(
                repositoryCount: syncStates.filter(\.hasLocalDirectory).count
            )
            // 整区刷新顺带扫一次目录:用户手动拷进来的仓库否则要等 App 切回前台
            // 或 120 秒定时刷新才出现,点「刷新」却刷不出来最容易被当成没生效。
            actions.onDiskRefresh()
        }
        actions.onRefreshStatuses()
        manualRefreshSeed += 1
    }
}

/// 分支快照按 key 合并:本轮取数失败的 key 沿用上一轮,避免 30s 轮询里偶发 git 失败抹掉该行分支信息;
/// 未参与本轮取数的 key(目录消失/仓库移除)不保留,快照字典不随历史无限膨胀。
enum WorkplaceBranchSnapshotMerge {
    static func merge(
        attemptedKeys: [RepositoryBranchCacheKey],
        fresh: [RepositoryBranchCacheKey: RepositoryBranchSnapshot],
        previous: [RepositoryBranchCacheKey: RepositoryBranchSnapshot]
    ) -> [RepositoryBranchCacheKey: RepositoryBranchSnapshot] {
        var merged: [RepositoryBranchCacheKey: RepositoryBranchSnapshot] = [:]
        merged.reserveCapacity(attemptedKeys.count)
        for key in attemptedKeys {
            merged[key] = fresh[key] ?? previous[key]
        }
        return merged
    }

    /// 轻量(statusOnly)轮次合并:新快照只带 status/currentBranch,分支名单沿用上一轮;
    /// 本轮取数失败的 key 同样保留上一轮。名单首次缺失时仍为空,下一轮 full 补齐。
    static func mergeStatusOnly(
        attemptedKeys: [RepositoryBranchCacheKey],
        fresh: [RepositoryBranchCacheKey: RepositoryBranchSnapshot],
        previous: [RepositoryBranchCacheKey: RepositoryBranchSnapshot]
    ) -> [RepositoryBranchCacheKey: RepositoryBranchSnapshot] {
        var merged: [RepositoryBranchCacheKey: RepositoryBranchSnapshot] = [:]
        merged.reserveCapacity(attemptedKeys.count)
        for key in attemptedKeys {
            if let freshSnapshot = fresh[key] {
                merged[key] = RepositoryBranchSnapshot(
                    currentBranch: freshSnapshot.currentBranch,
                    branches: previous[key]?.branches ?? freshSnapshot.branches,
                    status: freshSnapshot.status
                )
            } else {
                merged[key] = previous[key]
            }
        }
        return merged
    }
}

/// 读取宿主 NSWindow 的轻量探针:用于把系统窗口通知过滤到本视图所在的窗口。
private struct HostWindowReader: NSViewRepresentable {
    let onChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        WindowProbeView(onChange: onChange)
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class WindowProbeView: NSView {
        let onChange: (NSWindow?) -> Void

        init(onChange: @escaping (NSWindow?) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidMoveToWindow() {
            onChange(window)
        }
    }
}
