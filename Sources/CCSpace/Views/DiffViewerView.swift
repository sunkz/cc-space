import SwiftUI

struct DiffViewerView: View {
    let repositoryName: String
    let title: String
    let diffs: [GitDiffEntry]
    let isLoading: Bool
    var error: String? = nil
    var onRetry: (() -> Void)? = nil
    /// 非 nil 时每个文件卡片展示「丢弃改动」;仅工作区未提交改动来源传入,历史 diff 没有可丢弃的对象。
    var onDiscardFile: ((GitDiffEntry) -> Void)? = nil
    var emptyState: DiffViewerEmptyState
    /// 「展示所有行」按文件取新侧全文,由调用方按来源注入(见 DiffFullFileContentStrategy);
    /// 取到 nil(删除的文件、二进制等)时该文件保持仅改动行,nil 表示当前来源无法展开、开关置灰。
    var fullFileContent: (@Sendable (GitDiffEntry) async -> String?)? = nil
    /// true 时在本视图的工具栏控件前插一个 ToolbarSpacer:macOS 26 玻璃容器会把连续的
    /// 普通按钮并进同一颗胶囊(分支比较窗口需要,独立 Diff 窗口保持单颗胶囊)。
    var toolbarLeadingSeparator = false

    @State private var expandedStates: [String: Bool] = [:]

    @AppStorage("DiffViewerView.isSplitView") private var isSplitView = false

    @AppStorage("DiffViewerView.showAllLines") private var showAllLines = false

    private static let listTopAnchorID = "diff-list-top"

    private static let listPadding = EdgeInsets(top: 1, leading: 12, bottom: 12, trailing: 12)

    /// 与 `diffs` 一一对应的稳定展开键(见 `DiffExpansionKeys`)。
    /// O(n) 且要建计数字典:body 只求一次再把这个 `let` 往下传,不要让各计算属性各自算。
    private var expansionKeys: [String] {
        DiffExpansionKeys.make(for: diffs)
    }

    private func isExpanded(key: String) -> Bool {
        expandedStates[key] ?? true
    }

    private var fullFileToggleHelp: String {
        if fullFileContent == nil { return "当前来源不支持展示所有行" }
        return showAllLines ? "隐藏未更改的行" : "展示所有行"
    }

    private func allExpanded(keys: [String]) -> Bool {
        keys.allSatisfy { isExpanded(key: $0) }
    }

    var body: some View {
        ScrollViewReader { proxy in
            let keys = expansionKeys
            Group {
                if isLoading {
                    loadingView
                } else if let error {
                    errorView(error)
                } else if diffs.isEmpty {
                    emptyView
                } else {
                    diffList(keys: keys)
                }
            }
            .frame(
                minWidth: 560,
                idealWidth: 720,
                maxWidth: .infinity,
                minHeight: 360,
                idealHeight: 520,
                maxHeight: .infinity
            )
            // 四个状态(加载/错误/空/列表)统一铺窗口底色,否则空态落回系统默认背景。
            .background(Color(nsColor: .windowBackgroundColor))
            .navigationTitle(repositoryName)
            .navigationSubtitle(title)
            .toolbar {
                toolbarContent(proxy: proxy, keys: keys)
            }
        }
    }

    @ToolbarContentBuilder
    private func toolbarContent(proxy: ScrollViewProxy, keys: [String]) -> some ToolbarContent {
        if toolbarLeadingSeparator {
            // macOS 26 玻璃容器会把连续的普通按钮并进同一颗胶囊;ToolbarSpacer 是官方间隔,
            // Divider 实测会被并进胶囊内部、不起分隔作用。
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if isLoading {
                Text("加载中…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                // 三个按钮恒常展示、无改动时置灰,保证有无改动时标题栏样式一致。
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isSplitView.toggle()
                    }
                } label: {
                    Image(systemName: isSplitView ? "text.justify" : "rectangle.split.2x1")
                }
                .disabled(diffs.isEmpty)
                .ccspaceQuickHelp(isSplitView ? "切换为单栏对比" : "切换为双栏对比", providesLabel: true)
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        showAllLines.toggle()
                    }
                } label: {
                    Image(systemName: showAllLines ? "doc.plaintext" : "doc.richtext")
                }
                .disabled(diffs.isEmpty || fullFileContent == nil)
                .ccspaceQuickHelp(fullFileToggleHelp, providesLabel: true)
                Button {
                    toggleAll(!allExpanded(keys: keys), keys: keys, proxy: proxy)
                } label: {
                    Image(systemName: allExpanded(keys: keys) ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                }
                .disabled(diffs.isEmpty)
                .ccspaceQuickHelp(
                    allExpanded(keys: keys) ? "全部折叠" : "全部展开",
                    providesLabel: true
                )
            }
        }
    }

    private var loadingView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(0..<3, id: \.self) { _ in
                    DiffFileCardSkeleton()
                }
            }
            .padding(Self.listPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var emptyView: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 30))
                .foregroundStyle(.green)
            Text(emptyState.title)
                .font(.headline.weight(.medium))
            Text(emptyState.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 30))
                .foregroundStyle(.orange)
            Text("加载 diff 失败")
                .font(.headline.weight(.medium))
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .multilineTextAlignment(.center)
            if let onRetry {
                Button("重试", action: onRetry)
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 12)
    }

    private func diffList(keys: [String]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                Color.clear
                    .frame(height: 0)
                    .id(Self.listTopAnchorID)
                // 视图身份也用稳定键:patch 变化不再重建卡片,@State(解析缓存、全文展开
                // 结果)得以保留,由卡片自己的 onChange 按内容作废旧值。
                ForEach(Array(zip(diffs, keys)), id: \.1) { diff, key in
                    DiffFileCard(
                        diff: diff,
                        isSplitView: isSplitView,
                        showAllLines: showAllLines,
                        fullFileContent: fullFileContent,
                        isExpanded: Binding(
                            get: { expandedStates[key] ?? true },
                            set: { expandedStates[key] = $0 }
                        ),
                        onDiscard: onDiscardFile.map { action in { action(diff) } }
                    )
                }
            }
            .padding(Self.listPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 批量切换会让内容总高度剧变,LazyVStack 收缩期间滚动位置会悬空、留下大片空白,
    /// 因此切换后主动动画回到顶部。
    private func toggleAll(_ expanded: Bool, keys: [String], proxy: ScrollViewProxy) {
        withAnimation(.snappy(duration: 0.25)) {
            for key in keys {
                expandedStates[key] = expanded
            }
            proxy.scrollTo(Self.listTopAnchorID, anchor: .top)
        }
    }
}

/// 静态骨架块:不使用 `repeatForever` 动画,避免加载期间(以及异常卡在加载态时)
/// 持续触发整窗合成重绘。
private struct DiffSkeletonBlock: View {
    var width: CGFloat? = nil
    var height: CGFloat = 10

    var body: some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(Color.primary.opacity(0.05))
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil)
    }
}

private struct DiffFileCardSkeleton: View {
    private static let lineWidths: [CGFloat?] = [nil, 240, nil, 160, 300]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                DiffSkeletonBlock(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 4) {
                    DiffSkeletonBlock(width: 150, height: 10)
                    DiffSkeletonBlock(width: 230, height: 8)
                }
                Spacer(minLength: 8)
                DiffSkeletonBlock(width: 64, height: 16)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            Divider().opacity(0.6)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(Self.lineWidths.enumerated()), id: \.offset) { _, width in
                    DiffSkeletonBlock(width: width, height: 9)
                }
            }
            .padding(12)
        }
        .background(
            Color(nsColor: .textBackgroundColor),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        )
    }
}

private struct DiffFileCard: View {
    let diff: GitDiffEntry
    let isSplitView: Bool
    let showAllLines: Bool
    let fullFileContent: (@Sendable (GitDiffEntry) async -> String?)?
    @Binding var isExpanded: Bool
    var onDiscard: (() -> Void)? = nil
    /// patch 解析结果(全量行、双栏配对、过滤后的变更行):在后台任务算好后整块落回 @State。
    /// 原先在 body 里同步解析,大 diff 直接卡主线程;过滤结果也改为预计算,
    /// 展开/折叠兄弟卡片触发 body 重算时不再重复 filter。
    @State private var parsedDisplay: ParsedPatchDisplay?
    @State private var expandedLines: [DiffPatchLine]?
    @State private var expandedSplitRows: [DiffSplitRow]?
    /// 全文展开请求的代际号:.task(id:) 与 onChange 里的裸 Task 可并发取全文,
    /// 旧 diff 的结果晚到会覆盖新结果,必须按代际落笔。
    @State private var expandGeneration = 0
    @State private var expandTask: Task<Void, Never>?

    /// 超过该行数改用 LazyVStack 按需构建行视图,避免万行 diff 一次性建出全部文本视图。
    private static let lazyRowThreshold = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isExpanded {
                Divider().opacity(0.6)
                patchContent
            }
        }
        .task(id: diff.id) {
            await parsePatchIfNeeded()
        }
        .task(id: showAllLines) {
            await expandFullFileIfNeeded()
        }
        .onDisappear {
            expandTask?.cancel()
            expandTask = nil
            expandGeneration += 1
        }
        .onChange(of: diff) { oldDiff, newDiff in
            // 聚焦刷新后同一路径带回新 patch:全文展开结果与行缓存必须作废,否则开关打开时
            // 仍展示旧磁盘内容。
            guard oldDiff.patch != newDiff.patch else { return }
            parsedDisplay = nil
            expandedLines = nil
            expandedSplitRows = nil
            // .task(id: diff.id) 会在 id 变化时自动重跑;hash 碰撞等 id 未变的场景在这里兜底重解析。
            if oldDiff.id == newDiff.id {
                Task { await parsePatchIfNeeded() }
            }
            if showAllLines {
                // .task(id: showAllLines) 不会因 diff 变化重跑,这里主动重新取全文;
                // 旧请求不取消也会因代际 +1 被丢弃落笔,取消只是省一次取数。
                expandTask?.cancel()
                expandTask = Task { await expandFullFileIfNeeded() }
            }
        }
        .background(
            Color(nsColor: .textBackgroundColor),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        )
    }

    private var header: some View {
        // 展开/折叠与"丢弃改动"必须是并列按钮:SwiftUI 不支持嵌套 Button,
        // 外层整行 Button 里再放丢弃 Button,点击会被外层吞掉或同时触发折叠。
        HStack(spacing: 8) {
            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: changeTypeIcon)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(changeTypeColor)
                        .frame(width: 22, height: 22)
                        .background(changeTypeColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(diff.fileName)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if diff.filePath != diff.fileName {
                            Text(diff.filePath)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? "折叠文件改动" : "展开文件改动")

            if let onDiscard {
                // 悬停态拆到独立子视图:原先 isDiscardHovered 是卡片级 @State,
                // 指针划过按钮会重算整张卡片 body(含数万行列表)。
                DiffDiscardButton(onDiscard: onDiscard)
            }
            statBadges
            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? "折叠文件改动" : "展开文件改动")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var statBadges: some View {
        if diff.isBinary {
            Text("二进制")
                .font(.caption2)
                .foregroundStyle(.secondary)
        } else {
            HStack(spacing: 4) {
                statBadge("+\(diff.insertions)", tint: .green)
                statBadge("−\(diff.deletions)", tint: .red)
            }
        }
    }

    private func statBadge(_ label: String, tint: Color) -> some View {
        Text(label)
            .font(.caption.monospaced().weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.12), in: Capsule())
    }

    @ViewBuilder
    private var patchContent: some View {
        if diff.isBinary {
            Text("二进制文件，无法显示 diff")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
        } else {
            Group {
                if isSplitView {
                    rowsContainer(count: displaySplitRows.count) {
                        ForEach(displaySplitRows.indices, id: \.self) { index in
                            DiffSplitRowView(row: displaySplitRows[index])
                        }
                    }
                } else {
                    rowsContainer(count: displayLines.count) {
                        ForEach(displayLines.indices, id: \.self) { index in
                            DiffPatchLineView(line: displayLines[index])
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .padding(8)
        }
    }

    /// 小 diff 用 VStack(布局简单、滚动稳定);超过阈值换 LazyVStack 按需构建行视图。
    @ViewBuilder
    private func rowsContainer<Content: View>(
        count: Int,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if count > Self.lazyRowThreshold {
            LazyVStack(alignment: .leading, spacing: 0) { content() }
        } else {
            VStack(alignment: .leading, spacing: 0) { content() }
        }
    }

    /// 后台解析 patch 并按当前展示模式准备过滤结果;落笔前校验 patch 未变且任务未取消。
    @MainActor
    private func parsePatchIfNeeded() async {
        let patch = diff.patch
        let parsed = await Task.detached(priority: .userInitiated) {
            ParsedPatchDisplay.make(patch: patch)
        }.value
        guard Task.isCancelled == false, diff.patch == patch else { return }
        parsedDisplay = parsed
    }

    /// @MainActor:体内读写 @State 并触发 memo 引用类型写入,须与主线程 body 同隔离域;
    /// 取全文的重活由注入的 provider 自己包进 `Task.detached`,本方法只 await。
    @MainActor
    private func expandFullFileIfNeeded() async {
        guard showAllLines, expandedLines == nil, let fullFileContent else { return }
        expandGeneration += 1
        let generation = expandGeneration
        let content = await fullFileContent(diff)
        // 取全文期间若有更新请求(diff 刷新/开关重开)发起,本次结果已过时,禁止落笔。
        guard generation == expandGeneration else { return }
        let patchLines: [DiffPatchLine]
        if let parsedLines = parsedDisplay?.lines {
            patchLines = parsedLines
        } else {
            // 解析任务尚未完成(或已被取消):直接后台补解析,不阻塞主线程。
            let patch = diff.patch
            patchLines = await Task.detached(priority: .userInitiated) {
                DiffPatchLineParser.parse(patch)
            }.value
            guard generation == expandGeneration else { return }
        }
        // 展开与双栏配对是纯函数,单文件几万行时开销可观:放后台任务算,
        // 主线程只做代际比对与落笔。
        let expanded = await Task.detached(priority: .userInitiated) {
            () -> ([DiffPatchLine], [DiffSplitRow]) in
            let lines = DiffFullFileExpander.expand(patchLines: patchLines, fileContent: content)
            return (lines, DiffSplitRowBuilder.rows(from: lines))
        }.value
        guard generation == expandGeneration else { return }
        expandedLines = expanded.0
        expandedSplitRows = expanded.1
    }

    /// 全文取到之前先按 patch 行展示,内容到达后自动补全(hunk 间行是在容器里追加的)。
    private var displayLines: [DiffPatchLine] {
        if showAllLines {
            return expandedLines ?? parsedDisplay?.lines ?? []
        }
        return parsedDisplay?.changedLines ?? []
    }

    private var displaySplitRows: [DiffSplitRow] {
        if showAllLines {
            if let expandedSplitRows { return expandedSplitRows }
            return parsedDisplay?.splitRows ?? []
        }
        return parsedDisplay?.changedSplitRows ?? []
    }

    private var changeTypeIcon: String {
        switch diff.changeType {
        case .added: return "plus"
        case .deleted: return "minus"
        case .renamed: return "arrow.right"
        case .modified: return "pencil"
        }
    }

    private var changeTypeColor: Color {
        switch diff.changeType {
        case .added: return .green
        case .deleted: return .red
        case .renamed: return .orange
        case .modified: return .blue
        }
    }
}

/// 单个 patch 的解析与过滤结果(在后台线程一次算出,主线程只消费)。
private struct ParsedPatchDisplay: Equatable {
    let lines: [DiffPatchLine]
    let splitRows: [DiffSplitRow]
    let changedLines: [DiffPatchLine]
    let changedSplitRows: [DiffSplitRow]

    static func make(patch: String) -> ParsedPatchDisplay {
        let lines = DiffPatchLineParser.parse(patch)
        let splitRows = DiffSplitRowBuilder.rows(from: lines)
        return ParsedPatchDisplay(
            lines: lines,
            splitRows: splitRows,
            changedLines: lines.filter { $0.kind != .context },
            changedSplitRows: splitRows.filter(isChangedRow)
        )
    }

    private static func isChangedRow(_ row: DiffSplitRow) -> Bool {
        switch row.content {
        case .hunkHeader, .note:
            return true
        case .pair(let left, let right):
            let leftChanged = left?.kind == .added || left?.kind == .removed
            let rightChanged = right?.kind == .added || right?.kind == .removed
            return leftChanged || rightChanged
        }
    }
}

/// 卡片头部的「丢弃改动」按钮:悬停态内聚在子视图里,只在按钮自身重绘。
private struct DiffDiscardButton: View {
    let onDiscard: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button {
            onDiscard()
        } label: {
            Image(systemName: "arrow.uturn.backward")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isHovered ? Color.red : Color.secondary)
                .frame(width: 22, height: 22)
                .background(
                    isHovered ? Color.red.opacity(0.1) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("丢弃该文件的全部改动，恢复到上次提交")
        .help("丢弃该文件的全部改动，恢复到上次提交")
    }
}

private struct DiffSplitRowView: View {
    let row: DiffSplitRow

    private var gutterWidth: CGFloat { 38 }

    var body: some View {
        switch row.content {
        case .hunkHeader(let line):
            hunkHeaderRow(line)
        case .note(let line):
            noteRow(line)
        case .pair(let left, let right):
            HStack(alignment: .top, spacing: 0) {
                DiffSplitCellView(
                    line: left,
                    lineNumber: left?.oldLineNumber,
                    background: sideBackground(left, changeKind: .removed)
                )
                Rectangle()
                    .fill(Color.primary.opacity(0.1))
                    .frame(width: 1)
                DiffSplitCellView(
                    line: right,
                    lineNumber: right?.newLineNumber,
                    background: sideBackground(right, changeKind: .added)
                )
            }
        }
    }

    /// hunk 头整行横跨两栏;`text` 已含尾部函数上下文,不再另加一份。
    private func hunkHeaderRow(_ line: DiffPatchLine) -> some View {
        Text(line.text)
            .lineLimit(1)
            .truncationMode(.tail)
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 8)
            .padding(.trailing, 8)
            .background(Color.accentColor.opacity(0.07))
            .textSelection(.enabled)
    }

    private func noteRow(_ line: DiffPatchLine) -> some View {
        Text(line.text)
            .font(.system(size: 10, design: .monospaced))
            .italic()
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, gutterWidth + 8)
            .padding(.trailing, 8)
    }

    private func sideBackground(_ line: DiffPatchLine?, changeKind: DiffPatchLine.Kind) -> Color {
        guard let line else { return Color.primary.opacity(0.035) }
        if line.kind == changeKind {
            return changeKind == .removed ? .red.opacity(0.09) : .green.opacity(0.09)
        }
        return .clear
    }
}

private struct DiffSplitCellView: View {
    let line: DiffPatchLine?
    let lineNumber: Int?
    let background: Color

    private var gutterWidth: CGFloat { 38 }

    var body: some View {
        HStack(spacing: 0) {
            Text(lineNumber.map(String.init) ?? "")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: gutterWidth, alignment: .trailing)
                .padding(.trailing, 8)
            Text(displayText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
        }
        .background(background)
    }

    /// 去掉 +/-/空格前缀后的内容;空行渲染为单个空格。
    private var displayText: String {
        guard let line else { return "" }
        let text = String(line.text.dropFirst())
        return text.isEmpty ? " " : text
    }
}

private struct DiffPatchLineView: View {
    let line: DiffPatchLine

    private var gutterWidth: CGFloat { 38 }
    private var signWidth: CGFloat { 14 }

    var body: some View {
        Group {
            switch line.kind {
            case .hunkHeader:
                hunkRow
            case .note:
                noteRow
            default:
                contentRow
            }
        }
        .background(rowBackground)
    }

    private var contentRow: some View {
        HStack(spacing: 0) {
            gutter(line.oldLineNumber)
            gutter(line.newLineNumber)
            sign
            content
        }
    }

    /// hunk 头占据整行,行号栏留空保持列对齐;`text` 已含尾部函数上下文,不再另加一份。
    private var hunkRow: some View {
        HStack(spacing: 0) {
            gutter(nil)
            gutter(nil)
            Text(line.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
                .textSelection(.enabled)
        }
    }

    private var noteRow: some View {
        Text(line.text)
            .font(.system(size: 10, design: .monospaced))
            .italic()
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, gutterWidth * 2 + signWidth + 8)
            .padding(.trailing, 8)
    }

    private func gutter(_ number: Int?) -> some View {
        Text(number.map(String.init) ?? "")
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.tertiary)
            .frame(width: gutterWidth, alignment: .trailing)
            .padding(.trailing, 8)
    }

    @ViewBuilder
    private var sign: some View {
        Text(signSymbol)
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(signColor)
            .frame(width: signWidth)
    }

    private var content: some View {
        Text(displayText)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 8)
    }

    /// 去掉 +/-/空格前缀后的内容;空行渲染为单个空格。
    private var displayText: String {
        let text = String(line.text.dropFirst())
        return text.isEmpty ? " " : text
    }

    private var signSymbol: String {
        switch line.kind {
        case .added: return "+"
        case .removed: return "-"
        default: return ""
        }
    }

    private var signColor: Color {
        switch line.kind {
        case .added: return .green
        case .removed: return .red
        default: return .clear
        }
    }

    private var rowBackground: Color {
        switch line.kind {
        case .added: return .green.opacity(0.09)
        case .removed: return .red.opacity(0.09)
        case .hunkHeader: return Color.accentColor.opacity(0.07)
        default: return .clear
        }
    }
}
