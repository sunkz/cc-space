import AppKit
import SwiftUI

extension View {
    /// 悬浮提示。
    /// - Parameters:
    ///   - providesLabel: 是否同时把文案作为 `accessibilityLabel`。
    ///     仅图标按钮(没有可见文字)应传 true:此前只设了 hint 不设 label,
    ///     VoiceOver 下这些按钮是没有名字的控件。已有可见文字/已显式设 label 的
    ///     控件不要传,避免覆盖更精确的 label。
    ///   - label: 无障碍名称与悬浮文案不一致时传入(如文案尾部带配置提示),
    ///     传入即按已设置 label 处理;悬浮气泡仍用 `text`。
    ///   - hint: 无障碍提示与悬浮文案不一致时传入。
    ///
    ///   label 与 hint 相同的话只挂 label:同一串文案会被 VoiceOver
    ///   先当 label 读、再当 hint 原样重读一遍。
    ///
    ///   三分支的分流规则抽在 `CCSpaceQuickHelpResolution.resolve`(纯值,有单测矩阵)。
    @ViewBuilder
    func ccspaceQuickHelp(
        _ text: String?,
        providesLabel: Bool = false,
        label: String? = nil,
        hint: String? = nil
    ) -> some View {
        if let text, text.isEmpty == false {
            modifier(CCSpaceQuickHelpModifier(
                text: text,
                providesLabel: providesLabel,
                label: label,
                hint: hint
            ))
        } else {
            self
        }
    }
}

/// `ccspaceQuickHelp` 的 label/hint 分流结果(纯值,便于单测;语义见该方法的参数说明)。
///
/// 三分支:只挂 label(label 与 hint 相同或 hint 缺省时去重)、label+hint、只挂 hint;
/// `text` 为空表示整体跳过(label/hint 均 nil,不挂 modifier)。
struct CCSpaceQuickHelpResolution: Equatable {
    let label: String?
    let hint: String?

    static func resolve(
        text: String?,
        providesLabel: Bool = false,
        label: String? = nil,
        hint: String? = nil
    ) -> CCSpaceQuickHelpResolution {
        guard let text, text.isEmpty == false else {
            return CCSpaceQuickHelpResolution(label: nil, hint: nil)
        }
        let resolvedLabel: String? = label ?? (providesLabel ? text : nil)
        let resolvedHint = hint ?? text
        if let resolvedLabel, resolvedHint == resolvedLabel {
            // 同一串文案只进 label:再作 hint 会被 VoiceOver 原样重读一遍。
            return CCSpaceQuickHelpResolution(label: resolvedLabel, hint: nil)
        }
        return CCSpaceQuickHelpResolution(label: resolvedLabel, hint: resolvedHint)
    }
}

private struct CCSpaceQuickHelpModifier: ViewModifier {
    let text: String
    let providesLabel: Bool
    let label: String?
    let hint: String?

    @Environment(\.ccspaceQuickHelpEnabled) private var isEnabled
    @State private var isHovering = false

    @ViewBuilder
    func body(content: Content) -> some View {
        attached(content)
    }

    /// 关掉时只撤掉桥接视图,无障碍属性照常挂:截图场景不要气泡,但 AX 语义不能跟着丢。
    /// 桥接 NSView 只在悬停时挂载:详情页/设置页每行有多个挂点,常驻会往窗口里塞成百上千个
    /// NSView + NSTrackingArea(macOS 26 下放大为明显的滚动/渲染卡顿),离开即拆。
    @ViewBuilder
    private func bridge(_ content: Content) -> some View {
        if isEnabled {
            content
                .onHover { hovering in
                    isHovering = hovering
                }
                .overlay {
                    if isHovering {
                        CCSpaceQuickHelpBridge(text: text)
                    }
                }
        } else {
            content
        }
    }

    @ViewBuilder
    private func attached(_ content: Content) -> some View {
        // 分流只走 CCSpaceQuickHelpResolution(与单测同一份实现),这里只负责按结果挂属性。
        let resolution = CCSpaceQuickHelpResolution.resolve(
            text: text,
            providesLabel: providesLabel,
            label: label,
            hint: hint
        )
        if let resolvedLabel = resolution.label, let resolvedHint = resolution.hint {
            bridge(content)
                .accessibilityLabel(resolvedLabel)
                .accessibilityHint(resolvedHint)
        } else if let resolvedLabel = resolution.label {
            bridge(content)
                .accessibilityLabel(resolvedLabel)
        } else if let resolvedHint = resolution.hint {
            bridge(content)
                .accessibilityHint(resolvedHint)
        }
    }
}

private struct CCSpaceQuickHelpEnabledKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// 悬停气泡总开关。README 截图场景置假——指针停在控件上时气泡会被一起截进图里。
    var ccspaceQuickHelpEnabled: Bool {
        get { self[CCSpaceQuickHelpEnabledKey.self] }
        set { self[CCSpaceQuickHelpEnabledKey.self] = newValue }
    }
}

private struct CCSpaceQuickHelpBridge: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> CCSpaceQuickHelpTrackingView {
        let view = CCSpaceQuickHelpTrackingView()
        view.update(text: text)
        return view
    }

    func updateNSView(_ nsView: CCSpaceQuickHelpTrackingView, context: Context) {
        nsView.update(text: text)
    }

    static func dismantleNSView(_ nsView: CCSpaceQuickHelpTrackingView, coordinator: ()) {
        nsView.prepareForDismantle()
    }
}

/// 「同一时刻只有一个持有者」状态机(纯值,便于单测)。
///
/// 弱引用持有,不拖住 owner:登记者是被 SwiftUI 随时拆除的视图,强引用会把
/// 已离屏的视图连同它的气泡一起留在内存里。
struct CCSpaceQuickHelpOwnership<Owner: AnyObject> {
    private(set) weak var active: Owner?

    /// 登记新持有者,返回需要被关掉的前任;与新人是同一对象时返回 nil。
    /// **先登记后通知**:前任被通知时会回灌一次 `release(前任)`,
    /// 此时新人已在位,不会被那次释放连带清掉。
    mutating func claim(_ owner: Owner) -> Owner? {
        let previous = active === owner ? nil : active
        active = owner
        return previous
    }

    /// 释放登记,仅在自己仍是登记持有者时生效(非持有者的关闭动作不得误删后继)。
    mutating func release(_ owner: Owner) {
        if active === owner {
            active = nil
        }
    }
}

/// 全局「同一时刻只有一个气泡」协调器。
///
/// 每个 `ccspaceQuickHelp` 各持一个独立 `NSPopover`,彼此不知情:
/// - 嵌套挂点(整行 + 行内图标按钮)的 overlay 会同时进入 → 两个气泡一起弹;
/// - 快速扫过一排相邻按钮、或列表在静止的指针下重排时,前一个还没被关掉,
///   后一个已经冒出,位置近的两个窗口直接叠在一起。
/// 呈现新气泡前经此登记,把上一个立刻关掉;旧持有者自行关闭时释放登记。
@MainActor
private final class CCSpaceQuickHelpCoordinator {
    static let shared = CCSpaceQuickHelpCoordinator()

    private var ownership = CCSpaceQuickHelpOwnership<CCSpaceQuickHelpTrackingView>()

    private init() {}

    func claimActive(_ view: CCSpaceQuickHelpTrackingView) {
        guard let previous = ownership.claim(view) else { return }
        previous.closePopover()
    }

    func releaseActive(_ view: CCSpaceQuickHelpTrackingView) {
        ownership.release(view)
    }
}

private final class CCSpaceQuickHelpTrackingView: NSView {
    private let hoverDelay = Duration.milliseconds(120)

    private var trackingArea: NSTrackingArea?
    private var pendingShowTask: Task<Void, Never>?
    private var popoverEventMonitor: Any?
    private var notificationObservers: [NSObjectProtocol] = []
    private var text: String = ""
    /// 按需创建,不再用 lazy var:`update(text:)` 每次渲染都会访问,之前会为每个提示挂点
    /// 提前实例化一个 NSPopover(详情页/设置页可达数百个,NSPopover 仅悬停时才需要)。
    private var popover: NSPopover?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()

        if let trackingArea {
            removeTrackingArea(trackingArea)
        }

        let options: NSTrackingArea.Options = [
            .activeInKeyWindow,
            .inVisibleRect,
            .mouseEnteredAndExited
        ]
        let trackingArea = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(trackingArea)
        self.trackingArea = trackingArea
        // 桥接视图在指针已经悬停时才挂载:此时不会补发 mouseEntered,主动按当前指针位置排一次展示。
        scheduleShowIfPointerInside()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        schedulePopoverShow()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        closePopover()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            closePopover()
            removeNotificationObservers()
        } else {
            scheduleShowIfPointerInside()
        }
    }

    func update(text: String) {
        self.text = text
        if let popover, popover.isShown {
            refreshPopoverContent(popover)
        }
    }

    func closePopover() {
        CCSpaceQuickHelpCoordinator.shared.releaseActive(self)
        pendingShowTask?.cancel()
        pendingShowTask = nil
        removePopoverEventMonitor()
        removeNotificationObservers()

        if let popover {
            if popover.isShown {
                popover.performClose(nil)
            }
            self.popover = nil
        }
    }

    /// SwiftUI 拆除视图时的兜底清理:三个 block 观察者依赖 viewDidMoveToWindow 的
    /// 副作用清理,dismantle 时刻视图可能已摘窗、不再触发那条路径,会一直挂到进程结束。
    /// 不放 deinit:NSView 隐式 @MainActor 而 deinit 是非隔离上下文,Swift 6 下访问有隔离风险。
    func prepareForDismantle() {
        closePopover()
        removeNotificationObservers()
    }

    /// 观察者只在气泡展示期间注册:此前每个提示挂点常驻 3 个通知观察者,
    /// 窗口失焦/App 失活时会一次性向成百上千个视图派发并各起一个 Task,造成主线程尖刺。
    private func installNotificationObservers() {
        guard notificationObservers.isEmpty, let window else { return }

        let center = NotificationCenter.default
        notificationObservers = [
            center.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.closePopover()
                }
            },
            center.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.closePopover()
                }
            },
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.closePopover()
                }
            }
        ]
    }

    private func removeNotificationObservers() {
        let center = NotificationCenter.default
        for observer in notificationObservers {
            center.removeObserver(observer)
        }
        notificationObservers.removeAll()
    }

    private func scheduleShowIfPointerInside() {
        guard window != nil,
              popover == nil,
              pendingShowTask == nil,
              isPointerInsideTrackedBounds() else { return }
        schedulePopoverShow()
    }

    private func schedulePopoverShow() {
        pendingShowTask?.cancel()
        let delay = self.hoverDelay

        pendingShowTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard Task.isCancelled == false, let self else { return }
            self.showPopover()
            self.pendingShowTask = nil
        }
    }

    private func showPopover() {
        guard text.isEmpty == false, window != nil, isPointerInsideTrackedBounds() else { return }

        // 先抢占:上一个气泡(整行的、或刚划过去的相邻按钮的)立刻关掉,
        // 避免两个 NSPopover 窗口同时在场、位置接近时叠在一起。
        CCSpaceQuickHelpCoordinator.shared.claimActive(self)

        let popover = ensurePopover()
        refreshPopoverContent(popover)

        if popover.isShown == false {
            popover.show(relativeTo: bounds, of: self, preferredEdge: .minY)
        }
        installNotificationObservers()
        configurePopoverWindow()
        installPopoverEventMonitor()
    }

    private func ensurePopover() -> NSPopover {
        if let popover {
            return popover
        }
        let created = NSPopover()
        created.behavior = .applicationDefined
        created.animates = false
        popover = created
        return created
    }

    private func refreshPopoverContent(_ popover: NSPopover) {
        let metrics = CCSpaceQuickHelpLayoutMetrics(text: text)
        let controller = NSHostingController(
            rootView: CCSpaceQuickHelpBubble(
                text: text,
                textWidth: metrics.textWidth
            )
        )
        let view = controller.view
        let size = metrics.popoverSize

        view.frame = NSRect(origin: .zero, size: size)
        popover.contentSize = size
        popover.contentViewController = controller
        // 整体替换 contentViewController 后弹窗窗口的配置(如 ignoresMouseEvents)会随旧
        // 窗口丢失,重新配置一次;未呈现时 view.window 为 nil,调用是安全的空操作。
        configurePopoverWindow()
    }

    private func configurePopoverWindow() {
        popover?.contentViewController?.view.window?.ignoresMouseEvents = true
    }

    private func installPopoverEventMonitor() {
        guard popoverEventMonitor == nil else { return }

        popoverEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [
                .mouseMoved,
                .leftMouseDragged,
                .rightMouseDragged,
                .otherMouseDragged,
                .leftMouseDown,
                .rightMouseDown,
                .otherMouseDown,
                .scrollWheel,
            ]
        ) { [weak self] event in
            self?.handleTrackedPointerEvent()
            return event
        }
    }

    private func removePopoverEventMonitor() {
        if let popoverEventMonitor {
            NSEvent.removeMonitor(popoverEventMonitor)
            self.popoverEventMonitor = nil
        }
    }

    private func handleTrackedPointerEvent() {
        guard let popover, popover.isShown else {
            removePopoverEventMonitor()
            return
        }

        guard isPointerInsideTrackedBounds() else {
            closePopover()
            return
        }
    }

    private func isPointerInsideTrackedBounds() -> Bool {
        guard let window, bounds.width > 0, bounds.height > 0 else { return false }
        let pointerLocation = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return CCSpaceQuickHelpPointerBounds(bounds: bounds).contains(pointerLocation)
    }
}

struct CCSpaceQuickHelpLayoutMetrics {
    static let maxTextWidth: CGFloat = 240
    static let horizontalPadding: CGFloat = 10
    static let verticalPadding: CGFloat = 7

    let textWidth: CGFloat
    let popoverSize: CGSize

    init(text: String) {
        let resolvedTextWidth = min(Self.maxTextWidth, Self.preferredSingleLineWidth(for: text))
        let textHeight = Self.textBoundingRect(for: text, width: resolvedTextWidth).height

        textWidth = resolvedTextWidth
        popoverSize = CGSize(
            width: ceil(resolvedTextWidth + (Self.horizontalPadding * 2)),
            height: ceil(textHeight + (Self.verticalPadding * 2))
        )
    }

    private static func preferredSingleLineWidth(for text: String) -> CGFloat {
        let lines = text.components(separatedBy: .newlines)
        let widestLine = lines
            .map { ceil(($0 as NSString).size(withAttributes: textAttributes).width) }
            .max() ?? 0
        return max(1, widestLine)
    }

    private static func textBoundingRect(for text: String, width: CGFloat) -> CGRect {
        (text as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: textAttributes
        )
    }

    nonisolated(unsafe) private static let textAttributes: [NSAttributedString.Key: Any] = {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = .byWordWrapping

        return [
            .font: NSFont.preferredFont(forTextStyle: .caption1),
            .paragraphStyle: paragraphStyle
        ]
    }()
}

struct CCSpaceQuickHelpPointerBounds {
    static let exitTolerance: CGFloat = 4

    let bounds: CGRect

    func contains(_ point: CGPoint) -> Bool {
        bounds.insetBy(dx: -Self.exitTolerance, dy: -Self.exitTolerance).contains(point)
    }
}

private struct CCSpaceQuickHelpBubble: View {
    let text: String
    let textWidth: CGFloat

    var body: some View {
        // 不画背景:透出 NSPopover 原生毛玻璃 chrome,
        // 与 ccspacePopover 呈现的弹窗共用同一套材质。
        Text(text)
            .font(.caption)
            .foregroundStyle(.primary)
            .multilineTextAlignment(.leading)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: textWidth, alignment: .leading)
            .padding(.horizontal, CCSpaceQuickHelpLayoutMetrics.horizontalPadding)
            .padding(.vertical, CCSpaceQuickHelpLayoutMetrics.verticalPadding)
    }
}
