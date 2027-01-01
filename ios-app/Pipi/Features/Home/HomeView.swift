import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 工作台首页（2 层扁平架构顶层页，`docs/ios-design.md §2.6`）。
struct HomeView: View {
    @Environment(AppStore.self) private var appStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isShowingScanner = false
    @State private var scannerIsPresented = false
    @State private var scannedPairing: PairingRequest?
    @State private var showCreateSheet = false

    var body: some View {
        @Bindable var bindableStore = appStore
        NavigationStack(path: $bindableStore.navigationRoutes) {
            Group {
                if !appStore.isBootstrapped {
                    PipiColor.bgGroupedCanvas
                        .ignoresSafeArea()
                } else if appStore.hosts.isEmpty {
                    EmptyOnboardingView {
                        showScanner()
                    }
                } else {
                    workspaceContent
                }
            }
            .animation(
                appStore.isBootstrapped ? PipiMotion.standard(reduceMotion: reduceMotion) : nil,
                value: appStore.hosts.isEmpty
            )
            .navigationTitle("Pipi")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        appStore.navigationRoutes.append(AppRoute.hosts)
                    } label: {
                        Image(systemName: "desktopcomputer")
                            .overlay(alignment: .topTrailing) {
                                PipiStatusDot(color: hostsIndicatorColor, size: 6)
                                    .offset(x: 2, y: -1)
                            }
                    }
                    .accessibilityLabel("主机管理")

                    Button("设置", systemImage: "gearshape") {
                        appStore.navigationRoutes.append(AppRoute.settings)
                    }
                }
            }
            .navigationDestination(for: AppRoute.self) { route in
                switch route {
                case .hosts:
                    HostsManageView(onScan: showScanner)
                case let .hostSessions(hostId):
                    HostSessionsView(
                        hostId: hostId,
                        onNavigate: { nextRoute in
                            appStore.navigationRoutes.append(nextRoute)
                        }
                    )
                case .settings:
                    SettingsView()
                case let .chat(sessionKey):
                    ChatView(sessionKey: sessionKey) { newKey in
                        if !appStore.navigationRoutes.isEmpty {
                            appStore.navigationRoutes.removeLast()
                        }
                        appStore.navigationRoutes.append(AppRoute.chat(newKey))
                    }
                case let .planReview(target):
                    PlanReviewView(target: target)
                case let .diffReview(route):
                    DiffReviewView(route: route)
                }
            }
        }
        .onChange(of: appStore.isBootstrapped) { _, ready in
            if ready {
                appStore.deepLinkRouter.consumeIfReady(appStore: appStore, navigationRoutes: &appStore.navigationRoutes)
            }
        }
        .onChange(of: appStore.deepLinkRouter.pendingLink) { _, _ in
            appStore.deepLinkRouter.consumeIfReady(appStore: appStore, navigationRoutes: &appStore.navigationRoutes)
        }
        .sheet(
            isPresented: $isShowingScanner,
            onDismiss: {
                if let scannedPairing { appStore.pendingPairing = scannedPairing }
                scannedPairing = nil
                scannerIsPresented = false
            },
            content: {
                QRScannerView { request in
                    scannedPairing = request
                    isShowingScanner = false
                }
            }
        )
        .sheet(item: pendingPairBinding) { request in
            PairConfirmSheet(request: request) {
                appStore.pendingPairing = nil
            }
        }
        .sheet(isPresented: $showCreateSheet) {
            CreateSessionSheet(
                onOpenHosts: {
                    showCreateSheet = false
                    appStore.navigationRoutes.append(AppRoute.hosts)
                },
                onCreated: { key in
                    showCreateSheet = false
                    appStore.navigationRoutes.append(AppRoute.chat(key))
                }
            )
        }
        .alert(
            "目标主机当前离线",
            isPresented: deepLinkOfflineBinding,
            presenting: appStore.deepLinkRouter.offlinePrompt
        ) { _ in
            Button("重试连接") {
                appStore.deepLinkRouter.retryOfflinePrompt(appStore: appStore, navigationRoutes: &appStore.navigationRoutes)
            }
            Button("前往主机管理") {
                appStore.deepLinkRouter.offlinePrompt = nil
                appStore.navigationRoutes.append(AppRoute.hosts)
            }
            Button("取消", role: .cancel) {
                appStore.deepLinkRouter.offlinePrompt = nil
            }
        } message: { prompt in
            if let lastSeenAt = prompt.lastSeenAt {
                Text(
                    "\(prompt.hostName) 上次在线于 \(HomeFormatters.relativeTime(timestampMs: lastSeenAt))，请检查电脑连接后重试。"
                )
            } else {
                Text("\(prompt.hostName) 当前离线，请检查电脑连接后重试。")
            }
        }
        .alert("提示", isPresented: alertPresentedBinding) {
            Button("知道了", role: .cancel) {
                appStore.lastAlertMessage = nil
            }
        } message: {
            Text(appStore.lastAlertMessage ?? "")
        }
    }

    private var workspaceContent: some View {
        WorkspaceSessionFeedView(
            pendingActions: appStore.pendingActions,
            sessionGroups: appStore.visibleSessionGroups,
            showHostTags: appStore.isMultiHost,
            offlineNotice: homeOfflineNotice,
            showCreateButton: true,
            hasHeader: appStore.isMultiHost,
            draftKeys: appStore.draftSummary.activeKeys,
            onRefresh: {
                await appStore.refreshHostsOnPull()
            },
            onSelectReview: { review in
                appStore.navigationRoutes.append(AppRoute.planReview(PlanReviewTarget(pendingItem: review)))
            },
            onSelectUIRequest: { uiItem in
                appStore.pendingAutoPresentUIRequestId = uiItem.request.requestId
                appStore.navigationRoutes.append(AppRoute.chat(uiItem.sessionKey))
            },
            onSelectSession: { key in
                appStore.navigationRoutes.append(AppRoute.chat(key))
            },
            onTapCreate: {
                showCreateSheet = true
            },
            header: {
                if appStore.isMultiHost {
                    HostFilterChips(
                        hosts: appStore.hosts,
                        runtimeByHostId: appStore.runtimeByHostId,
                        selectedHostId: appStore.selectedHostFilterId,
                        totalCount: appStore.totalActiveSessionCount,
                        countForHost: { appStore.activeSessionCount(for: $0) },
                        onSelect: { appStore.selectedHostFilterId = $0 }
                    )
                }
            },
            emptyContent: {
                emptySessionsRow
            }
        )
    }

    private var homeOfflineNotice: String? {
        if let offlineHost = selectedOfflineHost {
            return "\(offlineHost.hostName) 当前离线 · 显示上次同步的会话"
        }
        if appStore.onlineHostCount == 0, !appStore.hasConnectingHosts, !appStore.hosts.isEmpty {
            return "当前无在线主机 · 显示上次同步的会话"
        }
        return nil
    }

    private var emptySessionsRow: some View {
        ContentUnavailableView {
            Label(emptyStateTitle, systemImage: emptyStateIconName)
        } description: {
            Text(emptyStateMessage)
        } actions: {
            if isShowingOfflineEmptyState {
                Button("查看主机") {
                    appStore.navigationRoutes.append(AppRoute.hosts)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.vertical, PipiSpacing.small)
    }

    private var selectedOfflineHost: PairedHostRecord? {
        guard appStore.isMultiHost,
              let filterId = appStore.selectedHostFilterId,
              let host = appStore.hosts.first(where: { $0.hostId == filterId }),
              let runtime = appStore.runtimeByHostId[filterId],
              runtime.isConfirmedOffline else {
            return nil
        }
        return host
    }

    private var selectedConnectingHost: PairedHostRecord? {
        guard appStore.isMultiHost,
              let filterId = appStore.selectedHostFilterId,
              let host = appStore.hosts.first(where: { $0.hostId == filterId }),
              appStore.runtimeByHostId[filterId]?.isConnecting == true else {
            return nil
        }
        return host
    }

    private var isShowingOfflineEmptyState: Bool {
        selectedOfflineHost != nil || (appStore.onlineHostCount == 0 && !appStore.hasConnectingHosts)
    }

    private var emptyStateIconName: String {
        if isShowingOfflineEmptyState || selectedConnectingHost != nil || appStore.onlineHostCount == 0 {
            return "desktopcomputer"
        }
        return "bubble.left.and.text.bubble.right"
    }

    private var emptyStateTitle: String {
        if let host = selectedConnectingHost {
            return "正在连接 \(host.hostName)"
        }
        if let host = selectedOfflineHost {
            return "\(host.hostName) 已离线"
        }
        if appStore.onlineHostCount == 0 {
            return appStore.hasConnectingHosts ? "正在连接主机" : "暂无在线主机"
        }
        return "暂无活跃会话"
    }

    private var emptyStateMessage: String {
        if selectedConnectingHost != nil {
            return "连接完成后将自动同步会话列表。"
        }
        if let host = selectedOfflineHost {
            let lastSeenMs = appStore.runtimeByHostId[host.hostId]?.lastSeenAt ?? host.lastSeenAt
            if let lastSeenMs {
                return "上次在线于 \(HomeFormatters.relativeTime(timestampMs: lastSeenMs))，电脑联网后即可恢复使用。"
            }
            return "电脑联网后即可恢复使用。"
        }
        if appStore.onlineHostCount == 0 {
            if appStore.hasConnectingHosts {
                return "连接完成后将自动同步会话列表。"
            }
            return "请检查电脑连接后下拉刷新，或前往主机管理查看状态。"
        }
        return "点右下角的加号开始任务。"
    }

    private var hostsIndicatorColor: Color {
        if appStore.hosts.isEmpty {
            return PipiColor.textSecondary
        }
        return appStore.onlineHostCount > 0 ? PipiColor.semanticSuccess : PipiColor.textSecondary
    }

    private func showScanner() {
        scannerIsPresented = true
        isShowingScanner = true
    }

    private var deepLinkOfflineBinding: Binding<Bool> {
        Binding(
            get: { appStore.deepLinkRouter.offlinePrompt != nil },
            set: {
                if !$0 {
                    appStore.deepLinkRouter.offlinePrompt = nil
                }
            }
        )
    }

    private var pendingPairBinding: Binding<PairingRequest?> {
        Binding(
            get: { scannerIsPresented ? nil : appStore.pendingPairing },
            set: { appStore.pendingPairing = $0 }
        )
    }

    private var alertPresentedBinding: Binding<Bool> {
        Binding(
            get: { appStore.lastAlertMessage != nil },
            set: {
                if !$0 {
                    appStore.lastAlertMessage = nil
                }
            }
        )
    }
}

extension QRPairingPayload: @retroactive Identifiable {
    public var id: String {
        "\(hostId)-\(expiresAt)"
    }
}

/// 0 台已配对主机时的首页两步扫码引导视图（`docs/ios-design.md §2.6`）。
struct EmptyOnboardingView: View {
    let onStartScan: () -> Void

    var body: some View {
        VStack(spacing: PipiSpacing.xLarge) {
            Spacer()

            VStack(spacing: PipiSpacing.medium) {
                Image(systemName: "lock.laptopcomputer")
                    .font(.system(size: 48, weight: .light))
                    .foregroundStyle(PipiColor.accent)

                Text("连接你的第一台开发机")
                    .font(PipiTypography.heading1)
                    .foregroundStyle(PipiColor.textPrimary)

                Text("在手机上查看任务、发送消息和审阅计划。")
                    .font(PipiTypography.secondary)
                    .foregroundStyle(PipiColor.textSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(4)
            }
            .padding(.horizontal, PipiSpacing.large)

            VStack(alignment: .leading, spacing: PipiSpacing.medium) {
                onboardingStepRow(
                    step: "1",
                    title: "在电脑终端生成一次性配对码",
                    detail: "在 Pi 内运行 /pipi pair（或 pipid pair），5 分钟有效"
                )
                Divider()
                onboardingStepRow(
                    step: "2",
                    title: "手机扫码完成密钥协商",
                    detail: "双向加密密钥在本地派生并硬件隔离存于 Keychain"
                )
            }
            .padding(PipiSpacing.large)
            .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                    .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
            )
            .padding(.horizontal, PipiSpacing.large)

            Button(action: onStartScan) {
                Label("扫码配对电脑", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .buttonBorderShape(.capsule)
            .tint(PipiColor.accent)
            .padding(.horizontal, PipiSpacing.xLarge)
            .padding(.top, PipiSpacing.medium)

            Spacer()
        }
        .frame(maxWidth: PipiSpacing.maxReadableWidth)
        .padding(.bottom, PipiSpacing.xLarge * 2)
    }

    private func onboardingStepRow(step: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: PipiSpacing.medium) {
            Text(step)
                .font(PipiTypography.caption.weight(.bold))
                .foregroundStyle(PipiColor.accent)
                .frame(width: 22, height: 22)
                .background(PipiColor.accent.opacity(0.14), in: Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(PipiTypography.secondary.weight(.semibold))
                    .foregroundStyle(PipiColor.textPrimary)
                Text(detail)
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
            }
        }
    }
}

#Preview("首页 - 首次空态（浅色）") {
    HomeView()
        .environment(AppStore.preview(withSampleHosts: false))
        .preferredColorScheme(.light)
}

#Preview("首页 - 单机极简工作台（浅色）") {
    HomeView()
        .environment(AppStore.preview(withSampleHosts: true, singleHost: true))
        .preferredColorScheme(.light)
}

#Preview("首页 - 多机聚合工作台（深色）") {
    HomeView()
        .environment(AppStore.preview(withSampleHosts: true, singleHost: false))
        .preferredColorScheme(.dark)
}
