import SwiftUI

enum CCSpaceFeedbackStyle: Equatable {
    case success
    case info
    case warning
    case error

    var systemImage: String {
        switch self {
        case .success:
            return "checkmark.circle.fill"
        case .info:
            return "info.circle.fill"
        case .warning:
            return "exclamationmark.circle.fill"
        case .error:
            return "exclamationmark.triangle.fill"
        }
    }

    var foregroundColor: Color {
        switch self {
        case .success:
            return .green
        case .info:
            return .secondary
        case .warning:
            return .orange
        case .error:
            return .red
        }
    }

    var backgroundColor: Color {
        switch self {
        case .success:
            return Color.green.opacity(0.07)
        case .info:
            return Color.primary.opacity(0.02)
        case .warning:
            return Color.orange.opacity(0.08)
        case .error:
            return Color.red.opacity(0.05)
        }
    }
}

extension CCSpaceFeedbackStyle {
    /// 展示层样式到通知层样式的映射(Views → Services 方向,保持 Services 不依赖 Views)。
    var notificationStyle: NotificationStyle {
        switch self {
        case .success: return .success
        case .info: return .info
        case .warning: return .warning
        case .error: return .error
        }
    }
}

struct CCSpaceFeedback: Equatable {
    let style: CCSpaceFeedbackStyle
    let message: String
    var details: String?

    var systemImage: String {
        style.systemImage
    }

    init(style: CCSpaceFeedbackStyle, message: String, details: String? = nil) {
        self.style = style
        self.message = message
        self.details = details
    }
}

struct CCSpaceFeedbackBanner: View {
    let feedback: CCSpaceFeedback
    /// 提供时在右上角展示关闭按钮。error 样式不参与自动消失(见
    /// CCSpaceFeedbackAutoDismissModifier),没有手动入口用户就只能等视图重建,
    /// 长驻错误横幅必须可关闭。
    var onClose: (() -> Void)? = nil
    @State private var isDetailsExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Label(feedback.message, systemImage: feedback.systemImage)
                    .font(.callout)
                    .foregroundStyle(feedback.style.foregroundColor)

                Spacer(minLength: 4)

                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("关闭提示")
                    .accessibilityLabel("关闭提示")
                }
            }

            if let details = feedback.details {
                if isDetailsExpanded {
                    Text(details)
                        .font(.caption)
                        .foregroundStyle(feedback.style.foregroundColor.opacity(0.85))
                        .textSelection(.enabled)
                } else {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isDetailsExpanded = true
                        }
                    } label: {
                        Text("展开详情")
                            .font(.caption)
                            .foregroundStyle(feedback.style.foregroundColor.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .ccspaceInsetPanel(background: feedback.style.backgroundColor)
        // 同一宿主连续展示不同反馈时,上一条的"展开详情"不应让下一条默认展开。
        .onChange(of: feedback) { _, _ in
            isDetailsExpanded = false
        }
    }
}

enum CCSpaceFeedbackFactory {
    static func actionSuccess(_ message: String) -> CCSpaceFeedback {
        CCSpaceFeedback(
            style: .success,
            message: message
        )
    }

    static func actionError(action: String, error: Error) -> CCSpaceFeedback {
        // 与仓库行红字同源:WorkplaceRuntimeService 各失败分支是「先写 lastError =
        // UserFacingError.message(for:) 再原样 throw」,这里若取 error.localizedDescription,
        // 同一次失败行内是中文、Toast/系统通知却漏出英文原文。保留 <action>失败： 前缀,
        // 否则通知/横幅会丢掉"是哪个动作失败"的上下文。
        CCSpaceFeedback(
            style: .error,
            message: "\(action)失败：\(UserFacingError.message(for: error))"
        )
    }

    static func repositoryActionResult(
        repositoryName: String,
        syncState: RepositorySyncState?,
        successMessage: String,
        fallbackFailureMessage: String
    ) -> CCSpaceFeedback {
        guard let syncState else {
            return CCSpaceFeedback(style: .error, message: fallbackFailureMessage)
        }
        if syncState.status == .success {
            return actionSuccess(successMessage)
        }
        return CCSpaceFeedback(
            style: .error,
            message: "\(fallbackFailureMessage)：\(syncState.lastError ?? "未知错误")"
        )
    }

    static func bulkSyncSummary(
        successCount: Int,
        failedCount: Int,
        skippedCount: Int = 0
    ) -> CCSpaceFeedback {
        if failedCount > 0 && successCount > 0 {
            return CCSpaceFeedback(
                style: .warning,
                message: bulkSyncMessage(
                    successCount: successCount,
                    failedCount: failedCount,
                    skippedCount: skippedCount
                )
            )
        }
        if failedCount > 0 {
            return CCSpaceFeedback(
                style: .error,
                message: skippedCount > 0
                    ? "同步失败，\(failedCount) 个失败，\(skippedCount) 个跳过"
                    : "同步失败，\(failedCount) 个仓库失败"
            )
        }
        if successCount > 0 && skippedCount > 0 {
            return CCSpaceFeedback(
                style: .info,
                message: "已同步 \(successCount) 个仓库，跳过 \(skippedCount) 个"
            )
        }
        if skippedCount > 0 {
            return CCSpaceFeedback(
                style: .info,
                message: "没有需要同步的仓库，已跳过 \(skippedCount) 个未关联远端的仓库"
            )
        }
        if successCount == 0 {
            return CCSpaceFeedback(
                style: .info,
                message: "没有可同步的仓库"
            )
        }
        return actionSuccess("已同步 \(successCount) 个仓库")
    }

    private static func bulkSyncMessage(
        successCount: Int,
        failedCount: Int,
        skippedCount: Int
    ) -> String {
        if skippedCount > 0 {
            return "同步完成，\(successCount) 个成功，\(failedCount) 个失败，\(skippedCount) 个跳过"
        }
        return "同步完成，\(successCount) 个成功，\(failedCount) 个失败"
    }
}
