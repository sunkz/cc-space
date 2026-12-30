import Foundation
import os

private let workplaceRuntimeLog = Logger(
    subsystem: "com.ccspace.app",
    category: "WorkplaceRuntimeService"
)

@MainActor
struct WorkplaceRuntimeService {
    nonisolated private static let maxConcurrentBatchTasks = 4

    /// 手动 Stash 的消息前缀,与切分支安全流程的自动 Stash 消息区分。
    nonisolated private static let manualStashMessage = "CCSpace 手动暂存"

    let workplaceStore: WorkplaceStore
    let syncCoordinator: SyncCoordinator
    let workplaceRootPath: String

    init(
        workplaceStore: WorkplaceStore,
        syncCoordinator: SyncCoordinator,
        workplaceRootPath: String = ""
    ) {
        self.workplaceStore = workplaceStore
        self.syncCoordinator = syncCoordinator
        self.workplaceRootPath = workplaceRootPath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func pullRepositories(in workplace: Workplace, repositoryID: UUID? = nil) async -> RepositoryPullResult {
        guard isManagedWorkplace(workplace) else {
            return RepositoryPullResult(successCount: 0, failedCount: 0, skippedCount: 0)
        }

        let targetStates = await managedStates(
            in: workplace,
            repositoryID: repositoryID,
            requiresLocalDirectory: true
        )
        return await syncCoordinator.pullRepositories(
            syncStates: targetStates,
            workplaceStore: workplaceStore
        )
    }

    func retryClone(repository: RepositoryConfig, in workplace: Workplace) async throws {
        try ensureManagedWorkplace(workplace)
        let localPath = try WorkplaceStore.repositoryPath(
            workplacePath: workplace.path,
            repositoryName: repository.effectiveDirectoryName
        )

        // 与 push/切分支/拉取共用 per-path 锁,从删目录到 clone 完成整段互斥:
        // clone 自身不加锁,锁一释放 pull/push 就能插进半成品目录。
        let fileSystemService = syncCoordinator.fileSystemService
        let lock = RepositoryOperationLock.shared
        try await lock.acquire(path: localPath)
        // 取消回滚需要恢复入口状态,先留下原行快照。
        let originalRow = workplaceStore.syncStates.first(where: {
            $0.workplaceID == workplace.id && $0.repositoryID == repository.id
        })
        // 持锁后立即把该行标为 .cloning 瞬态:删目录→克隆要数分钟,没有瞬态的话磁盘刷新会把
        // 这行归为"本地仓库缺失"的假失败(瞬态行被刷新豁免)。
        workplaceStore.setSyncStatus(.cloning, for: workplace.id, repositoryIDs: [repository.id])
        let retriedStates: [RepositorySyncState]
        do {
            // 破坏性删除前在锁内紧邻复检(TOCTOU):等锁期间路径可能被替换成符号链接。
            try LocalPathSafety.validateStrictlyContainedPath(localPath, within: workplace.path)
            try await Self.removeItemOffMainThread(fileSystemService, at: localPath)
            retriedStates = try await syncCoordinator.cloneRepositories(
                repositories: [repository],
                workplace: workplace
            )
        } catch is CancellationError {
            await lock.release(path: localPath)
            // 取消不是失败:恢复入口状态并原样上抛,与 push/pull/批量切分支的取消口径一致。
            if let originalRow, var row = workplaceStore.syncStates.first(where: {
                $0.workplaceID == workplace.id && $0.repositoryID == repository.id
            }) {
                row.status = originalRow.status
                row.lastError = originalRow.lastError
                let localPathForProbe = localPath
                row.hasLocalDirectory = await Task.detached(priority: .userInitiated) {
                    FileManager.default.fileExists(atPath: localPathForProbe)
                }.value
                workplaceStore.updateSyncStates([row])
            }
            throw CancellationError()
        } catch {
            await lock.release(path: localPath)
            // 瞬态必须归位成本轮失败:本进程内没有驱动器会把 .cloning 改回终态
            // (重启归位在解码路径,帮不了这次会话)。
            if var row = workplaceStore.syncStates.first(where: {
                $0.workplaceID == workplace.id && $0.repositoryID == repository.id
            }) {
                row.status = .failed
                row.lastError = UserFacingError.message(for: error)
                // 探测可能落在网盘/外置盘上,单次 fileExists 就能阻塞主线程数秒。
                let localPathForProbe = localPath
                let directoryExists = await Task.detached(priority: .userInitiated) {
                    FileManager.default.fileExists(atPath: localPathForProbe)
                }.value
                row.hasLocalDirectory = directoryExists
                workplaceStore.updateSyncStates([row])
            }
            throw error
        }
        await lock.release(path: localPath)

        // 按 key 增量更新,不用 await 之后的快照整体替换:clone 耗时数分钟,
        // 期间磁盘刷新/单仓 push 写入的状态会被这份快照覆盖(lost update)。
        workplaceStore.updateSyncStates(retriedStates)
    }

    func pushRepositories(in workplace: Workplace) async throws -> WorkplaceBatchOperationResult {
        try ensureManagedWorkplace(workplace)
        let states = await switchableStates(in: workplace)
        guard states.isEmpty == false else {
            throw WorkplaceRuntimeServiceError.noLocalRepositories
        }

        let gitService = syncCoordinator.gitService
        let results: [BatchPushOperationResult] = await runConcurrentStateOperations(
            states,
            onLockCancelled: { state in
                // 取消不是失败:行保持原状态,持久化侧按字段增量合并自然跳过落库;
                // 汇总单列 cancelled,与业务跳过区分,反馈文案如实说"已取消"。
                .cancelled(state)
            },
            onUnexpectedLockError: { state, error in
                .failed(Self.failedState(from: state, errorMessage: UserFacingError.message(for: error)))
            }
        ) { state in
            do {
                let branchStatus = try await Self.pushBranchStatus(state, gitService: gitService)
                guard Self.shouldPushBranch(branchStatus) else {
                    return .skipped(Self.normalizedSkippedPushState(from: state))
                }

                try await gitService.push(in: state.localPath, branchStatus: branchStatus)
                return .pushed(Self.succeededState(from: state, touchLastSyncedAt: true))
            } catch is CancellationError {
                // git 进程做到一半被取消同样不是业务失败:不落 .failed,以免把正常取消持久化成红色错误。
                return .cancelled(state)
            } catch {
                return .failed(
                    Self.failedState(
                        from: state,
                        errorMessage: UserFacingError.message(for: error)
                    )
                )
            }
        }

        // 持久化走防抖写盘,不会失败。按"操作前快照 vs 结果"的字段增量合并回写,
        // 不用操作前整行快照覆盖(lost update)。
        persistBatchChanges(states: states, results: results)

        let summary = results.summarize()
        return WorkplaceBatchOperationResult(
            successCount: summary.successCount,
            failedCount: summary.failedCount,
            skippedCount: summary.skippedCount,
            cancelledCount: summary.cancelledCount,
            failedNames: summary.failedNames
        )
    }

    func pushRepository(
        for state: RepositorySyncState,
        in workplace: Workplace
    ) async throws -> RepositoryPushOutcome {
        try ensureManagedLocalRepositoryExists(for: state, in: workplace)

        let gitService = syncCoordinator.gitService
        do {
            let pushed = try await RepositoryOperationLock.shared.withLock(path: state.localPath) { () -> Bool in
                let branchStatus = try await Self.pushBranchStatus(state, gitService: gitService)
                guard Self.shouldPushBranch(branchStatus) else {
                    return false
                }
                try await gitService.push(in: state.localPath, branchStatus: branchStatus)
                return true
            }
            guard pushed else {
                // 跳过也按成功口径回写,清掉陈旧的失败标记。
                persistStateChange(from: state, to: Self.normalizedSkippedPushState(from: state))
                return .skipped
            }
            var updatedState = state
            updatedState.status = .success
            updatedState.lastSyncedAt = .now
            updatedState.lastError = nil
            persistStateChange(from: state, to: updatedState)
            return .pushed
        } catch let error as CancellationError {
            // 取消不是失败:本方法未预标瞬态、行从未被改动,不落 .failed("操作已取消"),原样上抛。
            throw error
        } catch {
            var updatedState = state
            updatedState.status = .failed
            updatedState.lastError = UserFacingError.message(for: error)
            persistStateChange(from: state, to: updatedState)
            throw error
        }
    }

    func switchBranch(
        for state: RepositorySyncState,
        in workplace: Workplace,
        to branch: String
    ) async throws {
        let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedBranch.isEmpty == false else {
            throw WorkplaceRuntimeServiceError.emptyBranch
        }
        try ensureManagedLocalRepositoryExists(for: state, in: workplace)

        let gitService = syncCoordinator.gitService

        // "切换中"立即落库:远端分支切换可能带一次单 ref fetch(网络,数秒),
        // 行上必须马上出现转轮;进程被杀则由解码兜底归位 .idle。
        workplaceStore.setSyncStatus(.switching, for: state.workplaceID, repositoryIDs: [state.repositoryID])

        do {
            try await RepositoryOperationLock.shared.withLock(path: state.localPath) {
                if await Self.isCurrentBranch(trimmedBranch, for: state, gitService: gitService) {
                    return
                }

                try await GitWorktreeSafety.withCleanWorkingTree(
                    in: state.localPath,
                    gitService: gitService,
                    blockedOperation: .switchBranch
                ) {
                    try await gitService.checkoutBranch(trimmedBranch, in: state.localPath)
                }
            }
            var updatedState = state
            updatedState.status = .success
            updatedState.lastError = nil
            persistStateChange(from: state, to: updatedState, premarkedTransient: .switching)
        } catch let error as CancellationError {
            // 取消时把本操作预标的 .switching 归位回操作前终态,不落 .failed("操作已取消")。
            persistStateChange(from: state, to: state, premarkedTransient: .switching)
            throw error
        } catch {
            var updatedState = state
            updatedState.status = .failed
            updatedState.lastError = UserFacingError.message(for: error)
            persistStateChange(from: state, to: updatedState, premarkedTransient: .switching)
            throw error
        }
    }

    func switchRepositoryToWorkBranch(
        for state: RepositorySyncState,
        in workplace: Workplace,
        workBranch: String
    ) async throws -> String {
        let trimmedBranch = workBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedBranch.isEmpty == false else {
            throw WorkplaceRuntimeServiceError.emptyBranch
        }

        try await switchBranch(for: state, in: workplace, to: trimmedBranch)
        return trimmedBranch
    }

    func switchRepositoryToDefaultBranch(
        for state: RepositorySyncState,
        in workplace: Workplace
    ) async throws -> String {
        try ensureManagedLocalRepositoryExists(for: state, in: workplace)

        let gitService = syncCoordinator.gitService
        guard let defaultBranch = await gitService.defaultBranch(in: state.localPath) else {
            throw WorkplaceRuntimeServiceError.missingDefaultBranch
        }

        try await switchBranch(for: state, in: workplace, to: defaultBranch)
        return defaultBranch
    }

    /// 创建分支并切换(脏工作区的改动会原样带到新分支,无需 Stash);
    /// `base` 为 .currentHead 时基于仓库当前 HEAD(等价 `git checkout -b`),否则基于该分支。
    func createBranch(
        for state: RepositorySyncState,
        in workplace: Workplace,
        to branch: String,
        base: BranchBaseKind = .currentHead
    ) async throws {
        let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedBranch.isEmpty == false else {
            throw WorkplaceRuntimeServiceError.emptyBranch
        }
        try ensureManagedLocalRepositoryExists(for: state, in: workplace)

        let gitService = syncCoordinator.gitService
        do {
            try await RepositoryOperationLock.shared.withLock(path: state.localPath) {
                switch base {
                case .currentHead:
                    try await gitService.createLocalBranch(trimmedBranch, in: state.localPath)
                case .localBranch(let baseBranch):
                    let trimmedBase = baseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmedBase.isEmpty {
                        try await gitService.createLocalBranch(trimmedBranch, in: state.localPath)
                    } else {
                        try await gitService.createBranch(trimmedBranch, fromRev: trimmedBase, in: state.localPath)
                    }
                case .remoteBranch(let baseBranch):
                    let trimmedBase = baseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmedBase.isEmpty {
                        try await gitService.createLocalBranch(trimmedBranch, in: state.localPath)
                    } else {
                        try await gitService.createBranch(
                            fromRemoteBranch: trimmedBranch,
                            baseBranch: trimmedBase,
                            in: state.localPath
                        )
                    }
                }
            }
            var updatedState = state
            updatedState.status = .success
            updatedState.lastError = nil
            persistStateChange(from: state, to: updatedState)
        } catch let error as CancellationError {
            throw error
        } catch {
            var updatedState = state
            updatedState.status = .failed
            updatedState.lastError = UserFacingError.message(for: error)
            persistStateChange(from: state, to: updatedState)
            throw error
        }
    }

    /// 删除本地分支;当前分支不可删除(界面已隐藏入口,这里兜底给出明确报错)。
    func deleteBranch(
        for state: RepositorySyncState,
        in workplace: Workplace,
        branch: String
    ) async throws {
        let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedBranch.isEmpty == false else {
            throw WorkplaceRuntimeServiceError.emptyBranch
        }
        try ensureManagedLocalRepositoryExists(for: state, in: workplace)

        let gitService = syncCoordinator.gitService
        do {
            try await RepositoryOperationLock.shared.withLock(path: state.localPath) {
                if await Self.isCurrentBranch(trimmedBranch, for: state, gitService: gitService) {
                    throw WorkplaceRuntimeServiceError.cannotDeleteCurrentBranch
                }
                try await gitService.deleteLocalBranch(trimmedBranch, in: state.localPath)
            }
            var updatedState = state
            updatedState.status = .success
            updatedState.lastError = nil
            persistStateChange(from: state, to: updatedState)
        } catch let error as CancellationError {
            throw error
        } catch {
            var updatedState = state
            updatedState.status = .failed
            updatedState.lastError = UserFacingError.message(for: error)
            persistStateChange(from: state, to: updatedState)
            throw error
        }
    }

    /// 删除远端分支(向 origin 推送删除引用,影响所有协作者;界面已二次确认)。
    func deleteRemoteBranch(
        for state: RepositorySyncState,
        in workplace: Workplace,
        branch: String
    ) async throws {
        let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedBranch.isEmpty == false else {
            throw WorkplaceRuntimeServiceError.emptyBranch
        }
        try ensureManagedLocalRepositoryExists(for: state, in: workplace)

        let gitService = syncCoordinator.gitService
        do {
            try await RepositoryOperationLock.shared.withLock(path: state.localPath) {
                try await gitService.deleteRemoteBranch(trimmedBranch, in: state.localPath)
            }
            var updatedState = state
            updatedState.status = .success
            updatedState.lastError = nil
            persistStateChange(from: state, to: updatedState)
        } catch let error as CancellationError {
            throw error
        } catch {
            var updatedState = state
            updatedState.status = .failed
            updatedState.lastError = UserFacingError.message(for: error)
            persistStateChange(from: state, to: updatedState)
            throw error
        }
    }

    /// 手动 Stash 当前改动(含 untracked)。
    func stashChanges(
        for state: RepositorySyncState,
        in workplace: Workplace
    ) async throws {
        try ensureManagedLocalRepositoryExists(for: state, in: workplace)

        let gitService = syncCoordinator.gitService
        do {
            try await RepositoryOperationLock.shared.withLock(path: state.localPath) {
                // 干净工作区下 `git stash push` 不报错也不产生 Stash,提前给出明确提示。
                guard let branchStatus = await gitService.branchStatus(in: state.localPath) else {
                    throw WorkplaceRuntimeServiceError.unreadableGitStatus
                }
                guard branchStatus.hasUncommittedChanges else {
                    throw WorkplaceRuntimeServiceError.nothingToStash
                }

                try await gitService.stashPush(in: state.localPath, message: Self.manualStashMessage)
            }
            var updatedState = state
            updatedState.status = .success
            updatedState.lastError = nil
            persistStateChange(from: state, to: updatedState)
        } catch let error as CancellationError {
            throw error
        } catch {
            var updatedState = state
            updatedState.status = .failed
            updatedState.lastError = UserFacingError.message(for: error)
            persistStateChange(from: state, to: updatedState)
            throw error
        }
    }

    /// 按位置操作 stash 前的对账:弹窗里的 index 来自**打开那一刻**的列表快照,期间外部
    /// `git stash push/drop` 会让同一位置指向另一条(drop 错条不可恢复);已持仓库锁,重读列表校验。
    nonisolated private static func ensureStashEntryMatches(
        _ entry: GitStashEntry,
        gitService: any GitServicing,
        directory: String
    ) async throws {
        // nil = 读取失败:此时**不能**当作"栈里没有这条"放行,对账正是为了拦住这一点。
        guard let entries = await gitService.stashList(in: directory) else {
            throw WorkplaceRuntimeServiceError.stashListChanged
        }
        guard let current = entries.first(where: { $0.index == entry.index }) else {
            throw WorkplaceRuntimeServiceError.stashListChanged
        }
        // 首选按 stash 对象 ID 对账:位置(stash@{n})是易变身份,消息+时间可能完全相同
        // (同一次 `git stash push -m` 连点两次);列表不含 %H 时才退化为消息+时间比对。
        if let expectedObjectID = entry.objectID, let currentObjectID = current.objectID {
            guard expectedObjectID == currentObjectID else {
                throw WorkplaceRuntimeServiceError.stashListChanged
            }
            return
        }
        guard current.message == entry.message, current.date == entry.date else {
            throw WorkplaceRuntimeServiceError.stashListChanged
        }
    }

    /// 恢复指定位置的 Stash 并从列表移除;冲突时 Stash 会被 git 保留。
    func popStash(
        entry: GitStashEntry,
        for state: RepositorySyncState,
        in workplace: Workplace
    ) async throws {
        try ensureManagedLocalRepositoryExists(for: state, in: workplace)

        let gitService = syncCoordinator.gitService
        do {
            try await RepositoryOperationLock.shared.withLock(path: state.localPath) {
                try await Self.ensureStashEntryMatches(
                    entry,
                    gitService: gitService,
                    directory: state.localPath
                )
                try await gitService.popStash(at: entry.index, in: state.localPath)
            }
            var updatedState = state
            updatedState.status = .success
            updatedState.lastError = nil
            persistStateChange(from: state, to: updatedState)
        } catch let error as CancellationError {
            throw error
        } catch {
            var updatedState = state
            updatedState.status = .failed
            updatedState.lastError = UserFacingError.message(for: error)
            persistStateChange(from: state, to: updatedState)
            throw error
        }
    }

    /// 删除指定位置的 Stash,不可恢复。
    func dropStash(
        entry: GitStashEntry,
        for state: RepositorySyncState,
        in workplace: Workplace
    ) async throws {
        try ensureManagedLocalRepositoryExists(for: state, in: workplace)

        let gitService = syncCoordinator.gitService
        do {
            try await RepositoryOperationLock.shared.withLock(path: state.localPath) {
                try await Self.ensureStashEntryMatches(
                    entry,
                    gitService: gitService,
                    directory: state.localPath
                )
                try await gitService.dropStash(at: entry.index, in: state.localPath)
            }
            var updatedState = state
            updatedState.status = .success
            updatedState.lastError = nil
            persistStateChange(from: state, to: updatedState)
        } catch let error as CancellationError {
            throw error
        } catch {
            var updatedState = state
            updatedState.status = .failed
            updatedState.lastError = UserFacingError.message(for: error)
            persistStateChange(from: state, to: updatedState)
            throw error
        }
    }

    /// 中止单仓库进行中的合并/变基等操作(调用方需已二次确认),返回被中止的操作。
    func abortInterruptedOperation(
        for state: RepositorySyncState,
        in workplace: Workplace
    ) async throws -> GitInterruptedOperation {
        try ensureManagedLocalRepositoryExists(for: state, in: workplace)

        let gitService = syncCoordinator.gitService
        do {
            let operation = try await RepositoryOperationLock.shared.withLock(path: state.localPath) {
                try await gitService.abortInterruptedOperation(in: state.localPath)
            }
            var updatedState = state
            updatedState.status = .success
            updatedState.lastError = nil
            persistStateChange(from: state, to: updatedState)
            return operation
        } catch let error as CancellationError {
            throw error
        } catch {
            var updatedState = state
            updatedState.status = .failed
            updatedState.lastError = UserFacingError.message(for: error)
            persistStateChange(from: state, to: updatedState)
            throw error
        }
    }

    func switchRepositoriesToWorkBranch(
        in workplace: Workplace
    ) async throws -> WorkplaceBatchOperationResult {
        try ensureManagedWorkplace(workplace)
        let trimmedBranch = workplace.branch?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard trimmedBranch.isEmpty == false else {
            throw WorkplaceRuntimeServiceError.emptyBranch
        }

        return try await switchRepositoriesToBranch(trimmedBranch, in: workplace)
    }

    /// 所有仓库切换到同一分支;本地不存在该分支时,经 `checkoutBranch` 回退链
    /// 跟踪远端同名分支或从当前 HEAD 新建(批量"新建分支"入口)。
    func switchRepositoriesToBranch(
        _ branch: String,
        in workplace: Workplace
    ) async throws -> WorkplaceBatchOperationResult {
        try ensureManagedWorkplace(workplace)
        let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedBranch.isEmpty == false else {
            throw WorkplaceRuntimeServiceError.emptyBranch
        }

        let states = await switchableStates(in: workplace)
        guard states.isEmpty == false else {
            throw WorkplaceRuntimeServiceError.noLocalRepositories
        }

        return await switchRepositories(states) { _ in
            .success(trimmedBranch)
        }
    }

    func switchRepositoriesToDefaultBranch(
        in workplace: Workplace
    ) async throws -> WorkplaceBatchOperationResult {
        try ensureManagedWorkplace(workplace)
        let states = await switchableStates(in: workplace)
        guard states.isEmpty == false else {
            throw WorkplaceRuntimeServiceError.noLocalRepositories
        }

        let gitService = syncCoordinator.gitService
        return await switchRepositories(states) { state in
            guard let branch = await gitService.defaultBranch(in: state.localPath) else {
                return .failure(WorkplaceRuntimeServiceError.missingDefaultBranch.localizedDescription)
            }
            return .success(branch)
        }
    }

    func mergeDefaultBranchIntoCurrent(
        for state: RepositorySyncState,
        in workplace: Workplace
    ) async throws -> GitMergeDefaultBranchOutcome {
        try ensureManagedLocalRepositoryExists(for: state, in: workplace)

        let gitService = syncCoordinator.gitService

        do {
            let outcome = try await RepositoryOperationLock.shared.withLock(path: state.localPath) { () -> GitMergeDefaultBranchOutcome in
                if await Self.shouldSkipMergeDefaultBranch(for: state, gitService: gitService) {
                    return .skipped
                }

                try await GitWorktreeSafety.withCleanWorkingTree(
                    in: state.localPath,
                    gitService: gitService,
                    blockedOperation: .mergeDefaultBranchIntoCurrent
                ) {
                    _ = try await gitService.mergeDefaultBranchIntoCurrent(in: state.localPath)
                }
                return .merged
            }
            var updatedState = state
            updatedState.status = .success
            updatedState.lastError = nil
            persistStateChange(from: state, to: updatedState)
            return outcome
        } catch let error as CancellationError {
            throw error
        } catch {
            var updatedState = state
            updatedState.status = .failed
            updatedState.lastError = UserFacingError.message(for: error)
            persistStateChange(from: state, to: updatedState)
            throw error
        }
    }

    /// 收集落在 `rootPath` 之下的路径(可选再排除已持锁集合 `excludingLocked`)。
    /// containment 要逐级 lstat/stat + 解析符号链接,单次可达数百毫秒;对工作区全量状态行做
    /// 整表遍历,在网盘/外置盘上足以冻结主线程数分钟。因此入参必须是**主线程取好的内存快照**,
    /// 判定本身放后台执行。
    private static func treePaths(
        snapshot: [String],
        within rootPath: String,
        excludingLocked heldKeys: Set<String>? = nil
    ) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            snapshot.compactMap { candidate -> String? in
                guard LocalPathSafety.isWithinDirectory(candidate, rootPath: rootPath) else { return nil }
                if let heldKeys,
                   heldKeys.contains(LocalPathSafety.canonicalLockKey(for: candidate)) {
                    return nil
                }
                return candidate
            }
        }.value
    }

    func deleteWorkplace(_ workplace: Workplace, removeLocalDirectories: Bool) async throws {
        let originalStates = workplaceStore.syncStates.filter { $0.workplaceID == workplace.id }

        if removeLocalDirectories {
            do {
                try ensureManagedWorkplace(workplace)
            } catch {
                let deleteError = WorkplaceDeletionError.unmanagedPath(
                    workplacePath: workplace.path,
                    rootPath: workplaceRootPath
                )
                workplaceRuntimeLog.error(
                    "event=delete_workplace_blocked root_path=\(self.workplaceRootPath, privacy: .public) workplace_path=\(workplace.path, privacy: .public)"
                )
                throw deleteError
            }
            // 递归删除会打进树内子工作区:其本地仓库有未提交改动时会被一并删除,且记录随后失效。
            // 与改名路径的 nestedWorkplaceBlocksRename 保持同一 fail-closed 口径。
            if let nested = workplaceStore.workplaces.first(where: { candidate in
                candidate.id != workplace.id &&
                    LocalPathSafety.isWithinDirectory(candidate.path, rootPath: workplace.path)
            }) {
                throw WorkplaceDeletionError.nestedWorkplacePresent(name: nested.name)
            }
            let repoIDs = Set(originalStates.map(\.repositoryID))
            workplaceStore.setSyncStatus(.removing, for: workplace.id, repositoryIDs: repoIDs)

            do {
                // 删除整棵工作区目录必须与 pull/push/切分支等写路径互斥,否则并发操作会打进
                // 正在被删的目录;锁 key 精确匹配,只锁工作区根罩不住仓库级写操作,
                // 须把目录自身与树内每条仓库 localPath 一起加锁。
                let fileSystemService = syncCoordinator.fileSystemService
                let workplacePath = workplace.path
                let ownStatePaths = originalStates.map(\.localPath)
                let rootPath = workplaceRootPath
                // 树内锁路径取所有 localPath 落在被删目录之下的状态行,不只本工作区的行:
                // 递归删除同样会打进嵌套子工作区(A 内可有 A/B)仓库的 pull/push。
                // 等锁可达数分钟、期间会有新行落进树内:每次拿到锁后重取,漏了就带并集重试。
                for attempt in 1...Self.deletionLockRecheckAttempts {
                    let candidatePaths = workplaceStore.syncStates.map(\.localPath)
                    let containedStatePaths = await Self.treePaths(
                        snapshot: candidatePaths,
                        within: workplacePath
                    )
                    let lockedPaths = [workplacePath] + ownStatePaths + containedStatePaths
                    let missedPaths: [String] = try await RepositoryOperationLock.shared
                        .withLockPaths(lockedPaths) { () -> [String] in
                            // 等锁期间路径可能被替换(symlink 换向、根目录变更),锁前的 containment
                            // 结论已失效:破坏性删除必须在锁内、紧邻执行前用**严格**包含判定复检
                            // ——记录路径被篡改成恰好等于受管根时,不把"等于根"算作受管才不会删掉整棵根。
                            try LocalPathSafety.validateStrictlyContainedPath(
                                workplacePath,
                                within: rootPath
                            )
                            let heldKeys = Set(lockedPaths.map { LocalPathSafety.canonicalLockKey(for: $0) })
                            let liveCandidatePaths = await MainActor.run {
                                workplaceStore.syncStates.map(\.localPath)
                            }
                            let lateArrivals = await Self.treePaths(
                                snapshot: liveCandidatePaths,
                                within: workplacePath,
                                excludingLocked: heldKeys
                            )
                            guard lateArrivals.isEmpty else { return lateArrivals }
                            // 整棵工作区目录树的递归删除可能耗时数分钟,移出主线程执行。
                            try await Self.removeItemOffMainThread(
                                fileSystemService,
                                at: workplacePath
                            )
                            return []
                        }
                    guard missedPaths.isEmpty else {
                        guard attempt < Self.deletionLockRecheckAttempts else {
                            throw WorkplaceDeletionError.treeChangingDuringRemoval(
                                path: workplacePath,
                                paths: missedPaths
                            )
                        }
                        continue
                    }
                    break
                }
            } catch {
                // 磁盘可能是**半删**状态(递归删除中途 EACCES):原样恢复"目录健在"的旧行
                // 会让 UI 呈假健康,要先按实探测再回滚。
                let restoredStates = await Self.probeStatesForRollback(
                    originalStates,
                    failureReason: UserFacingError.message(for: error)
                )
                // 回滚走防抖写盘不会失败;若不落库,状态会长期停在 .removing(UI 一直"进行中")。
                // 探测发生在放锁之后,期间并发回写可能已改这些行:按"删除前快照 → 探测结果"做
                // 字段级增量合并落到最新行上(口径同批量操作收口),整区覆盖会把别人的最新写入抹掉。
                let originalByRepositoryID = Dictionary(
                    originalStates.map { ($0.repositoryID, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                let latestByRepositoryID = Dictionary(
                    workplaceStore.syncStates
                        .filter { $0.workplaceID == workplace.id }
                        .map { ($0.repositoryID, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                var rolledBackStates: [RepositorySyncState] = []
                for restored in restoredStates {
                    guard let original = originalByRepositoryID[restored.repositoryID],
                          let latest = latestByRepositoryID[restored.repositoryID],
                          let merged = RepositorySyncState.merging(
                              updated: restored,
                              onto: original,
                              in: latest,
                              premarkedTransient: .removing
                          ) else { continue }
                    rolledBackStates.append(merged)
                }
                workplaceStore.updateSyncStates(rolledBackStates)
                let deleteError = WorkplaceDeletionError.fromRemovalError(
                    error,
                    path: workplace.path
                )
                workplaceRuntimeLog.error(
                    "event=delete_workplace_remove_failed workplace_path=\(workplace.path, privacy: .public) reason=\(deleteError.localizedDescription, privacy: .public)"
                )
                throw deleteError
            }
        }

        try workplaceStore.deleteWorkplace(workplace.id)
    }

    private func ensureManagedWorkplace(_ workplace: Workplace) throws {
        // 严格包含:工作区路径不得等于受管根本身,否则后续递归删除会把整棵根删掉。
        try LocalPathSafety.validateStrictlyContainedPath(
            workplace.path,
            within: workplaceRootPath
        )
    }

    private func ensureManagedLocalRepositoryExists(
        for state: RepositorySyncState,
        in workplace: Workplace
    ) throws {
        try ensureManagedWorkplace(workplace)
        // 严格包含:仓库 localPath 不得等于工作区根本身(否则"移除仓库"会删掉整个工作区)。
        try LocalPathSafety.validateStrictlyContainedPath(
            state.localPath,
            within: workplace.path
        )
        guard state.hasLocalDirectory else {
            throw WorkplaceRuntimeServiceError.missingLocalRepository
        }
    }

    private func isManagedWorkplace(_ workplace: Workplace) -> Bool {
        if workplaceRootPath.isEmpty {
            workplaceRuntimeLog.warning("event=empty_root_path workplace_id=\(workplace.id) action=skipped")
            return false
        }
        return LocalPathSafety.isWithinDirectory(
            workplace.path,
            rootPath: workplaceRootPath
        )
    }

    /// containment 判定逐级 lstat + 解析符号链接,网盘/外置盘上单次可达数百毫秒:
    /// 先在主线程取内存快照,筛选与判定放后台,避免整表遍历冻结 UI(口径同 `treePaths`)。
    private func managedStates(
        in workplace: Workplace,
        repositoryID: UUID? = nil,
        requiresLocalDirectory: Bool
    ) async -> [RepositorySyncState] {
        let candidates = workplaceStore.syncStates.filter { state in
            guard state.workplaceID == workplace.id else { return false }
            guard repositoryID == nil || state.repositoryID == repositoryID else { return false }
            return requiresLocalDirectory == false || state.hasLocalDirectory
        }
        guard candidates.isEmpty == false else { return [] }
        let rootPath = workplace.path
        return await Task.detached(priority: .userInitiated) {
            candidates.filter { LocalPathSafety.isWithinDirectory($0.localPath, rootPath: rootPath) }
        }.value
    }

    private func switchableStates(in workplace: Workplace) async -> [RepositorySyncState] {
        await managedStates(in: workplace, requiresLocalDirectory: true)
    }

    nonisolated private static func pushBranchStatus(
        _ state: RepositorySyncState,
        gitService: GitServicing
    ) async throws -> GitBranchStatusSnapshot {
        guard let branchStatus = await gitService.branchStatus(in: state.localPath) else {
            throw WorkplaceRuntimeServiceError.unreadableGitStatus
        }
        return branchStatus
    }

    nonisolated private static func shouldPushBranch(_ branchStatus: GitBranchStatusSnapshot) -> Bool {
        branchStatus.hasUnpushedCommits || branchStatus.hasRemoteTrackingBranch == false
    }

    /// 终态回写(成功/失败同口径、尽力而为)按 key **增量合并**:`updated` 派生自操作前的行快照,
    /// 期间磁盘刷新/后台 pull 可能已更新该行,整行覆盖会造成 lost update;只应用本操作改动的字段。
    ///
    /// `premarkedTransient`:只归位本操作自己预标过的瞬态,不得强改其它在途操作的瞬态。
    private func persistStateChange(
        from original: RepositorySyncState,
        to updated: RepositorySyncState,
        premarkedTransient: SyncStatus? = nil
    ) {
        persistStateChanges([(original: original, updated: updated)], premarkedTransient: premarkedTransient)
    }

    /// 批量操作结果的增量回写。`ConcurrencyUtilities.runLimitedTasks` 按输入序号回填槽位、
    /// 返回顺序与输入严格对齐,states 与 results 可放心 zip 配对(同一工作区的行 key 唯一)。
    private func persistBatchChanges<Result: BatchOperationResult>(
        states: [RepositorySyncState],
        results: [Result],
        premarkedTransient: SyncStatus? = nil
    ) {
        persistStateChanges(
            zip(states, results).map { pair in
                (original: pair.0, updated: pair.1.updatedState)
            },
            premarkedTransient: premarkedTransient
        )
    }

    private func persistStateChanges(
        _ changes: [(original: RepositorySyncState, updated: RepositorySyncState)],
        premarkedTransient: SyncStatus?
    ) {
        var updates: [RepositorySyncState] = []
        updates.reserveCapacity(changes.count)
        for change in changes {
            // 行在 await 窗口内被去重/prune:有自身改动的行原样补录,无变化则不落库。
            guard let current = workplaceStore.syncStates.first(where: {
                $0.workplaceID == change.updated.workplaceID && $0.repositoryID == change.updated.repositoryID
            }) else {
                if RepositorySyncState.hasOwnChanges(from: change.original, to: change.updated) {
                    updates.append(change.updated)
                }
                continue
            }
            if let merged = RepositorySyncState.merging(
                updated: change.updated,
                onto: change.original,
                in: current,
                premarkedTransient: premarkedTransient
            ) {
                updates.append(merged)
            }
        }
        workplaceStore.updateSyncStates(updates)
    }

    /// 删除工作区时"锁内重收集树内路径"的最大轮次:每轮都要重新等锁,
    /// 轮次必须有上限,否则磁盘持续变化时删除会无限期挂住。
    static let deletionLockRecheckAttempts = 3

    /// 删除失败回滚时按磁盘实况刷新状态行:目录已不存在的行标失败并带上中断原因,其余只更新
    /// hasLocalDirectory。探测放后台——路径可能在网盘/外置盘上,单次 stat 也能阻塞主线程数秒。
    /// 局限:目录"存在但内容被删了一半"无法靠一次 stat 分辨。
    private static func probeStatesForRollback(
        _ states: [RepositorySyncState],
        failureReason: String
    ) async -> [RepositorySyncState] {
        guard states.isEmpty == false else { return states }
        let paths = states.map(\.localPath)
        let existsFlags = await Task.detached(priority: .userInitiated) {
            paths.map { FileManager.default.fileExists(atPath: $0) }
        }.value
        return states.enumerated().map { offset, state in
            var restored = state
            let exists = existsFlags[offset]
            restored.hasLocalDirectory = exists
            if exists == false {
                restored.status = .failed
                restored.lastError = failureReason
            }
            return restored
        }
    }

    /// 递归删除目录(大仓库可能耗时数分钟),放到主线程之外执行,避免冻结 UI。
    nonisolated private static func removeItemOffMainThread(
        _ fileSystem: any FileSystemServicing,
        at path: String
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            try fileSystem.removeItemIfExists(at: path)
        }.value
    }

    private func switchRepositories(
        _ states: [RepositorySyncState],
        resolveBranch: @escaping @Sendable (RepositorySyncState) async -> BatchBranchResolutionResult
    ) async -> WorkplaceBatchOperationResult {
        let gitService = syncCoordinator.gitService
        let results: [BatchBranchSwitchOperationResult] = await runConcurrentStateOperations(
            states,
            onLockCancelled: { state in
                .cancelled(state)
            },
            onUnexpectedLockError: { state, error in
                .failed(Self.failedState(from: state, errorMessage: UserFacingError.message(for: error)))
            }
        ) { state in
            switch await resolveBranch(state) {
            case .success(let branch):
                do {
                    if await Self.isCurrentBranch(branch, for: state, gitService: gitService) {
                        return .skipped(Self.succeededState(from: state))
                    }

                    // 单仓粒度的"切换中"转轮;闭包非 MainActor、Store 在主线程,须经 MainActor.run 中转。
                    let workplaceID = state.workplaceID
                    let repositoryID = state.repositoryID
                    await MainActor.run {
                        workplaceStore.setSyncStatus(
                            .switching,
                            for: workplaceID,
                            repositoryIDs: [repositoryID]
                        )
                    }

                    try await GitWorktreeSafety.withCleanWorkingTree(
                        in: state.localPath,
                        gitService: gitService,
                        blockedOperation: .switchBranch
                    ) {
                        try await gitService.checkoutBranch(branch, in: state.localPath)
                    }
                    return .success(Self.succeededState(from: state))
                } catch is CancellationError {
                    return .cancelled(state)
                } catch {
                    return .failed(
                        Self.failedState(
                            from: state,
                            errorMessage: UserFacingError.message(for: error)
                        )
                    )
                }
            case .failure(let message):
                return .failed(
                    Self.failedState(
                        from: state,
                        errorMessage: message
                    )
                )
            }
        }

        // 增量合并回写,不用操作前整行快照覆盖(lost update)。
        // 本批量操作只预标过 .switching:收口仅归位自己预标的行,不动其它在途操作的瞬态。
        persistBatchChanges(states: states, results: results, premarkedTransient: .switching)

        let summary = results.summarize()
        return WorkplaceBatchOperationResult(
            successCount: summary.successCount,
            failedCount: summary.failedCount,
            skippedCount: summary.skippedCount,
            cancelledCount: summary.cancelledCount,
            failedNames: summary.failedNames
        )
    }

    private func runConcurrentStateOperations<Result: Sendable>(
        _ states: [RepositorySyncState],
        onLockCancelled: @escaping @Sendable (RepositorySyncState) -> Result,
        onUnexpectedLockError: @escaping @Sendable (RepositorySyncState, any Error) -> Result,
        operation: @escaping @Sendable (RepositorySyncState) async -> Result
    ) async -> [Result] {
        let repoLock = RepositoryOperationLock.shared
        return await ConcurrencyUtilities.runLimitedTasks(
            states,
            maxConcurrentTasks: Self.maxConcurrentBatchTasks
        ) { state in
            do {
                return try await repoLock.withLock(path: state.localPath) {
                    await operation(state)
                }
            } catch is CancellationError {
                // 等锁期间任务被取消:操作未执行,由调用方给出取消语义的结果。
                return onLockCancelled(state)
            } catch {
                // 其余错误(锁自身异常等)不能冒充"已取消"——那会把真实失败静默
                // 报成取消;留痕后交由调用方落成失败态。
                workplaceRuntimeLog.error(
                    "event=concurrent_operation_unexpected_error reason=\(error.localizedDescription)"
                )
                return onUnexpectedLockError(state, error)
            }
        }
    }

    nonisolated private static func succeededState(
        from state: RepositorySyncState,
        touchLastSyncedAt: Bool = false
    ) -> RepositorySyncState {
        var updatedState = state
        updatedState.status = .success
        updatedState.lastError = nil
        if touchLastSyncedAt {
            updatedState.lastSyncedAt = .now
        }
        return updatedState
    }

    nonisolated private static func failedState(
        from state: RepositorySyncState,
        errorMessage: String
    ) -> RepositorySyncState {
        var updatedState = state
        updatedState.status = .failed
        updatedState.lastError = errorMessage
        return updatedState
    }

    nonisolated private static func normalizedSkippedPushState(
        from state: RepositorySyncState
    ) -> RepositorySyncState {
        guard state.status != .success || state.lastError != nil else {
            return state
        }

        var updatedState = state
        updatedState.status = .success
        updatedState.lastError = nil
        return updatedState
    }

    nonisolated private static func isCurrentBranch(
        _ branch: String,
        for state: RepositorySyncState,
        gitService: GitServicing
    ) async -> Bool {
        await gitService.currentBranch(in: state.localPath) == branch
    }

    nonisolated private static func shouldSkipMergeDefaultBranch(
        for state: RepositorySyncState,
        gitService: GitServicing
    ) async -> Bool {
        guard let defaultBranch = await gitService.defaultBranch(in: state.localPath) else {
            return false
        }
        return await isCurrentBranch(defaultBranch, for: state, gitService: gitService)
    }
}
