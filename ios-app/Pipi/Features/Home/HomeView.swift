import PipiProtocol
import PipiStorage
import SwiftUI

/// 工作台首页（2 层扁平架构顶层页，`docs/ios-design.md §2.6`）。
///
/// M1-08 交付：
/// - 0 台主机首次空态两步扫码引导（`EmptyOnboardingView`）；
/// - 顶栏右上角原生 `ToolbarItemGroup` 双入口（独立 `Hosts` 主机管理 + 独立 `Settings` 应用设置，由 iOS 26 自动呈现单层 Liquid Glass）；
/// - 已配对主机连接状态摘要、离线按需轻条与 M1-09 会话/待审工作台占位骨架。
struct HomeView: View {
    @Environment(AppStore.self) private var appStore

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
                    pairedWorkspaceSkeleton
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
                                    .offset(x: 3, y: -2)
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
                }
            }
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

    private var pairedWorkspaceSkeleton: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PipiSpacing.large) {
                workspaceSubtitleBar

                if !appStore.offlineHosts.isEmpty {
                    offlineDiagnosticStrip
                }

                workspaceReadyCard
            }
            .padding(.horizontal, PipiSpacing.large)
            .padding(.top, PipiSpacing.small)
            .frame(maxWidth: PipiSpacing.maxReadableWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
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
            let status = appStore.runtimeByHostId[single.hostId]?.statusLabel ?? "连接中"
            return "\(single.hostName) · \(status) · E2EE"
        }
        return "\(appStore.onlineHostCount)/\(appStore.hosts.count) 台主机在线 · 443 WSS 零明文"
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
                Text("请确认电脑已开机且 pipid 正在运行")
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
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
        )
    }

    private var workspaceReadyCard: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            HStack(spacing: PipiSpacing.small) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(PipiColor.semanticSuccess)
                Text("端到端加密通道已就绪")
                    .font(PipiTypography.heading3)
                    .foregroundStyle(PipiColor.textPrimary)
            }

            Text("已安全接入 \(appStore.hosts.count) 台开发主机。下一步（M1-09）将在此展示跨主机聚合待审快捷栏与实时流式会话列表。")
                .font(PipiTypography.secondary)
                .foregroundStyle(PipiColor.textSecondary)
                .lineSpacing(4)

            HStack(spacing: PipiSpacing.medium) {
                Button {
                    navigationPath.append(AppRoute.hosts)
                } label: {
                    Label("管理主机", systemImage: "desktopcomputer")
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)

                Button {
                    showScanner()
                } label: {
                    Label("扫码添加", systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(PipiColor.accent)
            }
            .padding(.top, PipiSpacing.xSmall)
        }
        .padding(PipiSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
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

                Text("通过 X25519 + AES-256-GCM 端到端加密通道，在手机上随时审批计划与远程操控本地 Agent。")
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
                    detail: "运行 pipid pair（5 分钟有效，中继零明文）"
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
