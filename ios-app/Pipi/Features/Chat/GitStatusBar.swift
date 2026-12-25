import PipiProtocol
import PipiRuntime
import SwiftUI

/// 对话页顶部的轻量 Git 状态条（仅在 `isGitRepo == true` 时显示，`docs/prd.md §2.2`）。
///
/// 有改动时采用轻盈悬浮 Liquid Glass 强调；工作区干净时退回纯净语义底色静音条，保持阅读画布克制。
struct GitStatusBar: View {
    let status: GitStatusSummary
    let sessionKey: SessionKey
    let projectName: String

    var body: some View {
        NavigationLink(
            value: AppRoute.diffReview(
                DiffReviewRoute(
                    sessionKey: sessionKey,
                    projectName: projectName,
                    initialStatus: status
                )
            )
        ) {
            rowContent
                .padding(.horizontal, PipiSpacing.medium)
                .padding(.vertical, PipiSpacing.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(GitStatusBarSurface(hasChanges: status.hasChanges))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilitySummary)
    }

    private var rowContent: some View {
        HStack(spacing: PipiSpacing.small) {
            Image(systemName: "arrow.triangle.branch")
                .font(.caption.weight(.semibold))
                .foregroundStyle(status.hasChanges ? PipiColor.accent : PipiColor.textSecondary)

            Text(branchLabel)
                .font(.caption.monospaced().weight(.medium))
                .foregroundStyle(PipiColor.textPrimary)
                .lineLimit(1)

            Text("·")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)

            Text(status.hasChanges ? "\(status.changedFiles) 文件" : "无未提交改动")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
                .lineLimit(1)

            Spacer(minLength: PipiSpacing.small)

            if status.hasChanges {
                HStack(spacing: 6) {
                    if status.additions > 0 {
                        Text("+\(status.additions)")
                            .foregroundStyle(PipiColor.semanticSuccess)
                    }
                    if status.deletions > 0 {
                        Text("-\(status.deletions)")
                            .foregroundStyle(PipiColor.semanticDanger)
                    }
                }
                .font(.caption.monospaced().weight(.semibold))
            }

            HStack(spacing: 2) {
                Text(status.hasChanges ? "审 Diff" : "Diff")
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
            }
            .font(PipiTypography.caption.weight(.semibold))
            .foregroundStyle(status.hasChanges ? PipiColor.accent : PipiColor.textSecondary)
            .fixedSize()
        }
    }

    private var branchLabel: String {
        let trimmed = status.branch?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "HEAD" : trimmed
    }

    private var accessibilitySummary: String {
        if status.hasChanges {
            return "Git 分支 \(branchLabel)，\(status.changedFiles) 个改动文件，新增 \(status.additions) 行，删除 \(status.deletions) 行，点击审阅 Diff"
        }
        return "Git 分支 \(branchLabel)，工作区无未提交改动，点击查看 Diff"
    }
}

private struct GitStatusBarSurface: ViewModifier {
    let hasChanges: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
        if hasChanges {
            content.pipiGlass(in: shape, interactive: true)
        } else {
            content
                .background(PipiColor.bgSurface, in: shape)
                .overlay(
                    shape.strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
                )
        }
    }
}

#Preview("Git 状态条 - 有改动（浅色）") {
    let key = SessionKey(hostId: "h1", sessionId: "s1")
    NavigationStack {
        GitStatusBar(
            status: GitStatusSummary(
                isGitRepo: true,
                branch: "main",
                changedFiles: 3,
                stagedFiles: 1,
                unstagedFiles: 2,
                additions: 48,
                deletions: 12
            ),
            sessionKey: key,
            projectName: "Pipi"
        )
        .padding()
    }
    .preferredColorScheme(.light)
}

#Preview("Git 状态条 - 无改动与深色") {
    let key = SessionKey(hostId: "h1", sessionId: "s1")
    NavigationStack {
        VStack(spacing: 12) {
            GitStatusBar(
                status: GitStatusSummary(
                    isGitRepo: true,
                    branch: "feature/diff",
                    changedFiles: 2,
                    additions: 14,
                    deletions: 5
                ),
                sessionKey: key,
                projectName: "Pipi"
            )
            GitStatusBar(
                status: GitStatusSummary(isGitRepo: true, branch: "main"),
                sessionKey: key,
                projectName: "Pipi"
            )
        }
        .padding()
    }
    .preferredColorScheme(.dark)
}
