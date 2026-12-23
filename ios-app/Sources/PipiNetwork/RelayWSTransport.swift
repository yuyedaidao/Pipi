import Foundation
import OSLog
import PipiCrypto
import PipiProtocol

/// 与单个宿主机的远端传输连接状态。
public enum TransportConnectionState: Sendable, Equatable {
    case disconnected
    case connecting
    case connected
    case hostOffline(lastSeenAt: Int64?)
    case reconnecting(attempt: Int, nextDelaySeconds: Double)
    case unauthorized(String)
}

/// `RemoteTransport` 向上层广播的强类型事件流。
public enum TransportEvent: Sendable, Equatable {
    case stateChanged(TransportConnectionState)
    case innerMessage(InnerEnvelope)
    case controlError(RelayControlErrorFrame)
    case epochUpdated(sendEpoch: UInt32, recvEpoch: UInt32)
}

/// 可替换的远端传输协议（默认由 `RelayWSTransport` 实现，未来可扩展直连通道）。
public protocol RemoteTransport: Sendable {
    var events: AsyncStream<TransportEvent> { get }
    func start() async
    func stop() async
    func reconnectNow() async
    func send(_ envelope: InnerEnvelope) async throws
    func trackActiveSession(sessionId: String, lastSeq: UInt64) async
    func untrackActiveSession(sessionId: String) async
    func currentState() async -> TransportConnectionState
}

/// `RelayWSTransport` 运行参数（默认遵循 `PROTOCOL.md §3.1`：20s Ping / 60s 超时 / 1s→30s 退避）。
public struct RelayWSTransportConfiguration: Sendable, Equatable {
    public let pingInterval: Duration
    public let pongTimeout: Duration
    public let initialBackoff: Duration
    public let maxBackoff: Duration
    public let jitterRatio: Double
    public let maxConsecutiveReplayRecoveries: Int
    public let appVersion: String

    public init(
        pingInterval: Duration = .seconds(20),
        pongTimeout: Duration = .seconds(60),
        initialBackoff: Duration = .seconds(1),
        maxBackoff: Duration = .seconds(30),
        jitterRatio: Double = 0.15,
        maxConsecutiveReplayRecoveries: Int = 3,
        appVersion: String = "0.1.0"
    ) {
        self.pingInterval = pingInterval
        self.pongTimeout = pongTimeout
        self.initialBackoff = initialBackoff
        self.maxBackoff = maxBackoff
        self.jitterRatio = jitterRatio
        self.maxConsecutiveReplayRecoveries = maxConsecutiveReplayRecoveries
        self.appVersion = appVersion
    }
}

/// 面向单台宿主机的 E2EE WebSocket 传输引擎（Swift 6 `actor` 隔离，零 `@unchecked Sendable`）。
public actor RelayWSTransport: RemoteTransport {
    static let logger = Logger(subsystem: PipiProtocolConstants.bundleID, category: "RelayWSTransport")

    public let hostId: String
    public let deviceId: String
    public nonisolated let events: AsyncStream<TransportEvent>

    let relayUrl: String
    let relayDeviceToken: String
    let e2eeSession: E2EESession
    let dialer: any WebSocketDialer
    let config: RelayWSTransportConfiguration
    let eventContinuation: AsyncStream<TransportEvent>.Continuation
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    var state: TransportConnectionState = .disconnected
    var isRunning = false
    var stopDueToUnauthorized = false
    var connectionGeneration: UInt64 = 0
    var consecutiveReplayRecoveries = 0
    var activeConnection: (any WebSocketConnection)?
    var activeSessions: [String: UInt64] = [:]

    var runnerTask: Task<Void, Never>?
    var pingTask: Task<Void, Never>?
    var backoffSleepTask: Task<Void, Never>?

    public init(
        hostId: String,
        deviceId: String,
        relayUrl: String,
        relayDeviceToken: String,
        e2eeSession: E2EESession,
        dialer: any WebSocketDialer = URLSessionWebSocketDialer(),
        config: RelayWSTransportConfiguration = RelayWSTransportConfiguration()
    ) {
        self.hostId = hostId
        self.deviceId = deviceId
        self.relayUrl = relayUrl
        self.relayDeviceToken = relayDeviceToken
        self.e2eeSession = e2eeSession
        self.dialer = dialer
        self.config = config

        let streamPair = AsyncStream.makeStream(of: TransportEvent.self)
        events = streamPair.stream
        eventContinuation = streamPair.continuation
    }

    deinit {
        eventContinuation.finish()
    }

    public func currentState() -> TransportConnectionState {
        state
    }

    /// 启动长连接与自动重连主循环（幂等）。
    public func start() {
        guard !isRunning else { return }
        isRunning = true
        stopDueToUnauthorized = false
        consecutiveReplayRecoveries = 0
        runnerTask = Task { [weak self] in
            await self?.runReconnectLoop()
        }
    }

    /// 停止连接、取消心跳与退避循环，进入 `.disconnected` 状态。
    public func stop() async {
        isRunning = false
        backoffSleepTask?.cancel()
        backoffSleepTask = nil
        runnerTask?.cancel()
        runnerTask = nil
        await teardownActiveConnection()
        transitionState(.disconnected)
    }

    /// 立即触发重连（打断当前退避休眠或主动关闭现存连接重新推进 `send_epoch`）。
    public func reconnectNow() async {
        stopDueToUnauthorized = false
        consecutiveReplayRecoveries = 0
        if !isRunning {
            start()
            return
        }
        backoffSleepTask?.cancel()
        backoffSleepTask = nil
        await teardownActiveConnection()
    }

    /// 登记需要断线自动补帧的活跃会话与最新序号 `lastSeq`。
    public func trackActiveSession(sessionId: String, lastSeq: UInt64) {
        let existing = activeSessions[sessionId] ?? 0
        activeSessions[sessionId] = max(existing, lastSeq)
    }

    /// 移除不再需要自动补帧的会话。
    public func untrackActiveSession(sessionId: String) {
        activeSessions.removeValue(forKey: sessionId)
    }

    /// 加密并发送一条内层业务信封。
    public func send(_ envelope: InnerEnvelope) async throws {
        guard let connection = activeConnection else {
            throw PipiNetworkError.transportDisconnected
        }
        let outer = try await e2eeSession.sealInner(envelope)
        let data = try encoder.encode(outer)
        guard let text = String(data: data, encoding: .utf8) else {
            throw PipiNetworkError.invalidResponse("外层 E2EE JSON 编码失败")
        }
        try await connection.sendText(text)
    }
}
