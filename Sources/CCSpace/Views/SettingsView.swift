import SwiftUI
import AppKit

struct SettingsView: View {
    /// 换根成功后的搬目录辅助:提示存续期间提供新旧目录的 Finder 入口。
    struct RebaseAssist: Equatable {
        let oldPath: String
        let newPath: String
    }

    @ObservedObject var settingsStore: SettingsStore
    @ObservedObject var repositoryStore: RepositoryStore
    @ObservedObject var workplaceStore: WorkplaceStore
    let gitService: GitServicing
    let repositoryInfoService: RepositoryInfoService
    @Binding var showOnboarding: Bool

    @State private var saveFeedback: CCSpaceFeedback?
    /// 重置引导的结果横幅:挂在引导区块自己的位置,错误不再落在视线外的顶部区块
    /// (此前与根目录共用 saveFeedback,横幅却只渲染在根目录区块内)。
    @State private var onboardingFeedback: CCSpaceFeedback?
    /// 仓库搜索词:提升到本页,仓库区与「回到顶部」共用同一份。
    @State private var searchText = ""
    /// 根目录是否真实存在:目录可能在 App 外被移动/删除,进入设置页要能看出来。
    @State private var rootDirectoryExists: Bool
    /// 首轮存在性探测是否已经完成。
    ///
    /// 探测改成后台之后,`rootDirectoryExists` 的初值 false 不再等于"目录不存在",
    /// 而是"还不知道"。没有这一位的话,每次进入设置页首帧都会把健康的根目录
    /// 渲染成橙色"目录不存在"告警,探测返回后闪回正常——比原来的主线程 stat 更糟。
    @State private var rootDirectoryProbeSettled = false
    /// 存在性探测的代际号:换根/回到前台与进入页面并发时,旧探测结果必须被拦下。
    @State private var rootDirectoryProbeRequestID = 0
    /// 换根成功后的搬目录辅助;随 saveFeedback 一同收起。
    @State private var rebaseAssist: RebaseAssist?

    init(
        settingsStore: SettingsStore,
        repositoryStore: RepositoryStore,
        workplaceStore: WorkplaceStore,
        gitService: GitServicing,
        repositoryInfoService: RepositoryInfoService,
        showOnboarding: Binding<Bool>
    ) {
        self.settingsStore = settingsStore
        self.repositoryStore = repositoryStore
        self.workplaceStore = workplaceStore
        self.gitService = gitService
        self.repositoryInfoService = repositoryInfoService
        self._showOnboarding = showOnboarding
        // 初值恒为 false:存在性一律由 `.task(id: savedPath)` 后台探测回写。
        // 这里原本写 `State(initialValue: Self.directoryExists(...))`,而 SwiftUI 在
        // 设置页存续期间会反复重建本 View(父级刷新、切页签),每次构造都跑一次
        // 主线程 `fileExists`——初值除首帧外被丢弃,stat 却照付。根目录可能在
        // 网盘/外置盘上,单次 stat 就能卡数秒到数分钟(口径同 WorkplaceDetailView
        // 的后台探测,那边已改成 task(id:) )。
        // 代价:首帧可能短暂显示"正常",下一轮探测才纠正——比冻结整个 UI 划算。
        _rootDirectoryExists = State(initialValue: false)
    }

    private var savedPath: String {
        settingsStore.settings.workplaceRootPath
    }

    /// 后台探测目录存在性并写回 @State。
    /// 代际号拦下过期结果:换根与进入页面两次探测并发时,旧结果不得盖上新路径的结论。
    private func probeRootDirectoryExists(path: String, requestID: Int) async {
        let exists = await Task.detached(priority: .utility) {
            path.isEmpty == false && FileManager.default.fileExists(atPath: path)
        }.value
        guard requestID == rootDirectoryProbeRequestID else { return }
        rootDirectoryExists = exists
        rootDirectoryProbeSettled = true
    }

    /// "目录不存在"是结论,不是初值:探测未落定前一律按"没有告警"渲染。
    private var rootDirectoryMissing: Bool {
        savedPath.isEmpty == false && rootDirectoryProbeSettled && rootDirectoryExists == false
    }

    var body: some View {
        generalTab
            .ccspaceScreenBackground()
            .navigationTitle("设置")
            // 进入页面与换根后各探一次存在性;探测走后台线程,body/init 路径零磁盘 IO。
            .task(id: savedPath) {
                refreshRootDirectoryExists()
            }
    }

    // MARK: - 通用设置页签

    private var generalTab: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    rootDirectorySection
                        .id("settings-top")
                    RepositorySettingsSection(
                        repositoryStore: repositoryStore,
                        workplaceStore: workplaceStore,
                        gitService: gitService,
                        repositoryInfoService: repositoryInfoService,
                        searchText: $searchText,
                        // 新增仓库后把那一行滚进视野:滚动只能由持有 reader 的外层做。
                        scrollToRepository: { id in
                            withAnimation(.snappy(duration: 0.35)) {
                                scrollProxy.scrollTo(id, anchor: .center)
                            }
                        }
                    )
                    .ccspacePanel(
                        background: .clear,
                        cornerRadius: 12,
                        padding: 12,
                        borderOpacity: 0.03
                    )

                    restartOnboardingSection

                    if showsBackToTop {
                        HStack {
                            Spacer()
                            Button {
                                withAnimation(.easeInOut(duration: 0.3)) {
                                    scrollProxy.scrollTo("settings-top", anchor: .top)
                                }
                            } label: {
                                Label("回到顶部", systemImage: "arrow.up")
                            }
                            .ccspaceCompactActionButton()
                            .ccspaceQuickHelp("回到顶部")
                            Spacer()
                        }
                        .padding(.bottom, 8)
                    }
                }
                .frame(maxWidth: 860, alignment: .leading)
                .padding(12)
            }
        }
    }

    /// 判据(按过滤后条数)见 `RepositorySearchPresentationState.showsBackToTop`。
    private var showsBackToTop: Bool {
        RepositorySearchPresentationState(
            repositories: repositoryStore.repositories,
            searchText: searchText
        ).showsBackToTop
    }

    // MARK: - 动作

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            let path = url.path
            let previousPath = savedPath
            do {
                // 换根与工作区路径迁移一次原子提交(settings.json + workplaces/sync-states):
                // 分两步写盘时,若第二步失败,记录已指向新根而设置仍是旧根,
                // 下次磁盘刷新会把这些工作区判为"目录已删除"永久清理掉。
                let rebasedCount = try settingsStore.updateRootPath(
                    path,
                    rebasingWorkplaceStore: workplaceStore
                )
                // 真发生迁移才给搬目录辅助:重选同一目录等 no-op 场景保持普通保存提示。
                rebaseAssist = rebasedCount > 0 && previousPath.isEmpty == false
                    ? RebaseAssist(oldPath: previousPath, newPath: path)
                    : nil
                saveFeedback = CCSpaceFeedback(
                    style: .success,
                    message: Self.rebaseNotice(rebasedCount: rebasedCount)
                )
            } catch {
                rebaseAssist = nil
                saveFeedback = CCSpaceFeedbackFactory.actionError(
                    action: "保存设置",
                    error: error
                )
            }
        }
    }

    /// 换根之后,磁盘上的目录并不会被自动搬走,需要明确告诉用户下一步要做什么。
    /// 只看原子换根返回的迁移条数(本次真正被改写路径的工作区数),重选同一目录等
    /// no-op 场景保持普通保存提示,不弹"请手动移动目录"。
    private static func rebaseNotice(rebasedCount: Int) -> String {
        guard rebasedCount > 0 else { return "设置已保存" }
        return "设置已保存；\(rebasedCount) 个工作区已指向新位置，请手动把目录移动到新根目录"
    }

    private func refreshRootDirectoryExists() {
        rootDirectoryProbeRequestID += 1
        let requestID = rootDirectoryProbeRequestID
        // 换根后旧路径的探测结论必须立即作废:否则新路径首帧会沿用 settled=true/exists=false
        // 误报"目录不存在"(网盘/外置盘可能持续很久),反向则漏报。
        rootDirectoryProbeSettled = false
        let path = savedPath
        Task { await probeRootDirectoryExists(path: path, requestID: requestID) }
    }

    // MARK: - 区块

    private var rootDirectorySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            CCSpaceSectionTitle(
                title: "工作区根目录",
                subtitle: "工作区将以子文件夹形式创建在此目录下。"
            )

            HStack(spacing: 8) {
                if savedPath.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.badge.questionmark")
                            .foregroundStyle(.orange)
                        Text("未设置")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 6)
                    .background(Color.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(savedPath)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        if rootDirectoryMissing {
                            Text("目录不存在，可能已被移动或删除")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 6)
                    .background(
                        (rootDirectoryMissing ? Color.orange.opacity(0.06) : Color.primary.opacity(0.03)),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                }

                Button("选择目录") {
                    chooseDirectory()
                }
                .ccspacePrimaryActionButton()
                .ccspaceQuickHelp("更改工作区存储位置")
            }

            if let shownFeedback = saveFeedback {
                CCSpaceFeedbackBanner(feedback: shownFeedback, onClose: { saveFeedback = nil })
                    .ccspaceAutoDismissFeedback($saveFeedback)

                // 换根后目录要手动搬:横幅存续期间给新旧目录的 Finder 入口,
                // 两个窗口一开直接拖拽即可(横幅 3 秒自动关闭时一并收起)。
                if let rebaseAssist {
                    HStack(spacing: 8) {
                        Button("打开旧目录") {
                            WorkplaceSystemActions.showInFinder(at: rebaseAssist.oldPath)
                        }
                        .ccspaceSecondaryActionButton()
                        .ccspaceQuickHelp("在 Finder 中打开换根前的目录")

                        Button("打开新根目录") {
                            WorkplaceSystemActions.showInFinder(at: rebaseAssist.newPath)
                        }
                        .ccspaceSecondaryActionButton()
                        .ccspaceQuickHelp("在 Finder 中打开新的工作区根目录")
                    }
                }
            }
        }
        .ccspacePanel(
            background: .clear,
            cornerRadius: 12,
            padding: 12,
            borderOpacity: 0.03
        )
        .onChange(of: saveFeedback) { _, newFeedback in
            // 提示关闭(手动/自动)后搬目录辅助一并收起。
            if newFeedback == nil { rebaseAssist = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // 目录可能在 App 未激活期间被外部移动/删除,回到前台重新校验。
            refreshRootDirectoryExists()
        }
    }

    private var restartOnboardingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.counterclockwise")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                Text("重新体验新手引导流程")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("重新开始引导") {
                    // 不吞错:写盘失败下次启动也不会重放引导,用户以为"点了没反应"。
                    do {
                        try settingsStore.updateHasCompletedOnboarding(false)
                        showOnboarding = true
                    } catch {
                        onboardingFeedback = CCSpaceFeedbackFactory.actionError(
                            action: "重置引导状态",
                            error: error
                        )
                    }
                }
                .ccspaceSecondaryActionButton()
            }

            if let shownFeedback = onboardingFeedback {
                CCSpaceFeedbackBanner(feedback: shownFeedback, onClose: { onboardingFeedback = nil })
                    .ccspaceAutoDismissFeedback($onboardingFeedback)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .ccspacePanel(
            background: .clear,
            cornerRadius: 12,
            padding: 12,
            borderOpacity: 0.03
        )
    }
}
