import PipiRuntime
import SwiftUI

/// 首页与主机专属会话页复用的核心项目分组会话流视图。
struct WorkspaceSessionFeedView<Header: View, EmptyContent: View>: View {
    let pendingActions: [PendingActionItem]
    let sessionGroups: [ProjectSessionGroup]
    let showHostTags: Bool
    let offlineNotice: String?
    let showCreateButton: Bool
    let hasDraft: (SessionKey) -> Bool
    let onRefresh: @Sendable () async -> Void
    let onSelectReview: (PendingReviewItem) -> Void
    let onSelectUIRequest: (PendingUIRequestItem) -> Void
    let onSelectSession: (SessionKey) -> Void
    let onTapCreate: () -> Void
    @ViewBuilder let header: () -> Header
    @ViewBuilder let emptyContent: () -> EmptyContent

    @State private var collapsedGroupIds: Set<String> = []

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ScrollView {
                VStack(alignment: .leading, spacing: PipiSpacing.large) {
                    if !pendingActions.isEmpty {
                        PendingReviewsBar(
                            actions: pendingActions,
                            isMultiHost: showHostTags,
                            onSelectReview: onSelectReview,
                            onSelectUIRequest: onSelectUIRequest
                        )
                    }

                    VStack(alignment: .leading, spacing: PipiSpacing.medium) {
                        header()

                        if let offlineNotice, !sessionGroups.isEmpty {
                            HStack(spacing: PipiSpacing.small) {
                                Image(systemName: "wifi.slash")
                                    .font(.caption)
                                    .foregroundStyle(PipiColor.textSecondary)
                                Text(offlineNotice)
                                    .font(PipiTypography.caption)
                                    .foregroundStyle(PipiColor.textSecondary)
                                    .lineLimit(2)
                            }
                            .padding(.horizontal, PipiSpacing.medium)
                            .padding(.vertical, PipiSpacing.small)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                PipiColor.bgSurface,
                                in: .rect(cornerRadius: 10, style: .continuous)
                            )
                        }

                        if sessionGroups.isEmpty {
                            emptyContent()
                        } else {
                            LazyVStack(spacing: PipiSpacing.large) {
                                ForEach(sessionGroups) { group in
                                    ProjectSessionGroupCard(
                                        group: group,
                                        isCollapsed: collapsedGroupIds.contains(group.id),
                                        showHostTag: showHostTags,
                                        hasDraft: hasDraft,
                                        onToggleCollapse: {
                                            toggleGroupCollapsed(group.id)
                                        },
                                        onSelectSession: onSelectSession
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, PipiSpacing.large)
                .padding(.top, PipiSpacing.small)
                .padding(.bottom, showCreateButton ? 92 : PipiSpacing.xLarge)
                .frame(maxWidth: PipiSpacing.maxReadableWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .refreshable(action: onRefresh)

            if showCreateButton {
                newTaskFloatingButton
                    .padding(.trailing, PipiSpacing.large)
                    .padding(.bottom, PipiSpacing.large)
            }
        }
    }

    private func toggleGroupCollapsed(_ id: String) {
        if collapsedGroupIds.contains(id) {
            collapsedGroupIds.remove(id)
        } else {
            collapsedGroupIds.insert(id)
        }
    }

    private var newTaskFloatingButton: some View {
        Button(action: onTapCreate) {
            Image(systemName: "plus")
                .font(.title3.weight(.medium))
                .foregroundStyle(PipiColor.textPrimary)
                .frame(width: 45, height: 45)
                .pipiGlass(in: Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("新建任务")
    }
}

extension WorkspaceSessionFeedView where Header == EmptyView {
    init(
        pendingActions: [PendingActionItem],
        sessionGroups: [ProjectSessionGroup],
        showHostTags: Bool,
        offlineNotice: String? = nil,
        showCreateButton: Bool,
        hasDraft: @escaping (SessionKey) -> Bool,
        onRefresh: @escaping @Sendable () async -> Void,
        onSelectReview: @escaping (PendingReviewItem) -> Void,
        onSelectUIRequest: @escaping (PendingUIRequestItem) -> Void,
        onSelectSession: @escaping (SessionKey) -> Void,
        onTapCreate: @escaping () -> Void,
        @ViewBuilder emptyContent: @escaping () -> EmptyContent
    ) {
        self.init(
            pendingActions: pendingActions,
            sessionGroups: sessionGroups,
            showHostTags: showHostTags,
            offlineNotice: offlineNotice,
            showCreateButton: showCreateButton,
            hasDraft: hasDraft,
            onRefresh: onRefresh,
            onSelectReview: onSelectReview,
            onSelectUIRequest: onSelectUIRequest,
            onSelectSession: onSelectSession,
            onTapCreate: onTapCreate,
            header: { EmptyView() },
            emptyContent: emptyContent
        )
    }
}
