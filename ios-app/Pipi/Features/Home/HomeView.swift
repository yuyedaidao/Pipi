import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 工作台首页（2 层扁平架构顶层页，`docs/ios-design.md §2.6`）。
struct HomeView: View {
    @Environment(AppStore.self) private var appStore

    @State private var creating = false
    @State private var navigationPath = NavigationPath()
    @State private var isShowingScanner = false
    @State private var scannerIsPresented = false
    @State private var scannedPairing: PairingRequest?

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                if appStore.hosts.isEmpty {
                    EmptyOnboardingView {
                        showScanner()
                    }
                } else {
                    pairedWorkspace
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
                case .chat(let key):
                    if let workspace = appStore.workspaces[key.hostId], let session = workspace.sessions[key.sessionId] {
                        ChatView(workspace: workspace, session: session)
                    } else {
                        ContentUnavailableView("会话不可用", systemImage: "bubble.left")
                    }
                case .settings:
                    SettingsView()
                }
            }
        }
        .sheet(isPresented: $creating) {
            NewTaskSheet { key in
                creating = false
                navigationPath.append(AppRoute.chat(key))
            }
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
        .alert("提示", isPresented: alertPresentedBinding) {
            Button("知道了", role: .cancel) {
                appStore.lastAlertMessage = nil
            }
        } message: {
            Text(appStore.lastAlertMessage ?? "")
        }
    }

    private var hostsIndicatorColor: Color {
        if appStore.hosts.isEmpty {
            return PipiColor.textSecondary
        }
        if appStore.onlineHostCount > 0 {
            return PipiColor.semanticSuccess
        }
        return PipiColor.semanticPending
    }

    private var pairedWorkspace: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PipiSpacing.large) {
                workspaceSubtitleBar

                if !appStore.offlineHosts.isEmpty {
                    offlineDiagnosticStrip
                }

                PendingBar()
                SessionsList()
            }
            .padding(.horizontal, PipiSpacing.large)
            .padding(.top, PipiSpacing.small)
            .frame(maxWidth: PipiSpacing.maxReadableWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, alignment: .trailing) {
            Button("新建任务", systemImage: "plus") { creating = true }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .padding()
        }
    }

    private var workspaceSubtitleBar: some View {
        HStack(spacing: PipiSpacing.small) {
            PipiStatusDot(color: hostsIndicatorColor, size: 8)
            Text(subtitleSummaryText)
                .font(PipiTypography.secondary)
                .foregroundStyle(PipiColor.textSecondary)
            Spacer()
            Button("主机详情") {
                navigationPath.append(AppRoute.hosts)
            }
            .font(PipiTypography.caption.weight(.medium))
            .foregroundStyle(PipiColor.accent)
        }
    }

    private var subtitleSummaryText: String {
        if appStore.hosts.count == 1, let single = appStore.hosts.first {
            var status = appStore.runtimeByHostId[single.hostId]?.statusLabel ?? "连接中"
            if status == "在线", appStore.workspaces[single.hostId]?.ready != true { status = "正在同步" }
            return "\(single.hostName) · \(status)"
        }
        return "\(appStore.onlineHostCount)/\(appStore.hosts.count) 台主机在线"
    }

    /// 离线主机按需轻条（在线时零占位，`docs/ios-design.md §2.6`）。
    private var offlineDiagnosticStrip: some View {
        HStack(spacing: PipiSpacing.medium) {
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(PipiColor.semanticPending)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(appStore.offlineHosts.count) 台主机当前离线")
                    .font(PipiTypography.secondary.weight(.medium))
                    .foregroundStyle(PipiColor.textPrimary)
                ForEach(appStore.offlineHosts) { host in
                    let status = appStore.runtimeByHostId[host.hostId]
                    HStack {
                        Text(host.hostName)
                        if let last = status?.lastSeenAt ?? host.lastSeenAt {
                            Text("上次在线 \(Date(timeIntervalSince1970: Double(last) / 1000), style: .relative)前")
                        }
                    }.font(.caption)
                }
                Text("请检查网络、电脑和 pipid 运行状态")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
            }
            Spacer()
            Button("查看") {
                navigationPath.append(AppRoute.hosts)
            }
            .font(PipiTypography.caption.weight(.semibold))
            .foregroundStyle(PipiColor.semanticPending)
        }
        .padding(PipiSpacing.medium)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5),
        )
    }

    private func showScanner() {
        scannerIsPresented = true
        isShowingScanner = true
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
            },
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
                    detail: "运行 pipid pair（5 分钟有效，中继零明文）",
                )
                Divider()
                onboardingStepRow(
                    step: "2",
                    title: "手机扫码完成密钥协商",
                    detail: "双向加密密钥在本地派生并硬件隔离存于 Keychain",
                )
            }
            .padding(PipiSpacing.large)
            .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                    .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5),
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
        // 抬高配对内容，同时让布局保留正常的安全区约束。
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

#Preview("首页 - 多机工作台（深色）") {
    HomeView()
        .environment(AppStore.preview(withSampleHosts: true))
        .preferredColorScheme(.dark)
}
