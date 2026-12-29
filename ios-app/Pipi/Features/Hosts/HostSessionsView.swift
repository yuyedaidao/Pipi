import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 单机专属会话页（从 `HostsManageView` 点击任意主机进入）。
///
/// 复用 `WorkspaceSessionFeedView` 展示当前主机的待处理事项与按项目分组的全部会话（活跃 + 历史）；
/// 右上角原生 `info.circle` 按钮弹出 `HostConnectionDetailsSheet` 查看主机连接与诊断信息。
struct HostSessionsView: View {
    @Environment(AppStore.self) private var appStore
    @Environment(\.dismiss) private var dismiss

    let hostId: String
    let onNavigate: (AppRoute) -> Void

    @State private var showHostDetails = false
    @State private var showCreateSheet = false

    var body: some View {
        WorkspaceSessionFeedView(
            pendingActions: appStore.pendingActions(for: hostId),
            sessionGroups: appStore.sessionGroups(for: hostId),
            showHostTags: false,
            offlineNotice: offlineNotice,
            showCreateButton: runtime.isOnline,
            hasDraft: { appStore.hasDraft(for: $0) },
            onRefresh: {
                await appStore.refreshHostOnPull(hostId: hostId)
            },
            onSelectReview: { review in
                onNavigate(.planReview(PlanReviewTarget(pendingItem: review)))
            },
            onSelectUIRequest: { uiItem in
                appStore.pendingAutoPresentUIRequestId = uiItem.request.requestId
                onNavigate(.chat(uiItem.sessionKey))
            },
            onSelectSession: { key in
                onNavigate(.chat(key))
            },
            onTapCreate: {
                showCreateSheet = true
            },
            emptyContent: {
                emptyStateCard
            }
        )
        .navigationTitle(host?.hostName ?? appStore.hostName(for: hostId))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("连接详情", systemImage: "info.circle") {
                    showHostDetails = true
                }
            }
        }
        .sheet(isPresented: $showHostDetails) {
            if let host {
                HostConnectionDetailsSheet(host: host, runtime: runtime)
            }
        }
        .sheet(isPresented: $showCreateSheet) {
            CreateSessionSheet(
                lockedHostId: hostId,
                onOpenHosts: {
                    showCreateSheet = false
                    dismiss()
                },
                onCreated: { key in
                    showCreateSheet = false
                    onNavigate(.chat(key))
                }
            )
        }
        .task(id: hostId) {
            await appStore.refreshHostSessions(hostId: hostId)
        }
        .onChange(of: appStore.hosts) { _, updatedHosts in
            if !updatedHosts.contains(where: { $0.hostId == hostId }) {
                dismiss()
            }
        }
    }

    private var host: PairedHostRecord? {
        appStore.hosts.first { $0.hostId == hostId }
    }

    private var runtime: HostRuntimeStatus {
        appStore.runtimeByHostId[hostId] ?? HostRuntimeStatus(lastSeenAt: host?.lastSeenAt)
    }

    private var offlineNotice: String? {
        guard !runtime.isOnline else { return nil }
        return "主机当前离线 · 显示上次同步的会话，下拉可重连"
    }

    private var emptyStateCard: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            HStack(spacing: PipiSpacing.small) {
                Image(systemName: runtime.isOnline ? "bubble.left.and.text.bubble.right" : "desktopcomputer")
                    .foregroundStyle(runtime.isOnline ? PipiColor.accent : PipiColor.textSecondary)
                Text(runtime.isOnline ? "暂无会话" : "\(host?.hostName ?? appStore.hostName(for: hostId)) 已离线")
                    .font(PipiTypography.heading3)
                    .foregroundStyle(PipiColor.textPrimary)
            }
            Text(emptyStateMessage)
                .font(PipiTypography.secondary)
                .foregroundStyle(PipiColor.textSecondary)
                .lineSpacing(4)
        }
        .padding(PipiSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
        )
    }

    private var emptyStateMessage: String {
        if runtime.isOnline {
            return "点右下角的加号开始任务。"
        }
        if let lastSeen = runtime.lastSeenAt ?? host?.lastSeenAt {
            return "上次在线于 \(HomeFormatters.relativeTime(timestampMs: lastSeen))，下拉可重连或点右上角查看详情。"
        }
        return "下拉可尝试重连，或点右上角查看连接详情。"
    }
}

#Preview("主机专属会话页（浅色）") {
    let store = AppStore.preview(withSampleHosts: true)
    NavigationStack {
        HostSessionsView(
            hostId: "9a1f2b3c-1111-4222-8333-444455556666",
            onNavigate: { _ in }
        )
    }
    .environment(store)
}
