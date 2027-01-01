import PipiProtocol
import PipiRuntime
import SwiftUI

/// 原生分组 `List` 的可折叠项目组头（对齐 `docs/ios-design.md §2.6`）。
struct ProjectSessionSectionHeader: View {
    let group: ProjectSessionGroup
    let isCollapsed: Bool
    let showHostTag: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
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
                            .background(PipiColor.bgGroupedSurface, in: Capsule())

                        if showHostTag, let hostName = group.hostName {
                            WorkspaceHostTag(name: hostName)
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
            .padding(.bottom, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(isCollapsed ? "已折叠" : "已展开")
    }
}

/// 原生分组 `List` 中的单条会话行（一元顶层 `Button`，支持行级虚拟化与原生按压反馈）。
struct WorkspaceSessionRow: View {
    let item: WorkspaceSessionItem
    let isScratchpadGroup: Bool
    let showHostTag: Bool
    let hasDraft: Bool
    let onSelect: (SessionKey) -> Void

    var body: some View {
        Button {
            onSelect(item.key)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: PipiSpacing.small) {
                    sessionStateIndicator(item.summary.state)

                    Text(rowTitle)
                        .font(PipiTypography.secondary.weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)
                        .lineLimit(1)

                    rowBadges

                    Spacer()

                    Text(HomeFormatters.shortTime(timestampMs: item.summary.updatedAt))
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                }

                if let subtitle = subtitleSnippet {
                    HStack(spacing: PipiSpacing.small) {
                        if showHostTag, isScratchpadGroup {
                            WorkspaceHostTag(name: item.hostName)
                        }

                        Text(subtitle)
                            .font(PipiTypography.caption)
                            .foregroundStyle(PipiColor.textSecondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .transaction { $0.animation = nil }
                    }
                    .padding(.leading, 16)
                } else if showHostTag, isScratchpadGroup {
                    HStack(spacing: PipiSpacing.small) {
                        WorkspaceHostTag(name: item.hostName)
                    }
                    .padding(.leading, 16)
                }
            }
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .foregroundStyle(PipiColor.textPrimary)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 16 }
    }

    @ViewBuilder
    private var rowBadges: some View {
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
        if hasDraft {
            badge("草稿")
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(PipiColor.textSecondary)
            .lineLimit(1)
    }

    private var rowTitle: String {
        item.displayTitle(isScratchpadGroup: isScratchpadGroup)
    }

    private var subtitleSnippet: String? {
        if let snippet = item.lastSnippet, !snippet.isEmpty {
            return snippet
        }
        if item.summary.latestSeq == 0 {
            return "暂无消息"
        }
        return nil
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

/// 轻量主机名徽标（仅多机模式显示）。
struct WorkspaceHostTag: View {
    let name: String

    var body: some View {
        Text(name)
            .font(.caption2.monospaced())
            .foregroundStyle(PipiColor.textSecondary)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(PipiColor.bgGroupedCanvas, in: .rect(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
            )
    }
}
