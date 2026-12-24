import Foundation
import OSLog
import PipiCrypto
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage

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

/// 导航目标路由（2 层扁平信息架构：`Home` -> `Hosts` / `Settings`）。
enum AppRoute: Hashable {
    case hosts
    case settings
    case chat(SessionKey)
}

/// Pipi iOS 应用级全局状态中枢（`@Observable` + `@MainActor`，严格遵守 Swift 6 隔离）。
@Observable
@MainActor
final class AppStore {
    static let logger = Logger(subsystem: PipiProtocolConstants.bundleID, category: "AppStore")

    let draftStore = DraftStore()
    var drafts: [SessionKey: String] = [:]
    @ObservationIgnored var saves: [SessionKey: Task<Void, Never>] = [:]
    var filterHost: String?
    var hosts: [PairedHostRecord] = []
    var runtimeByHostId: [String: HostRuntimeStatus] = [:]
    var preferences: AppPreferences = .init()
    var deviceId: String = ""
    var isBootstrapped = false

    /// DeepLink / 扫码待确认配对载荷。
    var pendingPairing: PairingRequest?
    /// 冷/热启动收到的会话或审阅 DeepLink（待 M1-09/M1-10 消费直达页面）。
    var pendingDeepLink: PipiDeepLink?
    /// 全局脱敏错误提示文案。
    var lastAlertMessage: String?

    /// 设置页 iOS Doctor `/healthz` 最近一次探测结果。
    var latestHealthCheck: RelayHealthCheckResult?
    var isRunningHealthCheck = false
    /// 脱敏诊断事件环形缓冲（严禁写入密钥/Token/pairCode）。
    var diagnosticLogs: [String] = []

    let hostStore: HostStore
    let preferencesStore: any PreferencesStore
    let pairClient: PairClient
    let diagnosticsClient: RelayDiagnosticsClient
    let dialer: any WebSocketDialer

    var workspaces: [String: HostWorkspace] = [:]
    var transports: [String: RelayWSTransport] = [:]
    var eventTasks: [String: Task<Void, Never>] = [:]

    init(
        hostStore: HostStore = HostStore(),
        preferencesStore: any PreferencesStore = UserDefaultsPreferencesStore(),
        pairClient: PairClient = PairClient(),
        diagnosticsClient: RelayDiagnosticsClient = RelayDiagnosticsClient(),
        dialer: any WebSocketDialer = URLSessionWebSocketDialer()
    ) {
        self.hostStore = hostStore
        self.preferencesStore = preferencesStore
        self.pairClient = pairClient
        self.diagnosticsClient = diagnosticsClient
        self.dialer = dialer
    }

    /// 供 `#Preview` 使用的无 Keychain 依赖预览状态。
    static func preview(withSampleHosts: Bool = false) -> AppStore {
        let store = AppStore(
            hostStore: HostStore(secureStore: InMemorySecureStore()),
            preferencesStore: InMemoryPreferencesStore()
        )
        store.deviceId = "7b8c9d0e-aaaa-4bbb-8ccc-ddddeeeeffff"
        store.isBootstrapped = true
        if withSampleHosts {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let mac = PairedHostRecord(
                hostId: "9a1f2b3c-1111-4222-8333-444455556666",
                hostName: "MacBook-Pro",
                hostOS: .darwin,
                relayUrl: "https://relay.pipi.example.com",
                directUrl: nil,
                hostPubKey: "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
                pairedAt: nowMs - 86_400_000,
                lastSeenAt: nowMs
            )
            let linux = PairedHostRecord(
                hostId: "3c4d5e6f-2222-4333-8444-555566667777",
                hostName: "Dev-Workstation",
                hostOS: .linux,
                relayUrl: "https://relay.pipi.example.com",
                directUrl: nil,
                hostPubKey: "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
                pairedAt: nowMs - 172_800_000,
                lastSeenAt: nowMs - 720_000
            )
            store.hosts = [mac, linux]
            store.runtimeByHostId[mac.hostId] = HostRuntimeStatus(
                connectionState: .connected,
                sendEpoch: 4,
                recvEpoch: 3,
                lastSeenAt: nowMs
            )
            store.runtimeByHostId[linux.hostId] = HostRuntimeStatus(
                connectionState: .hostOffline(lastSeenAt: nowMs - 720_000),
                sendEpoch: 2,
                recvEpoch: 2,
                lastSeenAt: nowMs - 720_000
            )
        }
        return store
    }

    var onlineHostCount: Int {
        availableHosts.count
    }

    var offlineHosts: [PairedHostRecord] {
        hosts.filter { host in
            guard let state = runtimeByHostId[host.hostId]?.connectionState else { return false }
            switch state {
            case .hostOffline, .disconnected, .reconnecting, .unauthorized: return true
            default: return false
            }
        }
    }

    var primaryRelayURL: String? {
        hosts.compactMap(\.relayUrl).first { !$0.isEmpty }
    }

    /// 冷启动引导：加载偏好、设备标识与已配对主机，并自动建立 E2EE 长连接。
    func bootstrap() async {
        guard !isBootstrapped else { return }
        preferences = await preferencesStore.load()
        do { drafts = try await draftStore.load() } catch {
            lastAlertMessage = "读取草稿失败，已保留本机原文件。"
        }
        do {
            deviceId = try await hostStore.loadOrCreateDeviceId()
            hosts = try await hostStore.listHosts()
            appendDiagnosticLog("App 启动完成，已加载 \(hosts.count) 台配对主机")
            for host in hosts {
                await startTransport(for: host)
            }
        } catch {
            lastAlertMessage = "初始化安全存储失败：\(error.localizedDescription)"
            appendDiagnosticLog("初始化失败：\(error.localizedDescription)")
        }
        isBootstrapped = true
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
        do {
            let link = try PipiDeepLink.parse(url: url)
            switch link {
            case .pair(let payload):
                pendingPairing = PairingRequest(payload: payload, source: .externalLink)
                appendDiagnosticLog("收到外部配对链接")
            case .review, .session:
                pendingDeepLink = link
                appendDiagnosticLog("已缓存 DeepLink 路由，待进入对应视图")
            }
        } catch {
            lastAlertMessage = error.localizedDescription
        }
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
        return record
    }

    /// 重命名已配对主机。
    func renameHost(hostId: String, newName: String) async {
        do {
            _ = try await hostStore.renameHost(hostId: hostId, newName: newName)
            hosts = try await hostStore.listHosts()
            appendDiagnosticLog("已重命名主机")
        } catch {
            lastAlertMessage = error.localizedDescription
        }
    }

    /// 解绑主机并清理 Keychain 与运行中长连接。
    func deleteHost(hostId: String) async {
        await stopTransport(for: hostId)
        do {
            try await hostStore.deleteHost(hostId: hostId)
            hosts = try await hostStore.listHosts()
            runtimeByHostId.removeValue(forKey: hostId)
            if filterHost == hostId { filterHost = nil }
            for key in drafts.keys where key.hostId == hostId { saveDraft("", for: key, immediately: true) }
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
        ]
        if let health = latestHealthCheck {
            lines.append(
                "Relay /healthz: ok=\(health.health.isOK), rtt=\(health.rttMs)ms, apns=\(health.health.apnsEnabled)")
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
