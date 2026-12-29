import PipiProtocol
import PipiRuntime
import SwiftUI

/// 首页项目分组卡片（对标 Codex / Antigravity，对齐 `docs/ios-design.md §2.6` 与交互原型 v3）。
///
/// 采用纯净语义底色（不使用 Liquid Glass），头部支持折叠/展开。
struct ProjectSessionGroupCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let group: ProjectSessionGroup
    let isCollapsed: Bool
    let showHostTag: Bool
    let hasDraft: (SessionKey) -> Bool
    let onToggleCollapse: () -> Void
    let onSelectSession: (SessionKey) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.small) {
            groupHeader

            if !isCollapsed {
                VStack(spacing: 0) {
                    ForEach(Array(group.sessions.enumerated()), id: \.element.id) { index, item in
                        groupedSessionRow(item)
                        if index < group.sessions.count - 1 {
                            Divider()
                                .padding(.leading, PipiSpacing.medium + 16)
                        }
                    }
                }
                .background(
                    PipiColor.bgSurface,
                    in: .rect(cornerRadius: PipiRadius.card, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                        .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(PipiMotion.standard(reduceMotion: reduceMotion), value: isCollapsed)
    }

    private var groupHeader: some View {
        HStack(spacing: PipiSpacing.small) {
            Button(action: onToggleCollapse) {
                HStack(spacing: PipiSpacing.small) {
                    Image(systemName: group.isScratchpad ? "sparkles" : "folder.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PipiColor.textSecondary)

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(group.projectName)
                                .font(PipiTypography.secondary.weight(.semibold))
                                .foregroundStyle(PipiColor.textPrimary)
                                .lineLimit(1)

                            Text("\(group.sessions.count)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(PipiColor.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(PipiColor.bgSurface, in: Capsule())

                            if showHostTag, let hostName = group.hostName {
                                hostChip(hostName)
                            }
                        }

                        if !group.isScratchpad, let cwd = group.cwd {
                            Text(HomeFormatters.compactPath(cwd))
                                .font(.caption2.monospaced())
                                .foregroundStyle(PipiColor.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: PipiSpacing.small)

                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(PipiColor.textSecondary)
                        .rotationEffect(.degrees(isCollapsed ? -90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, PipiSpacing.xSmall)
    }

    private func groupedSessionRow(_ item: WorkspaceSessionItem) -> some View {
        Button {
            onSelectSession(item.key)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: PipiSpacing.small) {
                    sessionStateIndicator(item.summary.state)

                    Text(rowTitle(item))
                        .font(PipiTypography.secondary.weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)
                        .lineLimit(1)

                    rowBadges(item)

                    Spacer()

                    Text(HomeFormatters.shortTime(timestampMs: item.summary.updatedAt))
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                }

                HStack(spacing: PipiSpacing.small) {
                    if showHostTag, group.isScratchpad {
                        hostChip(item.hostName)
                    }

                    Text(snippetText(item))
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .padding(.leading, 16)
            }
            .padding(PipiSpacing.medium + 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func rowBadges(_ item: WorkspaceSessionItem) -> some View {
        if item.summary.source == .terminal {
            badge("终端同步")
        }
        if item.summary.mode == .planOnly {
            badge("仅计划")
        }
        if item.hasPendingReview {
            badge("待审")
        }
        if item.hasPendingUIRequest {
            badge("待确认")
        }
        if hasDraft(item.key) {
            badge("草稿")
        }
    }

    private func hostChip(_ name: String) -> some View {
        Text(name)
            .font(.caption2.monospaced())
            .foregroundStyle(PipiColor.textSecondary)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(PipiColor.bgCanvas, in: .rect(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
            )
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(PipiColor.textSecondary)
            .lineLimit(1)
    }

    private func rowTitle(_ item: WorkspaceSessionItem) -> String {
        let title = item.summary.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty, title != item.summary.projectName {
            return title
        }
        if group.isScratchpad {
            return "随手聊会话"
        }
        return item.summary.projectName
    }

    private func snippetText(_ item: WorkspaceSessionItem) -> String {
        if let snippet = item.lastSnippet, !snippet.isEmpty {
            return snippet
        }
        let title = item.summary.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty, title != rowTitle(item) {
            return title
        }
        return "暂无消息"
    }

    @ViewBuilder
    private func sessionStateIndicator(_ state: SessionState) -> some View {
        if state == .closed {
            Circle()
                .strokeBorder(PipiColor.textSecondary.opacity(0.55), lineWidth: 1.5)
                .frame(width: 8, height: 8)
                .accessibilityElement()
                .accessibilityLabel(stateLabel(state))
        } else {
            PipiStatusDot(color: stateColor(state), size: 8)
                .accessibilityElement()
                .accessibilityLabel(stateLabel(state))
        }
    }

    private func stateLabel(_ state: SessionState) -> String {
        switch state {
        case .running: "运行中"
        case .waitingReview: "待审阅"
        case .waitingUI: "待确认"
        case .idle: "空闲"
        case .error: "异常"
        case .closed: "历史会话"
        }
    }

    private func stateColor(_ state: SessionState) -> Color {
        switch state {
        case .running:
            return PipiColor.accent
        case .waitingReview, .waitingUI:
            return PipiColor.semanticPending
        case .idle:
            return PipiColor.semanticSuccess
        case .error:
            return PipiColor.semanticDanger
        case .closed:
            return PipiColor.textSecondary
        }
    }
}
