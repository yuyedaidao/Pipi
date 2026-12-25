import PipiNetwork
import PipiProtocol
import PipiStorage
import SwiftUI

/// 独立二级页：主机管理与配对（`docs/ios-design.md §2.6`）。
///
/// 专注设备运维，不混放全局应用设置：展示中继 E2EE 通道状态、每台宿主机的在线/离线诊断与上次在线时间、
/// 持久化 `epoch` 状态、手动重连探测、左滑重命名/解绑及扫码配对入口。
struct HostsManageView: View {
    @Environment(AppStore.self) private var appStore
    @Environment(\.dismiss) private var dismiss

    let onScan: () -> Void
    @State private var hostPendingRename: PairedHostRecord?
    @State private var renameDraft = ""
    @State private var hostPendingDelete: PairedHostRecord?

    var body: some View {
        List {
            Section {
                relayBannerRow
            }

            Section {
                if appStore.hosts.isEmpty {
                    emptyHostsRow
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                    Button {
                        onScan()
                    } label: {
                        HStack(spacing: PipiSpacing.small) {
                            Image(systemName: "qrcode.viewfinder")
                            Text("扫码配对")
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                } else {
                    ForEach(appStore.hosts) { host in
                        HostRowView(
                            host: host,
                            runtime: appStore.runtimeByHostId[host.hostId] ?? HostRuntimeStatus(),
                            showSessionsAction: appStore.isMultiHost,
                            onViewSessions: {
                                appStore.selectedHostFilterId = host.hostId
                                dismiss()
                            },
                            onReconnect: {
                                Task { await appStore.reconnectHost(hostId: host.hostId) }
                            }
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                hostPendingDelete = host
                            } label: {
                                Label("解绑", systemImage: "trash")
                            }

                            Button {
                                renameDraft = host.hostName
                                hostPendingRename = host
                            } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            .tint(PipiColor.accent)
                        }
                    }
                }
            } header: {
                Text("已配对主机（\(appStore.hosts.count)）")
            } footer: {
                Text("左滑任意主机可重命名或解绑。解绑后将立即清除本机 Keychain 密钥与持久化 epoch。")
            }
        }
        .navigationTitle("主机管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("扫码配对新主机", systemImage: "qrcode.viewfinder") {
                    onScan()
                }
            }
        }
        .alert("重命名主机", isPresented: renameAlertBinding) {
            TextField("主机名称", text: $renameDraft)
            Button("取消", role: .cancel) {
                hostPendingRename = nil
            }
            Button("保存") {
                if let target = hostPendingRename {
                    let updatedName = renameDraft
                    hostPendingRename = nil
                    Task { await appStore.renameHost(hostId: target.hostId, newName: updatedName) }
                }
            }
        }
        .confirmationDialog(
            "确定解绑主机？",
            isPresented: deleteDialogBinding,
            titleVisibility: .visible
        ) {
            Button("解绑并删除本地密钥", role: .destructive) {
                if let target = hostPendingDelete {
                    hostPendingDelete = nil
                    Task { await appStore.deleteHost(hostId: target.hostId) }
                }
            }
            Button("取消", role: .cancel) {
                hostPendingDelete = nil
            }
        } message: {
            Text("解绑只清除这台手机上的数据，不会吊销授权。请在电脑执行 pipid devices revoke <deviceId> 吊销旧设备；如需重连，请重新配对。")
        }
    }

    private var relayBannerRow: some View {
        HStack(spacing: PipiSpacing.medium) {
            Image(systemName: "lock.shield")
                .font(.title3)
                .foregroundStyle(PipiColor.semanticSuccess)
            VStack(alignment: .leading, spacing: 2) {
                Text("443 WSS · 零明文盲转")
                    .font(PipiTypography.secondary.weight(.semibold))
                    .foregroundStyle(PipiColor.textPrimary)
                Text("X25519 + HKDF-SHA256 + AES-256-GCM · 持久化 epoch 防重放")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
            }
        }
        .padding(.vertical, PipiSpacing.xSmall)
    }

    private var emptyHostsRow: some View {
        ContentUnavailableView {
            Label("暂未配对任何开发机", systemImage: "desktopcomputer.trianglebadge.exclamationmark")
        } description: {
            Text("在电脑终端运行 pipid pair 后，点击下方按钮扫码完成端到端加密配对。")
        }
        .padding(.vertical, PipiSpacing.small)
    }

    private var renameAlertBinding: Binding<Bool> {
        Binding(
            get: { hostPendingRename != nil },
            set: {
                if !$0 {
                    hostPendingRename = nil
                }
            }
        )
    }

    private var deleteDialogBinding: Binding<Bool> {
        Binding(
            get: { hostPendingDelete != nil },
            set: {
                if !$0 {
                    hostPendingDelete = nil
                }
            }
        )
    }
}

/// 单个宿主机诊断与状态行组件。
struct HostRowView: View {
    let host: PairedHostRecord
    let runtime: HostRuntimeStatus
    var showSessionsAction = false
    var onViewSessions: (() -> Void)?
    let onReconnect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.small) {
            HStack(spacing: PipiSpacing.medium) {
                Image(systemName: host.hostOS == .darwin ? "laptopcomputer" : "server.rack")
                    .font(.title3)
                    .foregroundStyle(PipiColor.textPrimary)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(host.hostName)
                            .font(PipiTypography.heading3)
                            .foregroundStyle(PipiColor.textPrimary)
                        PipiStatusDot(color: indicatorColor, size: 8)
                    }
                    Text(runtime.statusLabel)
                        .font(PipiTypography.caption)
                        .foregroundStyle(indicatorColor)
                }

                Spacer()

                if runtime.isOnline, showSessionsAction, let onViewSessions {
                    Button("看会话", action: onViewSessions)
                        .font(PipiTypography.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .tint(PipiColor.accent)
                } else if !runtime.isOnline {
                    Button("重试", action: onReconnect)
                        .font(PipiTypography.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .tint(PipiColor.accent)
                }
            }

            HStack(spacing: PipiSpacing.medium) {
                Label("epoch \(runtime.sendEpoch)/\(runtime.recvEpoch)", systemImage: "key.horizontal")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)

                if let lastSeen = runtime.lastSeenAt ?? host.lastSeenAt {
                    Text("上次在线 \(formatRelativeTime(timestampMs: lastSeen))")
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                }
            }

            if let code = runtime.lastRejectedFrameCode {
                Label("已拒绝 \(runtime.rejectedFrameCount) 帧 · \(code.rawValue)", systemImage: "lock.trianglebadge.exclamationmark")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.semanticPending)
            }

            if let errorMessage = runtime.lastErrorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.semanticPending)
            }
        }
        .padding(.vertical, PipiSpacing.xSmall)
    }

    private var indicatorColor: Color {
        switch runtime.connectionState {
        case .connected:
            return PipiColor.semanticSuccess
        case .connecting, .reconnecting:
            return PipiColor.accent
        case .hostOffline:
            return PipiColor.semanticPending
        case .unauthorized:
            return PipiColor.semanticDanger
        case .disconnected:
            return PipiColor.textSecondary
        }
    }

    private func formatRelativeTime(timestampMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(timestampMs) / 1000.0)
        return date.formatted(.relative(presentation: .named))
    }
}

#Preview("主机管理 - 多机（浅色）") {
    NavigationStack {
        HostsManageView(onScan: {})
    }
    .environment(AppStore.preview(withSampleHosts: true))
}
