import PipiProtocol
import PipiRuntime
import SwiftUI

/// 首页项目分组卡片（对标 Codex / Antigravity，对齐 `docs/ios-design.md §2.6` 与交互原型 v3）。
///
/// 采用纯净语义底色（不使用 Liquid Glass），头部支持折叠/展开与一键在该项目/随手聊下新建任务。
struct ProjectSessionGroupCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let group: ProjectSessionGroup
    let isCollapsed: Bool
    let showHostTag: Bool
    let hasDraft: (SessionKey) -> Bool
    let onToggleCollapse: () -> Void
    let onQuickCreate: () -> Void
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
                        .foregroundStyle(group.isScratchpad ? PipiColor.accent : PipiColor.textSecondary)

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

            Button(action: onQuickCreate) {
                Image(systemName: "plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.accent)
                    .frame(width: 28, height: 28)
                    .background(PipiColor.accent.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(group.isScratchpad ? "新建随手聊" : "在 \(group.projectName) 新建会话")
        }
        .padding(.horizontal, PipiSpacing.xSmall)
    }

    private func groupedSessionRow(_ item: WorkspaceSessionItem) -> some View {
        Button {
            onSelectSession(item.key)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: PipiSpacing.small) {
                    PipiStatusDot(color: stateColor(item.summary.state), size: 8)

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
            badge("终端同步", color: PipiColor.accent)
        }
        if item.summary.mode == .planOnly {
            badge("Plan-Only", color: PipiColor.semanticSuccess)
        }
        if item.hasPendingReview {
            badge("待审", color: PipiColor.semanticPending)
        }
        if item.hasPendingUIRequest {
            badge("待确认", color: PipiColor.accent)
        }
        if hasDraft(item.key) {
            badge("草稿", color: PipiColor.semanticPending)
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

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: .rect(cornerRadius: 6, style: .continuous))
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
        return "会话已就绪，点击进入流式对话。"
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
