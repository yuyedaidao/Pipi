import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 首页与主机专属会话页复用的原生分组会话列表视图（基于 `List(.insetGrouped)` 行级虚拟化）。
struct WorkspaceSessionFeedView<Header: View, EmptyContent: View>: View {
    let pendingActions: [PendingActionItem]
    let sessionGroups: [ProjectSessionGroup]
    let showHostTags: Bool
    let offlineNotice: String?
    let showCreateButton: Bool
    let hasHeader: Bool
    let draftKeys: Set<DraftKey>
    let onRefresh: @Sendable () async -> Void
    let onSelectReview: (PendingReviewItem) -> Void
    let onSelectUIRequest: (PendingUIRequestItem) -> Void
    let onSelectSession: (SessionKey) -> Void
    let onTapCreate: () -> Void
    @ViewBuilder let header: () -> Header
    @ViewBuilder let emptyContent: () -> EmptyContent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var collapsedGroupIds: Set<String> = []
    @State private var hasAppeared = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            feedList

            if showCreateButton {
                newTaskFloatingButton
                    .padding(.trailing, PipiSpacing.large)
                    .padding(.bottom, PipiSpacing.large)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .animation(hasAppeared ? listAnimation : nil, value: showCreateButton)
    }

    private var feedList: some View {
        List {
            if !pendingActions.isEmpty {
                pendingActionsSection
            }

            if hasHeader || (offlineNotice != nil && !sessionGroups.isEmpty) {
                filterAndStatusSection
            }

            if sessionGroups.isEmpty {
                Section {
                    emptyContent()
                }
            } else {
                sessionGroupSections
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .contentMargins(.bottom, showCreateButton ? 76 : 0, for: .scrollContent)
        .refreshable(action: onRefresh)
        .animation(hasAppeared ? listAnimation : nil, value: animationKey)
        .task {
            if !hasAppeared {
                hasAppeared = true
            }
        }
    }

    private var pendingActionsSection: some View {
        Section {
            ForEach(pendingActions) { action in
                PendingActionListRow(
                    action: action,
                    isMultiHost: showHostTags,
                    onSelectReview: onSelectReview,
                    onSelectUIRequest: onSelectUIRequest
                )
            }
        } header: {
            Text("待处理 · \(pendingActions.count)")
                .font(PipiTypography.caption.weight(.semibold))
                .foregroundStyle(PipiColor.textSecondary)
                .textCase(nil)
        }
    }

    private var filterAndStatusSection: some View {
        Section {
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
                .padding(.vertical, 2)
            }
        } header: {
            if hasHeader {
                header()
                    .textCase(nil)
            }
        }
    }

    private var sessionGroupSections: some View {
        ForEach(sessionGroups) { group in
            let isCollapsed = collapsedGroupIds.contains(group.id)
            Section {
                if !isCollapsed {
                    ForEach(group.sessions) { item in
                        WorkspaceSessionRow(
                            item: item,
                            isScratchpadGroup: group.isScratchpad,
                            showHostTag: showHostTags,
                            hasDraft: draftKeys.contains(
                                DraftKey(hostId: item.hostId, sessionId: item.summary.sessionId)
                            ),
                            onSelect: onSelectSession
                        )
                    }
                }
            } header: {
                ProjectSessionSectionHeader(
                    group: group,
                    isCollapsed: isCollapsed,
                    showHostTag: showHostTags,
                    onToggle: {
                        toggleGroupCollapsed(group.id)
                    }
                )
                .textCase(nil)
            }
        }
    }

    private var listAnimation: Animation {
        PipiMotion.standard(reduceMotion: reduceMotion)
    }

    /// 仅对结构、排序、状态、待处理栏、离线提示与折叠态变更驱动列表动画，避免高频流式摘要文本引发文字闪动。
    private var animationKey: FeedAnimationKey {
        FeedAnimationKey(
            pendingActionIds: pendingActions.map(\.id),
            groupOrder: sessionGroups.map { group in
                FeedAnimationKey.GroupFingerprint(
                    id: group.id,
                    sessionFingerprints: group.sessions.map { item in
                        FeedAnimationKey.SessionFingerprint(
                            id: item.id,
                            state: item.summary.state,
                            hasPendingReview: item.hasPendingReview,
                            hasPendingUIRequest: item.hasPendingUIRequest,
                            hasDraft: draftKeys.contains(
                                DraftKey(hostId: item.hostId, sessionId: item.summary.sessionId)
                            )
                        )
                    }
                )
            },
            offlineNotice: sessionGroups.isEmpty ? nil : offlineNotice,
            collapsedGroupIds: collapsedGroupIds,
            isEmpty: sessionGroups.isEmpty
        )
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

private struct FeedAnimationKey: Equatable {
    struct GroupFingerprint: Equatable {
        let id: String
        let sessionFingerprints: [SessionFingerprint]
    }

    struct SessionFingerprint: Equatable {
        let id: String
        let state: SessionState
        let hasPendingReview: Bool
        let hasPendingUIRequest: Bool
        let hasDraft: Bool
    }

    let pendingActionIds: [String]
    let groupOrder: [GroupFingerprint]
    let offlineNotice: String?
    let collapsedGroupIds: Set<String>
    let isEmpty: Bool
}

extension WorkspaceSessionFeedView where Header == EmptyView {
    init(
        pendingActions: [PendingActionItem],
        sessionGroups: [ProjectSessionGroup],
        showHostTags: Bool,
        offlineNotice: String? = nil,
        showCreateButton: Bool,
        draftKeys: Set<DraftKey>,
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
            hasHeader: false,
            draftKeys: draftKeys,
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
