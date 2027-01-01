import Foundation
import OSLog
import PipiCrypto
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage
import UserNotifications

/// 单台宿主机的运行时连接与 E2EE 代际诊断快照。
struct HostRuntimeStatus: Sendable, Equatable {
    var connectionState: TransportConnectionState = .disconnected
    var sendEpoch: UInt32 = 0
    var recvEpoch: UInt32 = 0
    var lastSeenAt: Int64?
    var lastErrorMessage: String?
    var rejectedFrameCount = 0
    var lastRejectedFrameCode: PipiErrorCode?

    var isOnline: Bool {
        connectionState == .connected
    }

    var isConnecting: Bool {
        switch connectionState {
        case .connecting, .reconnecting:
            return true
        case .connected, .hostOffline, .unauthorized, .disconnected:
            return false
        }
    }

    var isConfirmedOffline: Bool {
        !isOnline && !isConnecting
    }

    var statusLabel: String {
        switch connectionState {
        case .connected:
            return "在线"
        case .connecting:
            return "连接中"
        case .reconnecting(let attempt, _):
            return "重连中 (#\(attempt))"
        case .hostOffline:
            return "主机离线"
        case .unauthorized:
            return "需重新配对"
        case .disconnected:
            return "未连接"
        }
    }
}

/// 导航目标路由（2 层扁平信息架构：`Home` -> `Chat` / `PlanReview` / `Hosts` / `Settings`）。
enum AppRoute: Hashable {
    case hosts
    case hostSessions(String)
    case settings
    case chat(SessionKey)
    case planReview(PlanReviewTarget)
    case diffReview(DiffReviewRoute)
}

/// Pipi iOS 应用级全局状态中枢（`@Observable` + `@MainActor`，严格遵守 Swift 6 隔离）。
@Observable
@MainActor
final class AppStore {
    static let logger = Logger(subsystem: PipiProtocolConstants.bundleID, category: "AppStore")

    var hosts: [PairedHostRecord] = []
    var navigationRoutes: [AppRoute] = []
    var runtimeByHostId: [String: HostRuntimeStatus] = [:] {
        didSet {
            syncActiveChatViewModels()
        }
    }
    var workspace: WorkspaceSnapshot = .empty {
        didSet {
            refreshWorkspaceFeedCache(from: workspace, previous: oldValue)
            syncActiveChatViewModels()
        }
    }
    var cachedPendingActions: [PendingActionItem] = []
    var cachedPendingActionsByHostId: [String: [PendingActionItem]] = [:]
    var cachedAllSessionGroups: [ProjectSessionGroup] = []
    var cachedSessionGroupsByHostId: [String: [ProjectSessionGroup]] = [:]
    var cachedTotalSessionCount = 0
    var cachedSessionCountByHostId: [String: Int] = [:]
    var draftSummary: DraftStorageSummary = .empty
    var selectedHostFilterId: String?
    var preferences: AppPreferences = .init()
    var deviceId: String = ""
    var isBootstrapped = false

    /// DeepLink / 扫码待确认配对载荷。
    var pendingPairing: PairingRequest?
    /// 冷/热启动 DeepLink 统一路由器（`pipi://review/...` 与 `pipi://session/...`）。
    let deepLinkRouter = DeepLinkRouter()
    /// 进入 Chat 时需要自动弹出的阻塞型 UI 请求 ID。
    var pendingAutoPresentUIRequestId: String?
    /// 全局脱敏错误提示文案。
    var lastAlertMessage: String?

    /// APNs 推送注册状态与权限快照（严禁将 `apnsDeviceTokenHex` 写入日志或 UserDefaults）。
    var apnsState: APNsRegistrationState = .idle
    var apnsAuthorizationStatus: UNAuthorizationStatus = .notDetermined
    var apnsLastSyncedAt: Date?
    var apnsDeviceTokenHex: String?

    /// 设置页 iOS Doctor `/healthz` 最近一次探测结果。
    var latestHealthCheck: RelayHealthCheckResult?
    var isRunningHealthCheck = false
    /// 脱敏诊断事件环形缓冲（严禁写入密钥/Token/pairCode）。
    var diagnosticLogs: [String] = []

    let hostStore: HostStore
    let preferencesStore: any PreferencesStore
    let draftStore: DraftStore
    let sessionCacheStore: SessionCacheStore
    let workspaceCoordinator: WorkspaceCoordinator
    let pairClient: PairClient
    let pushClient: PushClient
    let diagnosticsClient: RelayDiagnosticsClient
    let dialer: any WebSocketDialer

    var transports: [String: RelayWSTransport] = [:]
    var eventTasks: [String: Task<Void, Never>] = [:]
    var workspaceUpdatesTask: Task<Void, Never>?
    var activeChatViewModels: [SessionKey: WeakChatViewModelBox] = [:]
    var lastFeedGroupRefreshAt: ContinuousClock.Instant = .now - .seconds(10)
    var feedRefreshTask: Task<Void, Never>?

    init(
        hostStore: HostStore = HostStore(),
        preferencesStore: any PreferencesStore = UserDefaultsPreferencesStore(),
        draftStore: DraftStore = DraftStore(),
        sessionCacheStore: SessionCacheStore = SessionCacheStore(),
        pairClient: PairClient = PairClient(),
        pushClient: PushClient = PushClient(),
        diagnosticsClient: RelayDiagnosticsClient = RelayDiagnosticsClient(),
        dialer: any WebSocketDialer = URLSessionWebSocketDialer()
    ) {
        self.hostStore = hostStore
        self.preferencesStore = preferencesStore
        self.draftStore = draftStore
        self.sessionCacheStore = sessionCacheStore
        workspaceCoordinator = WorkspaceCoordinator(draftStore: draftStore, sessionCacheStore: sessionCacheStore)
        self.pairClient = pairClient
        self.pushClient = pushClient
        self.diagnosticsClient = diagnosticsClient
        self.dialer = dialer
    }

    var onlineHosts: [PairedHostRecord] {
        hosts.filter { runtimeByHostId[$0.hostId]?.isOnline == true }
    }

    var onlineHostCount: Int {
        onlineHosts.count
    }

    var hasConnectingHosts: Bool {
        hosts.contains { runtimeByHostId[$0.hostId]?.isConnecting == true }
    }

    var offlineHosts: [PairedHostRecord] {
        hosts.filter { host in
            guard let state = runtimeByHostId[host.hostId]?.connectionState else { return false }
            if case .hostOffline = state {
                return true
            }
            return false
        }
    }

    var isMultiHost: Bool {
        hosts.count >= 2
    }

    func isChatSessionInNavigationStack(_ key: SessionKey) -> Bool {
        navigationRoutes.contains(.chat(key))
    }

    var primaryRelayURL: String? {
        hosts.compactMap(\.relayUrl).first { !$0.isEmpty }
    }

    /// 冷启动引导：加载偏好、离线草稿摘要、设备标识与已配对主机，并自动建立 E2EE 长连接。
    func bootstrap() async {
        guard !isBootstrapped else { return }
        startWorkspaceObserver()
        preferences = await preferencesStore.load()
        draftSummary = await draftStore.bootstrap()
        do {
            deviceId = try await hostStore.loadOrCreateDeviceId()
            let loadedHosts = try await hostStore.listHosts()
            await workspaceCoordinator.bootstrapSessionCache(for: Set(loadedHosts.map(\.hostId)))
            let cachedSnapshot = await workspaceCoordinator.snapshot()
            hosts = loadedHosts
            for host in loadedHosts {
                runtimeByHostId[host.hostId] = HostRuntimeStatus(
                    connectionState: .connecting,
                    lastSeenAt: host.lastSeenAt
                )
            }
            workspace = cachedSnapshot
            appendDiagnosticLog("App 启动完成，已加载 \(loadedHosts.count) 台配对主机")
            for host in loadedHosts {
                await startTransport(for: host)
            }
        } catch {
            lastAlertMessage = "初始化安全存储失败：\(error.localizedDescription)"
            appendDiagnosticLog("初始化失败：\(error.localizedDescription)")
        }
        isBootstrapped = true
        setupAPNsAndDeepLinkBridge()
    }

    /// 更新并持久化偏好设置。
    func updatePreferences(_ mutate: (inout AppPreferences) -> Void) {
        mutate(&preferences)
        let snapshot = preferences
        Task {
            await preferencesStore.save(snapshot)
        }
    }

    /// 处理外部 `pipi://` DeepLink（扫码配对或锁屏通知直达）。
    func handleIncomingURL(_ url: URL) {
        deepLinkRouter.enqueue(url: url, appStore: self)
    }

    /// 完成扫码配对握手、持久化 Keychain 并立即建立该主机的 E2EE 长连接。
    func completePairing(qrPayload: QRPairingPayload) async throws -> PairedHostRecord {
        let record = try await pairClient.claimPairing(
            qrPayload: qrPayload,
            deviceName: preferences.deviceName,
            hostStore: hostStore
        )
        hosts = try await hostStore.listHosts()
        appendDiagnosticLog("完成配对主机：\(record.hostName)")
        await startTransport(for: record)
        if let tokenHex = apnsDeviceTokenHex {
            await uploadAPNsTokenToPairedHosts(tokenHex)
        } else {
            await refreshAPNsAuthorizationStatus(requestIfNeeded: true)
        }
        return record
    }

    /// 重命名已配对主机。
    func renameHost(hostId: String, newName: String) async {
        do {
            let updated = try await hostStore.renameHost(hostId: hostId, newName: newName)
            hosts = try await hostStore.listHosts()
            await workspaceCoordinator.updateHostName(updated.hostName, for: hostId)
            appendDiagnosticLog("已重命名主机")
        } catch {
            lastAlertMessage = error.localizedDescription
        }
    }

    /// 解绑主机并清理 Keychain、运行中长连接与工作台状态。
    func deleteHost(hostId: String) async {
        await stopTransport(for: hostId)
        await workspaceCoordinator.unregisterHost(hostId)
        draftSummary = await draftStore.summary()
        if selectedHostFilterId == hostId {
            selectedHostFilterId = nil
        }
        do {
            try await hostStore.deleteHost(hostId: hostId)
            hosts = try await hostStore.listHosts()
            runtimeByHostId.removeValue(forKey: hostId)
            appendDiagnosticLog("已解绑并清理主机本地密钥")
        } catch {
            lastAlertMessage = error.localizedDescription
        }
    }

    /// 手动触发指定主机立即重连探测。
    func reconnectHost(hostId: String) async {
        if let transport = transports[hostId] {
            await transport.reconnectNow()
            appendDiagnosticLog("已手动触发主机重连探测")
            return
        }
        if let host = hosts.first(where: { $0.hostId == hostId }) {
            await startTransport(for: host)
        }
    }

    /// 设置页 iOS Doctor：对中继 `/healthz` 执行 RTT 连通性检测。
    func runRelayDiagnostics(targetURL: String? = nil) async {
        guard let url = targetURL ?? primaryRelayURL, !url.isEmpty else {
            lastAlertMessage = "暂无已配对主机的中继地址，请先扫码配对一台电脑。"
            return
        }
        isRunningHealthCheck = true
        defer { isRunningHealthCheck = false }
        do {
            let result = try await diagnosticsClient.checkHealth(relayUrl: url)
            latestHealthCheck = result
            appendDiagnosticLog("中继自检成功：RTT \(result.rttMs)ms, APNs=\(result.health.apnsEnabled)")
        } catch {
            lastAlertMessage = error.localizedDescription
            appendDiagnosticLog("中继自检失败：\(error.localizedDescription)")
        }
    }

    /// 生成可复制的脱敏诊断文本（不含任何密钥、Token、pairCode 或正文）。
    func buildRedactedDiagnosticsSummary() -> String {
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        let shortDevice = String(deviceId.prefix(8))
        var lines = [
            "Pipi iOS Diagnostics (Redacted)",
            "App: \(appVersion) (\(buildNumber)) · Bundle: \(PipiProtocolConstants.bundleID)",
            "Device: \(preferences.deviceName) (\(shortDevice)...)",
            "Hosts: \(hosts.count) total, \(onlineHostCount) online",
            "APNs: \(apnsState.statusLabel) (\(Self.currentAPNsEnvironmentDisplayName))",
            "Sessions: \(workspace.sortedSessions().count), Pending: \(workspace.allPendingActions.count), Drafts: \(draftSummary.count)",
        ]
        if let health = latestHealthCheck {
            lines.append(
                "Relay /healthz: ok=\(health.health.isOK), rtt=\(health.rttMs)ms, apns=\(health.health.apnsEnabled)"
            )
        }
        for (index, host) in hosts.enumerated() {
            if let status = runtimeByHostId[host.hostId], let code = status.lastRejectedFrameCode {
                lines.append("Host #\(index + 1): rejected frames=\(status.rejectedFrameCount), last=\(code.rawValue)")
            }
        }
        if !diagnosticLogs.isEmpty {
            lines.append("Recent Events:")
            lines.append(contentsOf: diagnosticLogs.suffix(12))
        }
        return lines.joined(separator: "\n")
    }

    func appendDiagnosticLog(_ message: String) {
        let timestamp = Date.now.formatted(date: .omitted, time: .standard)
        diagnosticLogs.append("[\(timestamp)] \(message)")
        if diagnosticLogs.count > 50 {
            diagnosticLogs.removeFirst(diagnosticLogs.count - 50)
        }
    }
}
