import XCTest
@testable import CCSpace

private actor WorkplaceBranchLoaderGitServiceSpy: GitServicing {
    private let operationDelay: Duration
    private(set) var activeOperationCount = 0
    private(set) var maxActiveOperationCount = 0
    private(set) var currentBranchCalls: [String] = []
    private(set) var branchesCalls = 0
    private(set) var branchSnapshotInfoCalls = 0
    private var directoriesWithoutStatus = Set<String>()
    private var branchesByDirectory: [String: [String]] = [:]
    private var currentBranchByDirectory: [String: String] = [:]

    init(operationDelay: Duration = .milliseconds(20)) {
        self.operationDelay = operationDelay
    }

    func clone(repositoryURL: String, into directory: String) async throws {}
    func pull(in directory: String) async throws {}
    func push(in directory: String) async throws {}
    func stash(in directory: String) async throws {}
    func stashPop(in directory: String) async throws {}
    func defaultBranch(for remoteURL: String) async -> String? { "main" }
    func defaultBranch(in directory: String) async -> String? { "main" }

    func currentBranch(in directory: String) async -> String? {
        currentBranchCalls.append(directory)
        return currentBranchByDirectory[directory] ?? "main"
    }

    func branchStatus(in directory: String) async -> GitBranchStatusSnapshot? {
        activeOperationCount += 1
        maxActiveOperationCount = max(maxActiveOperationCount, activeOperationCount)
        defer { activeOperationCount -= 1 }

        try? await Task.sleep(for: operationDelay)

        guard directoriesWithoutStatus.contains(directory) == false else {
            return nil
        }

        return GitBranchStatusSnapshot(
            currentBranch: currentBranchByDirectory[directory] ?? "main",
            hasRemoteTrackingBranch: true,
            hasUncommittedChanges: false
        )
    }

    func branches(in directory: String) async -> [String]? {
        branchesCalls += 1
        activeOperationCount += 1
        maxActiveOperationCount = max(maxActiveOperationCount, activeOperationCount)
        defer { activeOperationCount -= 1 }

        try? await Task.sleep(for: operationDelay)
        return branchesByDirectory[directory] ?? ["main"]
    }

    func branchSnapshotInfo(in directory: String) async -> BranchSnapshotInfo? {
        branchSnapshotInfoCalls += 1
        let branch = await currentBranch(in: directory)
        let branchList = await branches(in: directory)
        guard branch != nil || directoriesWithoutStatus.contains(directory) == false else { return nil }
        guard let branchList else { return nil }
        let status: GitBranchStatusSnapshot? = directoriesWithoutStatus.contains(directory)
            ? nil
            : GitBranchStatusSnapshot(
                currentBranch: branch,
                hasRemoteTrackingBranch: true,
                hasUncommittedChanges: false
            )
        return BranchSnapshotInfo(
            currentBranch: branch,
            branches: branchList,
            status: status ?? GitBranchStatusSnapshot(
                currentBranch: branch,
                hasRemoteTrackingBranch: false,
                hasUncommittedChanges: false
            )
        )
    }

    func remoteURL(in directory: String) async -> String? { "git@github.com:test/repo.git" }
    func checkoutBranch(_ branch: String, in directory: String) async throws {}
    func createLocalBranch(_ branch: String, in directory: String) async throws {}
    func mergeDefaultBranchIntoCurrent(in directory: String) async throws -> GitMergeDefaultBranchOutcome { .merged }
    func recentCommits(in directory: String, count: Int) async -> [GitCommitEntry] { [] }
    func remoteBranches(for remoteURL: String) async -> [String]? { [] }

    func setBranches(_ branches: [String], for directory: String) {
        branchesByDirectory[directory] = branches
    }

    func setCurrentBranch(_ branch: String, for directory: String) {
        currentBranchByDirectory[directory] = branch
    }

    func removeBranchStatus(for directory: String) {
        directoriesWithoutStatus.insert(directory)
    }
}

final class WorkplaceBranchLoaderTests: XCTestCase {
    func test_loaderLimitsConcurrentGitRequests() async throws {
        let root = makeTestRootURL()
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: nil
        )

        let workplaceID = UUID()
        let states = try (0..<(WorkplaceBranchLoader.maxConcurrentSnapshotLoads + 3)).map { index in
            let directory = root.appendingPathComponent("repo-\(index)")
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: nil
            )
            return RepositorySyncState(
                workplaceID: workplaceID,
                repositoryID: UUID(),
                status: .success,
                localPath: directory.path,
                lastError: nil,
                lastSyncedAt: nil,
                hasLocalDirectory: true
            )
        }

        let gitService = WorkplaceBranchLoaderGitServiceSpy()
        for state in states {
            await gitService.setCurrentBranch("main", for: state.localPath)
            await gitService.setBranches(["main", "release"], for: state.localPath)
        }

        let snapshots = await WorkplaceBranchLoader.loadBranchSnapshots(
            for: states,
            gitService: gitService
        )
        let maxActiveOperationCount = await gitService.maxActiveOperationCount

        XCTAssertEqual(snapshots.count, states.count)
        XCTAssertLessThanOrEqual(
            maxActiveOperationCount,
            WorkplaceBranchLoader.maxConcurrentSnapshotLoads
        )
    }

    func test_loaderFallsBackToCurrentBranchAndSkipsMissingLocalDirectories() async throws {
        let root = makeTestRootURL()
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: nil
        )

        let existingDirectory = root.appendingPathComponent("existing")
        try FileManager.default.createDirectory(
            at: existingDirectory,
            withIntermediateDirectories: true,
            attributes: nil
        )

        let existingState = RepositorySyncState(
            workplaceID: UUID(),
            repositoryID: UUID(),
            status: .success,
            localPath: existingDirectory.path,
            lastError: nil,
            lastSyncedAt: nil,
            hasLocalDirectory: true
        )
        let missingState = RepositorySyncState(
            workplaceID: existingState.workplaceID,
            repositoryID: UUID(),
            status: .success,
            localPath: root.appendingPathComponent("missing").path,
            lastError: nil,
            lastSyncedAt: nil
        )

        let gitService = WorkplaceBranchLoaderGitServiceSpy(operationDelay: .zero)
        await gitService.removeBranchStatus(for: existingState.localPath)
        await gitService.setCurrentBranch("release/ios", for: existingState.localPath)
        await gitService.setBranches(["main"], for: existingState.localPath)

        let snapshots = await WorkplaceBranchLoader.loadBranchSnapshots(
            for: [existingState, missingState],
            gitService: gitService
        )
        let currentBranchCalls = await gitService.currentBranchCalls

        XCTAssertEqual(snapshots.count, 1)

        let key = RepositoryBranchCacheKey(state: existingState)
        XCTAssertEqual(snapshots[key]?.currentBranch, "release/ios")
        XCTAssertEqual(snapshots[key]?.branches, ["main", "release/ios"])
        XCTAssertEqual(currentBranchCalls, [existingState.localPath])
    }

    func test_statusOnlyModeUsesSingleStatusSourceAndLeavesBranchesForMerge() async throws {
        let root = makeTestRootURL()
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: nil
        )

        let directory = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: nil
        )
        let state = RepositorySyncState(
            workplaceID: UUID(),
            repositoryID: UUID(),
            status: .success,
            localPath: directory.path,
            lastError: nil,
            lastSyncedAt: nil,
            hasLocalDirectory: true
        )

        let gitService = WorkplaceBranchLoaderGitServiceSpy(operationDelay: .zero)
        await gitService.setCurrentBranch("feature", for: state.localPath)
        await gitService.setBranches(["main", "feature"], for: state.localPath)

        let snapshots = await WorkplaceBranchLoader.loadBranchSnapshots(
            for: [state],
            gitService: gitService,
            mode: .statusOnly
        )
        let key = RepositoryBranchCacheKey(state: state)
        XCTAssertEqual(snapshots[key]?.currentBranch, "feature")
        XCTAssertEqual(snapshots[key]?.branches, [])
        let snapshotInfoCalls = await gitService.branchSnapshotInfoCalls
        let branchesCalls = await gitService.branchesCalls
        XCTAssertEqual(snapshotInfoCalls, 0, "statusOnly 不应再走双进程的 branchSnapshotInfo")
        XCTAssertEqual(branchesCalls, 0, "statusOnly 不应枚举分支名单")
    }
}
