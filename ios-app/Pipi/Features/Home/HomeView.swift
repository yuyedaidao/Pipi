import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 工作台首页（2 层扁平架构顶层页，`docs/ios-design.md §2.6`）。
struct HomeView: View {
    @Environment(AppStore.self) private var appStore

    @State private var navigationPath = NavigationPath()
    @State private var isShowingScanner = false
    @State private var scannerIsPresented = false
    @State private var scannedPairing: PairingRequest?
    @State private var createSheetPreset: CreateSessionPreset?
    @State private var collapsedGroupIds: Set<String> = []

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                if appStore.hosts.isEmpty {
                    EmptyOnboardingView {
                        showScanner()
                    }
                } else {
                    workspaceContent
                }
            }
            .navigationTitle("Pipi")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        navigationPath.append(AppRoute.hosts)
                    } label: {
                        Image(systemName: "desktopcomputer")
                            .overlay(alignment: .topTrailing) {
                                PipiStatusDot(color: hostsIndicatorColor, size: 6)
                                    .offset(x: 2, y: -1)
                            }
                    }
                    .accessibilityLabel("主机管理")

                    Button("设置", systemImage: "gearshape") {
                        navigationPath.append(AppRoute.settings)
                    }
                }
            }
            .navigationDestination(for: AppRoute.self) { route in
                switch route {
                case .hosts:
                    HostsManageView(onScan: showScanner)
                case .settings:
                    SettingsView()
                case let .chat(sessionKey):
                    ChatView(sessionKey: sessionKey)
                case let .planReview(target):
                    PlanReviewView(target: target)
                case let .diffReview(route):
                    DiffReviewView(route: route)
                }
            }
        }
        .onChange(of: appStore.isBootstrapped) { _, ready in
            if ready {
                appStore.deepLinkRouter.consumeIfReady(appStore: appStore, navigationPath: &navigationPath)
            }
        }
        .onChange(of: appStore.deepLinkRouter.pendingLink) { _, _ in
            appStore.deepLinkRouter.consumeIfReady(appStore: appStore, navigationPath: &navigationPath)
        }
        .sheet(
            isPresented: $isShowingScanner,
            onDismiss: {
                if let scannedPairing { appStore.pendingPairing = scannedPairing }
                scannedPairing = nil
                scannerIsPresented = false
            }
        ) {
            QRScannerView { request in
                scannedPairing = request
                isShowingScanner = false
            }
        }
        .sheet(item: pendingPairBinding) { request in
            PairConfirmSheet(request: request) {
                appStore.pendingPairing = nil
            }
        }
        .sheet(item: $createSheetPreset) { preset in
            CreateSessionSheet(
                preset: preset,
                onOpenHosts: {
                    createSheetPreset = nil
                    navigationPath.append(AppRoute.hosts)
                },
                onCreated: { key in
                    createSheetPreset = nil
                    navigationPath.append(AppRoute.chat(key))
                }
            )
        }
        .alert(
            "目标主机当前离线",
            isPresented: deepLinkOfflineBinding,
            presenting: appStore.deepLinkRouter.offlinePrompt
        ) { _ in
            Button("重试连接") {
                appStore.deepLinkRouter.retryOfflinePrompt(appStore: appStore, navigationPath: &navigationPath)
            }
            Button("前往主机管理") {
                appStore.deepLinkRouter.offlinePrompt = nil
                navigationPath.append(AppRoute.hosts)
            }
            Button("取消", role: .cancel) {
                appStore.deepLinkRouter.offlinePrompt = nil
            }
        } message: { prompt in
            if let lastSeenAt = prompt.lastSeenAt {
                Text(
                    "\(prompt.hostName) 上次在线于 \(HomeFormatters.relativeTime(timestampMs: lastSeenAt))，请确认电脑端 pipid 正在运行后重试。"
                )
            } else {
                Text("\(prompt.hostName) 当前离线，请确认电脑端 pipid 正在运行后重试。")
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
        ZStack(alignment: .bottomTrailing) {
            ScrollView {
                VStack(alignment: .leading, spacing: PipiSpacing.large) {
                    workspaceSubtitleBar

                    if !appStore.offlineHosts.isEmpty {
                        OfflineBanner(
                            offlineHosts: appStore.offlineHosts,
                            runtimeByHostId: appStore.runtimeByHostId,
                            draftCountForHost: { appStore.draftCount(for: $0) },
                            onOpenHosts: { navigationPath.append(AppRoute.hosts) }
                        )
                    }

                    if !appStore.pendingActions.isEmpty {
                        PendingReviewsBar(
                            actions: appStore.pendingActions,
                            isMultiHost: appStore.isMultiHost,
                            onSelectReview: { review in
                                navigationPath.append(AppRoute.planReview(PlanReviewTarget(pendingItem: review)))
                            },
                            onSelectUIRequest: { uiItem in
                                appStore.pendingAutoPresentUIRequestId = uiItem.request.requestId
                                navigationPath.append(AppRoute.chat(uiItem.sessionKey))
                            }
                        )
                    }

                    sessionsSection
                }
                .padding(.horizontal, PipiSpacing.large)
                .padding(.top, PipiSpacing.small)
                .padding(.bottom, 92)
                .frame(maxWidth: PipiSpacing.maxReadableWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .refreshable {
                await appStore.refreshAllOnlineHostSessions()
            }

            newTaskFloatingButton
                .padding(.trailing, PipiSpacing.large)
                .padding(.bottom, PipiSpacing.large)
        }
    }

    private var workspaceSubtitleBar: some View {
        Button {
            navigationPath.append(AppRoute.hosts)
        } label: {
            HStack(spacing: PipiSpacing.small) {
                PipiStatusDot(color: hostsIndicatorColor, size: 8)
                Text(subtitleSummaryText)
                    .font(PipiTypography.secondary)
                    .foregroundStyle(PipiColor.textSecondary)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var sessionsSection: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            HStack {
                Text("会话列表 · \(appStore.visibleSessions.count)")
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.textSecondary)
                Spacer()
                Text("按项目分组")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .padding(.horizontal, PipiSpacing.xSmall)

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

            if appStore.visibleSessionGroups.isEmpty {
                emptySessionsCard
            } else {
                LazyVStack(spacing: PipiSpacing.large) {
                    ForEach(appStore.visibleSessionGroups) { group in
                        ProjectSessionGroupCard(
                            group: group,
                            isCollapsed: collapsedGroupIds.contains(group.id),
                            showHostTag: appStore.isMultiHost,
                            hasDraft: { appStore.hasDraft(for: $0) },
                            onToggleCollapse: {
                                toggleGroupCollapsed(group.id)
                            },
                            onQuickCreate: {
                                createSheetPreset = CreateSessionPreset(
                                    hostId: group.hostId,
                                    initialCwd: group.cwd,
                                    isScratchpad: group.isScratchpad
                                )
                            },
                            onSelectSession: { key in
                                navigationPath.append(AppRoute.chat(key))
                            }
                        )
                    }
                }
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

    private var emptySessionsCard: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            HStack(spacing: PipiSpacing.small) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .foregroundStyle(PipiColor.accent)
                Text("暂无活跃会话")
                    .font(PipiTypography.heading3)
                    .foregroundStyle(PipiColor.textPrimary)
            }
            Text(
                appStore.onlineHostCount > 0
                    ? "点击右下角「新建任务」在宿主机白名单目录下启动托管会话，或在电脑终端运行 pi 自动同步。"
                    : "当前暂无在线主机，确认电脑端 pipid 在线后下拉刷新即可同步会话。"
            )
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

    private var newTaskFloatingButton: some View {
        Button {
            createSheetPreset = CreateSessionPreset()
        } label: {
            Label("新建任务", systemImage: "plus")
                .font(PipiTypography.secondary.weight(.semibold))
                .foregroundStyle(PipiColor.accent)
                .padding(.horizontal, PipiSpacing.large)
                .frame(height: 46)
                .pipiGlass(in: Capsule(), interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("新建托管任务")
    }

    private var hostsIndicatorColor: Color {
        if appStore.hosts.isEmpty {
            return PipiColor.textSecondary
        }
        if appStore.onlineHostCount > 0 {
            return appStore.offlineHosts.isEmpty ? PipiColor.semanticSuccess : PipiColor.semanticPending
        }
        return PipiColor.semanticPending
    }

    private var subtitleSummaryText: String {
        if appStore.hosts.count == 1, let single = appStore.hosts.first {
            let status = appStore.runtimeByHostId[single.hostId]?.statusLabel ?? "连接中"
            return "\(single.hostName) · \(status) · E2EE"
        }
        return "\(appStore.onlineHostCount)/\(appStore.hosts.count) 台主机在线 · E2EE"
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

                Text("通过端到端加密通道，在手机上随时审批计划与远程操控本地 Agent。")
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
