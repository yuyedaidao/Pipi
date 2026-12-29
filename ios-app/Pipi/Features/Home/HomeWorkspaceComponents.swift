import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 原生分组 `List` 中的单条待审/待确认行（一元顶层 `Button`，复用系统列表卡片与按压反馈）。
struct PendingActionListRow: View {
    let action: PendingActionItem
    let isMultiHost: Bool
    let onSelectReview: (PendingReviewItem) -> Void
    let onSelectUIRequest: (PendingUIRequestItem) -> Void

    var body: some View {
        Button {
            switch action {
            case let .review(review):
                onSelectReview(review)
            case let .uiRequest(uiItem):
                onSelectUIRequest(uiItem)
            }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                switch action {
                case let .review(review):
                    if review.isStandalone {
                        standaloneReviewContent(review)
                    } else {
                        sessionReviewContent(review)
                    }
                case let .uiRequest(uiItem):
                    uiRequestContent(uiItem)
                }
            }
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .foregroundStyle(PipiColor.textPrimary)
    }

    private func standaloneReviewContent(_ item: PendingReviewItem) -> some View {
        VStack(alignment: .leading, spacing: PipiSpacing.small) {
            HStack(spacing: PipiSpacing.small) {
                PipiStatusDot(color: PipiColor.semanticPending, size: 8)
                Text("独立审批")
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.textPrimary)

                if isMultiHost {
                    Text(item.hostName)
                        .font(PipiTypography.codeBlock)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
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
                .foregroundStyle(PipiColor.textSecondary)
            }
        }
    }

    private func sessionReviewContent(_ item: PendingReviewItem) -> some View {
        HStack(spacing: PipiSpacing.medium) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(PipiColor.semanticPending)
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text("待审阅 · \(item.projectDisplayName)")
                        .font(PipiTypography.caption.weight(.semibold))
                        .foregroundStyle(PipiColor.textSecondary)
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
                .foregroundStyle(PipiColor.textSecondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func uiRequestContent(_ item: PendingUIRequestItem) -> some View {
        HStack(spacing: PipiSpacing.medium) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    PipiStatusDot(color: PipiColor.semanticPending, size: 8)
                    Text("待确认")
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

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(PipiColor.textSecondary)
        }
        .fixedSize(horizontal: false, vertical: true)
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
        .scrollClipDisabled()
        .animation(.easeInOut(duration: 0.2), value: selectedHostId)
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
            .background(isSelected ? PipiColor.textPrimary : PipiColor.bgGroupedSurface, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}
