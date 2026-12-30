import Foundation
import os

private let externalRepositoryImportLog = Logger(
    subsystem: "com.ccspace.app",
    category: "ExternalRepositoryImport"
)

/// 磁盘上发现、但列表里还没有对应记录的 Git 目录。
struct GitDirectoryCandidate: Sendable, Equatable {
    let workplaceID: UUID
    let path: String
    let folderName: String
}

struct DiscoveredGitRepository: Sendable, Equatable {
    let workplaceID: UUID
    let path: String
    let folderName: String
    let gitURL: String
}

/// 导入计划里被放弃的目录及原因(交由调用方留痕,纯函数不写日志)。
struct ExternalRepositoryImportSkip: Sendable, Equatable {
    enum Reason: String, Sendable {
        case workplaceMissing
        case pathAlreadyTracked
        case repositoryAlreadyInWorkplace
        case invalidFolderName
        case emptyGitURL
        case directoryNameConflict
    }

    let reason: Reason
    let path: String
}

struct ExternalRepositoryImportResult: Sendable {
    let workplaces: [Workplace]
    let repositories: [RepositoryConfig]
    let syncStates: [RepositorySyncState]
    let skips: [ExternalRepositoryImportSkip]
    let importedCount: Int
    let changed: Bool
}

/// 把"用户手动拷进工作区目录的 Git 仓库"变成列表里的正式行(纯函数,不落盘、不起进程,交由调用方留痕)。
/// 只做两件事:`candidates`(磁盘事实 → 待处理目录)与 `importPlan`(待处理目录 + 远端地址 → 三份文档的新状态)。
enum ExternalRepositoryImport {
    /// 单个工作区每轮最多处理的候选目录数:发现阶段每个候选要起一次 `git remote get-url`,不能把刷新拖成长时间占用。
    static let maxCandidatesPerWorkplace = 32

    /// 枚举各工作区目录的**一级子目录**,挑出含 `.git` 且尚未被同步态跟踪的目录。
    /// 只看一级:仓库的正常形态就是 `工作区/仓库名`,更深层级(子模块、示例工程)列出来只是噪音。
    static func candidates(
        workplaces: [Workplace],
        syncStates: [RepositorySyncState],
        lockedPathKeys: Set<String> = []
    ) -> [GitDirectoryCandidate] {
        let fileManager = FileManager.default
        var discovered: [GitDirectoryCandidate] = []

        for workplace in workplaces {
            let workplacePath = LocalPathSafety.normalizedPath(workplace.path)
            guard workplacePath.isEmpty == false,
                  fileManager.fileExists(atPath: workplacePath) else { continue }
            // 工作区目录本身持锁说明创建/改名/删除正在进行,此刻的目录内容不是稳定事实。
            // 无在途锁(绝大多数轮次)时跳过 canonicalLockKey:它会逐级解析符号链接,每子目录一次开销可观。
            if lockedPathKeys.isEmpty == false,
               lockedPathKeys.contains(LocalPathSafety.canonicalLockKey(for: workplacePath)) {
                continue
            }

            let trackedPaths = Set(
                syncStates
                    .filter { $0.workplaceID == workplace.id }
                    .map { LocalPathSafety.normalizedPath($0.localPath) }
            )
            // "读不了目录"与"确实没有子项"必须可区分,否则"拷了仓库却没被发现"无从排查。
            let childNames: [String]
            do {
                childNames = try fileManager.contentsOfDirectory(atPath: workplacePath)
            } catch {
                externalRepositoryImportLog.error(
                    "event=enumerate_failed workplace_path=\(workplacePath) reason=\(error.localizedDescription, privacy: .public)"
                )
                continue
            }
            var workplaceCandidateCount = 0

            for name in childNames.sorted() {
                guard workplaceCandidateCount < maxCandidatesPerWorkplace else { break }
                // 隐藏目录(`.DS_Store`、`.venv` 等)不是用户眼里的"一个仓库"。
                guard name.hasPrefix(".") == false else { continue }
                // 复用仓库名的拼路径防线:非法组件与越出工作区根都直接跳过。
                guard let childPath = try? WorkplaceStore.repositoryPath(
                    workplacePath: workplacePath,
                    repositoryName: name
                ) else { continue }
                // 符号链接指向工作区外时按"不受管"处理:后续 pull/删除会直接作用在解析出的真实目录上。
                guard LocalPathSafety.isWithinDirectory(childPath, rootPath: workplacePath) else { continue }
                var isDirectory = ObjCBool(false)
                guard fileManager.fileExists(atPath: childPath, isDirectory: &isDirectory),
                      isDirectory.boolValue else { continue }
                // 目录与文件两种形态都算:`.git` 文件是 worktree/子模块的常见形态。
                guard fileManager.fileExists(
                    atPath: (childPath as NSString).appendingPathComponent(".git")
                ) else { continue }
                guard trackedPaths.contains(LocalPathSafety.normalizedPath(childPath)) == false else { continue }
                // 该目录正在被克隆/删除等操作持锁时跳过,避免与进行中的操作抢同一目录。
                if lockedPathKeys.isEmpty == false,
                   lockedPathKeys.contains(LocalPathSafety.canonicalLockKey(for: childPath)) {
                    continue
                }

                discovered.append(GitDirectoryCandidate(
                    workplaceID: workplace.id,
                    path: childPath,
                    folderName: name
                ))
                workplaceCandidateCount += 1
            }
        }

        return discovered
    }

    /// 归属规则(仓库池以 gitURL 为唯一键,磁盘刷新会硬删同 URL 的重复配置):远端已存在 → 复用该配置、行的 `localPath` 记实际目录
    /// (读/拉/切分支全走 localPath),该工作区已有行则跳过(行 id 是 `工作区-仓库` 组合键);新远端 → 以**目录名**新建配置,保证与磁盘目录一致。
    static func importPlan(
        discovered: [DiscoveredGitRepository],
        workplaces: [Workplace],
        syncStates: [RepositorySyncState],
        repositories: [RepositoryConfig],
        now: Date = .now
    ) -> ExternalRepositoryImportResult {
        var updatedWorkplaces = workplaces
        var updatedRepositories = repositories
        var updatedSyncStates = syncStates
        var skips: [ExternalRepositoryImportSkip] = []
        var importedCount = 0

        // 预建索引:原先每个候选都对 workplaces/syncStates/repositories 各线性扫一遍,
        // 且每次重做路径/gitURL 归一化;候选×表大小在批量纳入时平方增长。
        var workplaceIndexByID: [UUID: Int] = [:]
        workplaceIndexByID.reserveCapacity(updatedWorkplaces.count)
        for (index, workplace) in updatedWorkplaces.enumerated() where workplaceIndexByID[workplace.id] == nil {
            workplaceIndexByID[workplace.id] = index
        }
        var trackedPathKeys: Set<String> = []
        trackedPathKeys.reserveCapacity(updatedSyncStates.count)
        for state in updatedSyncStates {
            trackedPathKeys.insert(Self.trackedPathKey(workplaceID: state.workplaceID, normalizedPath: LocalPathSafety.normalizedPath(state.localPath)))
        }
        var repositoryIndexByNormalizedURL: [String: Int] = [:]
        var directoryNameKeys: Set<String> = []
        repositoryIndexByNormalizedURL.reserveCapacity(updatedRepositories.count)
        directoryNameKeys.reserveCapacity(updatedRepositories.count)
        for (index, repository) in updatedRepositories.enumerated() {
            let normalizedURL = RepositoryStore.normalizedGitURLForComparison(repository.gitURL)
            if repositoryIndexByNormalizedURL[normalizedURL] == nil {
                repositoryIndexByNormalizedURL[normalizedURL] = index
            }
            directoryNameKeys.insert(repository.effectiveDirectoryName.lowercased())
        }

        for item in discovered {
            guard let workplaceIndex = workplaceIndexByID[item.workplaceID] else {
                skips.append(ExternalRepositoryImportSkip(reason: .workplaceMissing, path: item.path))
                continue
            }
            let normalizedItemPath = LocalPathSafety.normalizedPath(item.path)
            let itemPathKey = Self.trackedPathKey(workplaceID: item.workplaceID, normalizedPath: normalizedItemPath)
            guard trackedPathKeys.contains(itemPathKey) == false else {
                // 同一批里两个候选指向同一目录(或快照期间已被别的路径建好行)。
                skips.append(ExternalRepositoryImportSkip(reason: .pathAlreadyTracked, path: item.path))
                continue
            }
            let gitURL = item.gitURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard gitURL.isEmpty == false else {
                skips.append(ExternalRepositoryImportSkip(reason: .emptyGitURL, path: item.path))
                continue
            }
            guard (try? LocalPathSafety.validateComponent(item.folderName, fieldName: "仓库名称")) != nil else {
                skips.append(ExternalRepositoryImportSkip(reason: .invalidFolderName, path: item.path))
                continue
            }

            let repositoryID: UUID
            if let matchedIndex = repositoryIndexByNormalizedURL[RepositoryStore.normalizedGitURLForComparison(gitURL)] {
                let matched = updatedRepositories[matchedIndex]
                guard updatedWorkplaces[workplaceIndex].selectedRepositoryIDs.contains(matched.id) == false,
                      updatedSyncStates.contains(where: {
                          $0.workplaceID == item.workplaceID && $0.repositoryID == matched.id
                      }) == false else {
                    skips.append(ExternalRepositoryImportSkip(
                        reason: .repositoryAlreadyInWorkplace,
                        path: item.path
                    ))
                    continue
                }
                repositoryID = matched.id
            } else {
                let folderKey = item.folderName.lowercased()
                guard directoryNameKeys.contains(folderKey) == false else {
                    // 本地目录名必须全局唯一,撞上其它仓库的目录需由用户先处理。
                    skips.append(ExternalRepositoryImportSkip(reason: .directoryNameConflict, path: item.path))
                    continue
                }
                let repository = RepositoryConfig(
                    id: UUID(),
                    gitURL: gitURL,
                    repoName: item.folderName,
                    createdAt: now,
                    updatedAt: now
                )
                updatedRepositories.append(repository)
                repositoryIndexByNormalizedURL[RepositoryStore.normalizedGitURLForComparison(gitURL)] = updatedRepositories.count - 1
                directoryNameKeys.insert(folderKey)
                repositoryID = repository.id
            }

            updatedWorkplaces[workplaceIndex].selectedRepositoryIDs.append(repositoryID)
            updatedWorkplaces[workplaceIndex].updatedAt = now
            updatedSyncStates.append(RepositorySyncState(
                workplaceID: item.workplaceID,
                repositoryID: repositoryID,
                status: .idle,
                localPath: normalizedItemPath,
                lastError: nil,
                lastSyncedAt: nil,
                hasLocalDirectory: true
            ))
            trackedPathKeys.insert(itemPathKey)
            importedCount += 1
        }

        return ExternalRepositoryImportResult(
            workplaces: updatedWorkplaces,
            repositories: updatedRepositories,
            syncStates: updatedSyncStates,
            skips: skips,
            importedCount: importedCount,
            changed: importedCount > 0
        )
    }

    private static func trackedPathKey(workplaceID: UUID, normalizedPath: String) -> String {
        "\(workplaceID.uuidString)|\(normalizedPath)"
    }
}
