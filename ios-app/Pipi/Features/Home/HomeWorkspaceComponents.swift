import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 按需浮现的紧凑离线诊断轻条（在线时零占位，`docs/ios-design.md §2.6`）。
struct OfflineBanner: View {
    let offlineHosts: [PairedHostRecord]
    let runtimeByHostId: [String: HostRuntimeStatus]
    let draftCountForHost: (String) -> Int
    let onOpenHosts: () -> Void

    var body: some View {
        Button(action: onOpenHosts) {
            HStack(spacing: PipiSpacing.small) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PipiColor.semanticDanger)

                Text(bannerSummary)
                    .font(PipiTypography.caption.weight(.medium))
                    .foregroundStyle(PipiColor.semanticDanger)
                    .lineLimit(1)

                Spacer()

                Text("诊断 ›")
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.semanticDanger)
            }
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.vertical, PipiSpacing.small + 2)
            .background(
                PipiColor.semanticDanger.opacity(0.11),
                in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                    .strokeBorder(PipiColor.semanticDanger.opacity(0.24), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    private var bannerSummary: String {
        guard let first = offlineHosts.first else { return "有主机离线" }
        let lastSeenMs = runtimeByHostId[first.hostId]?.lastSeenAt ?? first.lastSeenAt
        let lastSeenText = lastSeenMs.map(HomeFormatters.relativeTime) ?? "离线"
        let drafts = offlineHosts.reduce(0) { $0 + draftCountForHost($1.hostId) }
        var parts = ["\(first.hostName) 已离线（\(lastSeenText)）"]
        if offlineHosts.count > 1 {
            parts = ["\(first.hostName) 等 \(offlineHosts.count) 台主机离线"]
        }
        if drafts > 0 {
            parts.append("\(drafts) 条草稿")
        }
        return parts.joined(separator: " · ")
    }
}

/// 置顶跨主机聚合「待审批与交互快捷栏」（始终跨主机聚合，不受会话筛选芯片影响）。
struct PendingReviewsBar: View {
    let actions: [PendingActionItem]
    let isMultiHost: Bool
    let onSelectReview: (PendingReviewItem) -> Void
    let onSelectUIRequest: (PendingUIRequestItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.small) {
            HStack {
                Text("待审批与交互 · \(actions.count)")
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.semanticPending)
                Spacer()
                Text(isMultiHost ? "跨主机聚合" : "毫秒直达")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .padding(.horizontal, PipiSpacing.xSmall)

            VStack(spacing: PipiSpacing.small) {
                ForEach(actions) { action in
                    switch action {
                    case let .review(review):
                        reviewRow(review)
                    case let .uiRequest(uiItem):
                        uiRequestRow(uiItem)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func reviewRow(_ item: PendingReviewItem) -> some View {
        if item.isStandalone {
            standaloneReviewCard(item)
        } else {
            sessionReviewCard(item)
        }
    }

    private func standaloneReviewCard(_ item: PendingReviewItem) -> some View {
        Button {
            onSelectReview(item)
        } label: {
            VStack(alignment: .leading, spacing: PipiSpacing.small) {
                HStack(spacing: PipiSpacing.small) {
                    Text("独立审批")
                        .font(PipiTypography.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, PipiSpacing.small)
                        .padding(.vertical, 3)
                        .background(
                            PipiColor.semanticPending,
                            in: .rect(cornerRadius: PipiRadius.badge, style: .continuous)
                        )

                    if isMultiHost {
                        Text(item.hostName)
                            .font(PipiTypography.codeBlock)
                            .foregroundStyle(PipiColor.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(item.review.mode.rawValue.uppercased())
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                }

                Text(item.review.title.isEmpty ? item.projectDisplayName : item.review.title)
                    .font(PipiTypography.secondary.weight(.semibold))
                    .foregroundStyle(PipiColor.textPrimary)
                    .multilineTextAlignment(.leading)

                HStack {
                    Text(item.projectDisplayName)
                        .font(PipiTypography.codeBlock)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineLimit(1)
                    Spacer()
                    HStack(spacing: 2) {
                        Text("查看")
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                    }
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.semanticPending)
                }
            }
            .padding(PipiSpacing.medium + 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                PipiColor.semanticPending.opacity(0.12),
                in: .rect(cornerRadius: PipiRadius.card, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                    .strokeBorder(PipiColor.semanticPending.opacity(0.28), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
    }

    private func sessionReviewCard(_ item: PendingReviewItem) -> some View {
        Button {
            onSelectReview(item)
        } label: {
            HStack(spacing: PipiSpacing.medium) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(PipiColor.semanticPending)
                    .frame(width: 3)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text("Plan 待审批 · \(item.projectDisplayName)")
                            .font(PipiTypography.caption.weight(.semibold))
                            .foregroundStyle(PipiColor.semanticPending)
                            .lineLimit(1)
                        if isMultiHost {
                            Text("· \(item.hostName)")
                                .font(PipiTypography.codeBlock)
                                .foregroundStyle(PipiColor.textSecondary)
                                .lineLimit(1)
                        }
                    }

                    Text(item.review.title.isEmpty ? item.projectDisplayName : item.review.title)
                        .font(PipiTypography.secondary.weight(.medium))
                        .foregroundStyle(PipiColor.textPrimary)
                        .lineLimit(1)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.semanticPending)
            }
            .padding(PipiSpacing.medium)
            .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                    .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    private func uiRequestRow(_ item: PendingUIRequestItem) -> some View {
        Button {
            onSelectUIRequest(item)
        } label: {
            HStack(spacing: PipiSpacing.medium) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text("阻塞确认弹窗")
                            .font(PipiTypography.caption.weight(.semibold))
                            .foregroundStyle(PipiColor.accent)
                        if isMultiHost {
                            Text("· \(item.hostName)")
                                .font(PipiTypography.codeBlock)
                                .foregroundStyle(PipiColor.textSecondary)
                                .lineLimit(1)
                        }
                    }

                    Text(item.request.title.isEmpty ? item.request.message : item.request.title)
                        .font(PipiTypography.secondary.weight(.medium))
                        .foregroundStyle(PipiColor.textPrimary)
                        .lineLimit(1)
                }

                Spacer()

                Text("处理")
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.accent)
                    .padding(.horizontal, PipiSpacing.medium)
                    .padding(.vertical, 5)
                    .background(PipiColor.accent.opacity(0.14), in: Capsule())
            }
            .padding(PipiSpacing.medium)
            .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                    .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }
}

/// 多机主机筛选芯片条（仅当配对 >= 2 台主机时展示，仅筛选下方会话列表）。
struct HostFilterChips: View {
    let hosts: [PairedHostRecord]
    let runtimeByHostId: [String: HostRuntimeStatus]
    let selectedHostId: String?
    let totalCount: Int
    let countForHost: (String) -> Int
    let onSelect: (String?) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: PipiSpacing.small) {
                chipButton(
                    title: "全部 (\(totalCount))",
                    dotColor: nil,
                    isSelected: selectedHostId == nil
                ) {
                    onSelect(nil)
                }

                ForEach(hosts) { host in
                    let isOnline = runtimeByHostId[host.hostId]?.isOnline == true
                    chipButton(
                        title: "\(host.hostName) (\(countForHost(host.hostId)))",
                        dotColor: isOnline ? PipiColor.semanticSuccess : PipiColor.textSecondary,
                        isSelected: selectedHostId == host.hostId
                    ) {
                        onSelect(host.hostId)
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func chipButton(
        title: String,
        dotColor: Color?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let dotColor {
                    PipiStatusDot(color: dotColor, size: 6)
                }
                Text(title)
                    .font(PipiTypography.caption.weight(.medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.vertical, 6)
            .foregroundStyle(isSelected ? PipiColor.bgCanvas : PipiColor.textSecondary)
            .background(isSelected ? PipiColor.textPrimary : PipiColor.bgSurface, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// 活跃会话卡片（纯净语义底色，单机隐藏主机副标签、多机展示主机标签）。
struct SessionRowCard: View {
    let item: WorkspaceSessionItem
    let showHostTag: Bool
    let hasDraft: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: PipiSpacing.small) {
                HStack(spacing: PipiSpacing.small) {
                    PipiStatusDot(color: stateColor, size: 8)

                    Text(item.summary.projectName)
                        .font(PipiTypography.secondary.weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)
                        .lineLimit(1)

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
                    if hasDraft {
                        badge("草稿", color: PipiColor.semanticPending)
                    }

                    Spacer()

                    Text(HomeFormatters.shortTime(timestampMs: item.summary.updatedAt))
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                }

                Text(snippetText)
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: PipiSpacing.small) {
                    if showHostTag {
                        Text(item.hostName)
                            .font(PipiTypography.codeBlock)
                            .foregroundStyle(PipiColor.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                PipiColor.bgCanvas,
                                in: .rect(cornerRadius: 6, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
                            )
                    }

                    Text(HomeFormatters.compactPath(item.summary.cwd))
                        .font(PipiTypography.codeBlock)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(PipiSpacing.medium + 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                    .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    private var stateColor: Color {
        switch item.summary.state {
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

    private var snippetText: String {
        if let snippet = item.lastSnippet, !snippet.isEmpty {
            return snippet
        }
        if !item.summary.title.isEmpty {
            return item.summary.title
        }
        return "会话已就绪，点击进入流式对话。"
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
}
