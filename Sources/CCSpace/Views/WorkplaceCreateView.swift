import SwiftUI

struct WorkplaceCreateView: View {
    @ObservedObject var settingsStore: SettingsStore
    @ObservedObject var repositoryStore: RepositoryStore
    let workplaceCreateService: WorkplaceCreateService
    @ObservedObject var appViewModel: AppViewModel
    let initialSeed: WorkplaceCreateSeed
    let onDismiss: () -> Void

    @State private var name: String
    @State private var branch: String
    @State private var selectedIDs: Set<UUID>
    @State private var feedback: CCSpaceFeedback?
    @State private var isSubmitting = false
    @State private var repositorySearchText = ""
    @State private var operationProgress: WorkplaceOperationProgress?
    /// 进行中的创建任务:多仓库克隆可达数分钟,没有取消通道时用户只能对着
    /// `interactiveDismissDisabled` 的关不掉的弹窗干等。
    @State private var submitTask: Task<Void, Never>?

    init(
        settingsStore: SettingsStore,
        repositoryStore: RepositoryStore,
        workplaceCreateService: WorkplaceCreateService,
        appViewModel: AppViewModel,
        initialSeed: WorkplaceCreateSeed = .empty,
        onDismiss: @escaping () -> Void
    ) {
        self.settingsStore = settingsStore
        self.repositoryStore = repositoryStore
        self.workplaceCreateService = workplaceCreateService
        self.appViewModel = appViewModel
        self.initialSeed = initialSeed
        self.onDismiss = onDismiss
        _name = State(initialValue: initialSeed.name)
        _branch = State(initialValue: initialSeed.branch)
        // 只保留当前仓库池中的 id:孤儿/损坏 seed 不可勾选,却会让 canSubmit 误判可提交、提交时又被过滤成空。
        let liveIDs = Set(repositoryStore.repositories.map(\.id))
        _selectedIDs = State(initialValue: initialSeed.selectedRepositoryIDs.filter { liveIDs.contains($0) })
    }

    private var presentationState: WorkplaceCreatePresentationState {
        WorkplaceCreatePresentationState(
            name: name,
            branch: branch,
            selectedRepositoryCount: selectedIDs.intersection(Set(repositoryStore.repositories.map(\.id))).count,
            rootPath: settingsStore.settings.workplaceRootPath,
            isSubmitting: isSubmitting
        )
    }

    private var repositoryOptions: [WorkplaceSelectableRepository] {
        WorkplaceSelectableRepositoryFactory.createOptions(
            repositories: repositoryStore.repositories
        )
    }

    @MainActor
    private func submitCreate() async {
        guard presentationState.canSubmit else { return }

        isSubmitting = true
        feedback = nil
        operationProgress = nil
        defer {
            isSubmitting = false
            operationProgress = nil
        }

        do {
            let sortedIDs = repositoryStore.repositories
                .map(\.id)
                .filter { selectedIDs.contains($0) }
            let workplace = try await workplaceCreateService.createWorkplace(
                name: name,
                rootPath: settingsStore.settings.workplaceRootPath,
                selectedRepositoryIDs: sortedIDs,
                branch: branch,
                progressHandler: { progress in
                    operationProgress = progress
                }
            )
            // 服务已完整返回 = 工作区已提交落盘,此刻即使取消同帧到达也不能报"已清理"
            // (记录与目录都在,文案失真)。真正的中途取消由 Service 在返回前
            // 抛 CancellationError 走下面的 catch,这里一律按成功路径跳转。
            appViewModel.showWorkplace(workplace.id)
            onDismiss()
        } catch is CancellationError {
            // 取消路径:Service 的 catch 已负责删记录/清目录,这里只反馈。
            feedback = CCSpaceFeedback(style: .info, message: "已取消创建，工作区与半成品目录已清理")
        } catch {
            feedback = CCSpaceFeedbackFactory.actionError(
                action: "创建工作区",
                error: error
            )
        }
        submitTask = nil
    }

    var body: some View {
        // 派生状态每轮 body 只求值一次:每次读取都重跑分支名校验与整池排序。
        let state = presentationState

        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    WorkplaceFormFieldsSection(
                        title: "创建工作区",
                        branchQuickHelp: "可选。填写工作分支名称后，会优先切换到远端同名分支；若远端不存在，则基于默认分支创建本地分支。",
                        name: $name,
                        branch: $branch,
                        isDisabled: isSubmitting,
                        branchValidationError: state.branchValidationError,
                        nameHint: "名称会作为根目录下的文件夹名",
                        branchHint: "选填，统一切换分支时使用此名称",
                        onInputChanged: clearFeedback
                    )

                    WorkplaceRepositorySelectionSection(
                        repositories: repositoryOptions,
                        selectedIDs: selectedIDs,
                        emptySubtitle: "请先到设置页添加 Git 仓库地址，然后回来勾选需要包含的仓库。",
                        searchText: $repositorySearchText,
                        isDisabled: isSubmitting,
                        onToggle: toggleSelection
                    )

                    if let branchStrategyFeedback = state.branchStrategyFeedback {
                        CCSpaceFeedbackBanner(feedback: branchStrategyFeedback)
                    }

                    if let shownFeedback = feedback {
                        CCSpaceFeedbackBanner(feedback: shownFeedback, onClose: { self.feedback = nil })
                    } else if let missingRootPathFeedback = state.missingRootPathFeedback {
                        CCSpaceFeedbackBanner(feedback: missingRootPathFeedback)
                    }
                }
                .padding(16)
            }

            Divider()

            WorkplaceFormFooter(
                submitTitle: "创建",
                submittingTitle: "创建中",
                isSubmitting: isSubmitting,
                isSubmitDisabled: !state.canSubmit,
                progress: operationProgress,
                // 提交中保留取消:onCancel 里走 submitTask?.cancel() 的清理通道,
                // 禁用反而让用户对着 interactiveDismissDisabled 的弹窗干等。
                onCancel: {
                    if isSubmitting {
                        // 提交中点"取消":终止任务并让 Service 走清理路径,
                        // 而不是留下孤儿工作区后直接关窗。
                        submitTask?.cancel()
                    } else {
                        onDismiss()
                    }
                },
                onSubmit: {
                    submitTask = Task {
                        await submitCreate()
                    }
                }
            )
        }
        // 弹窗尺寸固定 520×560:与创建工作区同值(两处一起改才对齐),宽高均不可拖拽。
        // 底部按钮在滚动区之外,降高度只缩中间列表的可视范围;仓库多到超出时走外层 ScrollView。
        .frame(width: 520, height: 560)
        .navigationTitle("创建工作区")
        .ccspaceAutoDismissFeedback($feedback)
        .interactiveDismissDisabled(isSubmitting)
        .onDisappear {
            // 宿主销毁/窗口关闭时不留克隆任务空转;取消走 Service 的清理通道。
            submitTask?.cancel()
            submitTask = nil
        }
        .onAppear {
            applySeed(initialSeed)
        }
        .onChange(of: initialSeed) { _, newSeed in
            applySeed(newSeed)
        }
    }

    private func clearFeedback() {
        feedback = nil
    }

    private func applySeed(_ seed: WorkplaceCreateSeed) {
        let appliedState = WorkplaceCreateSeedApplicationState(seed: seed)
        name = appliedState.name
        branch = appliedState.branch
        selectedIDs = appliedState.selectedRepositoryIDs
        repositorySearchText = appliedState.repositorySearchText
        feedback = appliedState.feedback
    }

    private func toggleSelection(_ id: UUID) {
        clearFeedback()
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }
}
