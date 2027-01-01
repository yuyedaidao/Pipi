import PipiProtocol
import SwiftUI

/// 对话页顶栏标题、副标题与状态点纯映射工具（解耦 `ChatView` 视图层体积）。
enum ChatHeaderFormatter {
    static func explicitTitle(for summary: SessionSummary?) -> String? {
        guard let summary else { return nil }
        let trimmed = summary.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if summary.isScratchpad {
            if trimmed == "Scratchpad" || trimmed == "随手聊" || trimmed == "随手聊会话" {
                return nil
            }
            return trimmed
        }
        let project = summary.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        return (!project.isEmpty && trimmed == project) ? nil : trimmed
    }

    static func title(for summary: SessionSummary?, fallbackSessionId: String) -> String {
        if let explicit = explicitTitle(for: summary) {
            return explicit
        }
        guard let summary else { return fallbackSessionId }
        return summary.isScratchpad ? "随手聊" : summary.projectName
    }

    static func subtitle(
        for summary: SessionSummary?,
        hostName: String,
        isHostOnline: Bool
    ) -> String {
        var parts: [String] = []
        if let summary,
           !summary.isScratchpad,
           explicitTitle(for: summary) != nil,
           !summary.projectName.isEmpty {
            parts.append(summary.projectName)
        }
        parts.append(hostName)
        if summary?.mode == .planOnly {
            parts.append("仅计划")
        }
        if summary?.state == .closed, isHostOnline {
            parts.append("历史会话")
        }
        if !isHostOnline {
            parts.append("离线")
        }
        return parts.joined(separator: " · ")
    }

    static func dotColor(for state: SessionState?, isHostOnline: Bool) -> Color {
        guard isHostOnline else { return PipiColor.textSecondary }
        switch state {
        case .running:
            return PipiColor.accent
        case .waitingReview, .waitingUI:
            return PipiColor.semanticPending
        case .error:
            return PipiColor.semanticDanger
        case .closed:
            return PipiColor.textSecondary
        default:
            return PipiColor.semanticSuccess
        }
    }
}

/// 对话页顶栏居中标题区（状态点 + 主标题 + 归属副标题）。
struct ChatHeaderTitleView: View {
    let title: String
    let subtitle: String
    let dotColor: Color

    var body: some View {
        VStack(spacing: 1) {
            HStack(spacing: 6) {
                PipiStatusDot(color: dotColor, size: 7)
                Text(title)
                    .font(PipiTypography.secondary.weight(.semibold))
                    .foregroundStyle(PipiColor.textPrimary)
                    .lineLimit(1)
            }

            Text(subtitle)
                .font(.caption2.monospaced())
                .foregroundStyle(PipiColor.textSecondary)
                .lineLimit(1)
        }
    }
}

/// 对话页右上角系统原生「更多」菜单（查看 Diff / 重命名会话），自动融入 iOS 26 单层原生液态玻璃导航栏。
struct ChatMoreMenu: View {
    let isScratchpad: Bool
    let gitStatus: GitStatusSummary?
    let isHostOnline: Bool
    let isRenaming: Bool
    let onOpenDiff: () -> Void
    let onRename: () -> Void

    var body: some View {
        Menu {
            if !isScratchpad {
                Button(action: onOpenDiff) {
                    Label(diffMenuTitle, systemImage: "arrow.triangle.branch")
                }
                .disabled(!isHostOnline)
            }

            Button(action: onRename) {
                Label("重命名会话", systemImage: "pencil")
            }
            .disabled(!isHostOnline || isRenaming)
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("更多操作")
    }

    private var diffMenuTitle: String {
        if let gitStatus, gitStatus.isGitRepo, gitStatus.hasChanges {
            return "查看 Diff（\(gitStatus.changedFiles)）"
        }
        return "查看 Diff"
    }
}
