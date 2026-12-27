import SwiftUI

struct WorkplaceEditView: View {
    let workplace: Workplace
    let repositories: [RepositoryConfig]
    let syncStates: [RepositorySyncState]
    var onSave: (String, [UUID], String?, WorkplaceOperationProgressHandler?) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedRepositoryIDs: Set<UUID>
    @State private var name: String
    @State private var branch: String
    @State private var isSaving = false
    @State private var feedback: CCSpaceFeedback?
    @State private var repositorySearchText = ""
    @State private var operationProgress: WorkplaceOperationProgress?
    @State private var isConfirmingRepositoryRemoval = false
    /// 进行中的保存任务:新增仓库会克隆,单仓最长 600 秒才超时,
    /// 没有句柄就没有中止通道,用户只能对着 `interactiveDismissDisabled` 的弹窗干等。
    @State private var saveTask: Task<Void, Never>?

    /// 打开弹窗那一刻的工作区快照,改动统计与删除确认数都以它为基线。
    /// 直接读 `workplace` 会让基线跟着 store 漂(弹窗可以开几分钟,期间定时磁盘刷新
    /// 会重写记录):"移除 N 个仓库"的 N 在用户看清之前自己变成另一个数,
    /// 而保存是按**当前**基线执行的——确认的破坏性范围就此失真。
    @State private var baseline: Workplace

    private var presentationState: WorkplaceEditPresentationState {
        WorkplaceEditPresentationState(
            originalName: baseline.name,
            name: name,
            originalBranch: baseline.branch,
            branch: branch,
            originalSelectedRepositoryIDs: baseline.selectedRepositoryIDs,
            selectedRepositoryIDs: selectedRepositoryIDs,
            isSaving: isSaving
        )
    }

    private var repositoryOptions: [WorkplaceSelectableRepository] {
        WorkplaceSelectableRepositoryFactory.editOptions(
            workplace: workplace,
            repositories: repositories,
            syncStates: syncStates
        )
    }

    init(
        workplace: Workplace,
        repositories: [RepositoryConfig],
        syncStates: [RepositorySyncState],
        onSave: @escaping (String, [UUID], String?, WorkplaceOperationProgressHandler?) async throws -> Void
    ) {
        self.workplace = workplace
        self.repositories = repositories
        self.syncStates = syncStates
        self.onSave = onSave
        _baseline = State(initialValue: workplace)
        // 勾选初值只取表单里真实可见的选项:孤儿 sync state 若因重名被 editOptions 跳过,
        // 它在 baseline 里却不可取消——提交时会被当成"移除"删目录却不弹确认。
        // 用可见选项交集后,这类隐形项会进入 removedCount,从而正常触发移除确认。
        let visibleOptionIDs = Set(
            WorkplaceSelectableRepositoryFactory.editOptions(
                workplace: workplace,
                repositories: repositories,
                syncStates: syncStates
            ).map(\.id)
        )
        _selectedRepositoryIDs = State(initialValue: Set(workplace.selectedRepositoryIDs).intersection(visibleOptionIDs))
        _name = State(initialValue: workplace.name)
        _branch = State(initialValue: workplace.branch ?? "")
    }

    private var orderedSelectedRepositoryIDs: [UUID] {
        repositoryOptions.map(\.id).filter { selectedRepositoryIDs.contains($0) }
    }

    private var normalizedBranch: String? {
        WorkplaceFormTextNormalization.normalizedOptionalText(branch)
    }

    @MainActor
    private func submitEdit() async {
        guard presentationState.canSubmit else { return }
        // 取消勾选会让保存流程删除对应仓库的本地目录(含未提交改动),
        // 表单里唯一的破坏性动作只有一条内联警告,挡不住误点——保存前强制确认。
        guard presentationState.removedRepositoryCount > 0 else {
            await performSave()
            return
        }
        isConfirmingRepositoryRemoval = true
    }

    @MainActor
    private func performSave() async {
        isConfirmingRepositoryRemoval = false
        isSaving = true
        feedback = nil
        operationProgress = nil
        defer {
            isSaving = false
            operationProgress = nil
            saveTask = nil
        }

        do {
            try await onSave(
                name,
                orderedSelectedRepositoryIDs,
                normalizedBranch,
                { progress in
                    operationProgress = progress
                }
            )
            dismiss()
        } catch is CancellationError {
            // 取消路径:Service 的 catch 已把本次改动整体回滚(删掉已启动的克隆目录、
            // 恢复改名/分支/被移出的仓库),这里只反馈并留在弹窗里让用户改完再存。
            feedback = CCSpaceFeedback(style: .info, message: "已中止保存，工作区已回滚到改动前的状态")
        } catch {
            feedback = CCSpaceFeedbackFactory.actionError(
                action: "保存工作区",
                error: error
            )
        }
    }

    var body: some View {
        // 派生状态每轮 body 只求值一次:每次读取都重跑分支名校验与整池排序。
        let state = presentationState

        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    WorkplaceFormFieldsSection(
                        title: "编辑工作区",
                        branchQuickHelp: "可选。清空会移除工作分支配置；修改工作分支名称后，会切换已保留的本地仓库，已在目标分支上的仓库会自动跳过。",
                        name: $name,
                        branch: $branch,
                        isDisabled: isSaving,
                        branchValidationError: state.branchValidationError,
                        nameHint: "名称会作为根目录下的文件夹名",
                        branchHint: "选填，统一切换分支时使用此名称",
                        onInputChanged: clearFeedback
                    )

                    WorkplaceRepositorySelectionSection(
                        repositories: repositoryOptions,
                        selectedIDs: selectedRepositoryIDs,
                        emptySubtitle: "",
                        searchText: $repositorySearchText,
                        isDisabled: isSaving,
                        onToggle: toggleSelection
                    )

                    if let removalWarningFeedback = state.removalWarningFeedback {
                        CCSpaceFeedbackBanner(feedback: removalWarningFeedback)
                    }

                    if let changeSummaryFeedback = state.changeSummaryFeedback {
                        CCSpaceFeedbackBanner(feedback: changeSummaryFeedback)
                    }

                    if let branchChangeFeedback = state.branchChangeFeedback {
                        CCSpaceFeedbackBanner(feedback: branchChangeFeedback)
                    }

                    if let shownFeedback = feedback {
                        CCSpaceFeedbackBanner(feedback: shownFeedback, onClose: { self.feedback = nil })
                    }
                }
                .padding(16)
            }

            Divider()

            WorkplaceFormFooter(
                submitTitle: "保存",
                submittingTitle: "保存中",
                isSubmitting: isSaving,
                isSubmitDisabled: !state.canSubmit,
                progress: operationProgress,
                // 保存中取消按钮改用作"中止":中止走 saveTask?.cancel() 的回滚通道,
                // 而不是留下半途改动直接关窗。
                onCancel: {
                    if isSaving {
                        saveTask?.cancel()
                    } else {
                        dismiss()
                    }
                },
                onSubmit: {
                    saveTask = Task {
                        await submitEdit()
                    }
                }
            )
        }
        // 弹窗尺寸固定 520×560:与创建工作区同值(两处一起改才对齐),宽高均不可拖拽。
        // 底部按钮在滚动区之外,降高度只缩中间列表的可视范围;仓库多到超出时走外层 ScrollView。
        .frame(width: 520, height: 560)
        .navigationTitle("编辑工作区")
        .ccspaceAutoDismissFeedback($feedback)
        .interactiveDismissDisabled(isSaving)
        .onDisappear {
            // 宿主销毁/窗口关闭时不留保存任务继续回写已销毁视图;取消走 Service 的整单回滚。
            saveTask?.cancel()
            saveTask = nil
        }
        .confirmationDialog(
            "确认保存这些改动？",
            isPresented: $isConfirmingRepositoryRemoval,
            titleVisibility: .visible
        ) {
            Button("移除仓库并删除本地目录", role: .destructive) {
                saveTask = Task {
                    await performSave()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将移除 \(presentationState.removedRepositoryCount) 个仓库，其本地目录如已存在会一并删除（包含未提交的改动），此操作不可撤销。")
        }
    }

    private func clearFeedback() {
        feedback = nil
    }

    private func toggleSelection(_ id: UUID) {
        clearFeedback()
        if selectedRepositoryIDs.contains(id) {
            selectedRepositoryIDs.remove(id)
        } else {
            selectedRepositoryIDs.insert(id)
        }
    }
}
