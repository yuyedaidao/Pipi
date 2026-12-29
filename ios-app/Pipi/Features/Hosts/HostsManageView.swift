import PipiNetwork
import PipiProtocol
import PipiStorage
import SwiftUI

/// 独立二级页：主机管理与配对（`docs/ios-design.md §2.6`）。
///
/// 专注设备运维，不混放全局应用设置：展示中继 E2EE 通道状态、每台宿主机的在线/离线状态与上次在线时间、
/// 持久化 `epoch` 详情、下拉刷新重连探测、左滑重命名/解绑及扫码配对入口。
struct HostsManageView: View {
    @Environment(AppStore.self) private var appStore

    let onScan: () -> Void
    @State private var hostPendingRename: PairedHostRecord?
    @State private var renameDraft = ""
    @State private var hostPendingDelete: PairedHostRecord?

    var body: some View {
        List {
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
                        NavigationLink(value: AppRoute.hostSessions(host.hostId)) {
                            HostRowView(
                                host: host,
                                runtime: appStore.runtimeByHostId[host.hostId] ?? HostRuntimeStatus()
                            )
                        }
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
            }
        }
        .refreshable {
            await appStore.refreshHostsOnPull()
        }
        .animation(.default, value: appStore.runtimeByHostId)
        .animation(.default, value: appStore.hosts)
        .navigationTitle("主机管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("配对新主机", systemImage: "plus") {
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

    private var emptyHostsRow: some View {
        ContentUnavailableView {
            Label("尚未配对主机", systemImage: "desktopcomputer.trianglebadge.exclamationmark")
        } description: {
            Text("在电脑终端运行 pipid pair，然后扫码配对。")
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

/// 单个宿主机状态行组件（整行可点击进入 `HostSessionsView`）。
struct HostRowView: View {
    let host: PairedHostRecord
    let runtime: HostRuntimeStatus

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
            }

            if !runtime.isOnline, let lastSeen = runtime.lastSeenAt ?? host.lastSeenAt {
                Text("上次在线 \(formatRelativeTime(timestampMs: lastSeen))")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
            }

            if runtime.lastRejectedFrameCode != nil {
                Label("部分消息未通过验证，请检查连接。", systemImage: "lock.trianglebadge.exclamationmark")
                    .font(PipiTypography.caption)
            } else if !runtime.isOnline, runtime.lastErrorMessage?.isEmpty == false {
                Text("请检查电脑连接后下拉刷新。")
                    .font(PipiTypography.caption)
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
