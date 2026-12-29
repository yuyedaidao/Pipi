import Foundation
import OSLog
import PipiNetwork
import PipiProtocol
import PipiStorage

/// 工作台运行时错误（强类型映射协议错误码与本地校验失败）。
public enum WorkspaceCoordinatorError: Error, Sendable, Equatable, LocalizedError {
    case hostDisconnected(hostId: String)
    case rootNotAllowed(cwd: String)
    case requestTimedOut(action: String)
    case invalidAck(String)
    case protocolError(code: PipiErrorCode, message: String)
    case uiRequestExpired
    case emptyMessage

    public var errorDescription: String? {
        switch self {
        case .hostDisconnected:
            return PipiErrorCode.hostOffline.localizedRecoveryHint
        case .rootNotAllowed:
            return PipiErrorCode.cwdNotAllowed.localizedRecoveryHint
        case let .requestTimedOut(action):
            return "\(action)超时，请检查宿主机连接状态后重试。"
        case let .invalidAck(detail):
            return "宿主机返回格式异常：\(detail)"
        case let .protocolError(code, message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return code.localizedRecoveryHint
            }
            return "\(code.localizedRecoveryHint)（\(trimmed)）"
        case .uiRequestExpired:
            return PipiErrorCode.uiRequestExpired.localizedRecoveryHint
        case .emptyMessage:
            return "请输入指令内容。"
        }
    }
}

/// 跨主机工作台与流式会话协调器（Swift 6 `actor`，零 UI 依赖，100% 单元测试覆盖）。
///
/// 职责边界：
/// - 消费来自多台宿主机的 `TransportEvent`，按 `(hostId, sessionId)` 严格隔离状态；
/// - 收到 `host.status` 后自动拉取 `session.list` 并对齐 `session.snapshot`；
/// - 经由 `DeltaCoalescer`（33ms）与 `SessionStreamReducer` 保序驱动流式消息、去重与缺口补帧；
/// - 协调 `session.create` / `attach` / `detach` / `prompt` / `steer` / `abort` / `ui_response` 的 `replyTo` 确认闭环；
/// - 与 `DraftStore` 联动保证发送失败保留草稿、发送成功清理草稿。
public actor WorkspaceCoordinator {
    static let logger = Logger(subsystem: PipiProtocolConstants.bundleID, category: "WorkspaceCoordinator")

    struct PendingReply {
        let hostId: String
        let continuation: CheckedContinuation<InnerEnvelope, any Error>
        let timeoutTask: Task<Void, Never>
    }

    struct ConnectionWaiter {
        let hostId: String
        let continuation: CheckedContinuation<Void, any Error>
        let timeoutTask: Task<Void, Never>
    }

    public nonisolated let updates: AsyncStream<WorkspaceSnapshot>

    let coalescer: DeltaCoalescer
    let draftStore: DraftStore
    let sessionCacheStore: SessionCacheStore
    let requestTimeout: Duration
    let attachSettleTimeout: Duration
    let nowProvider: @Sendable () -> Int64

    private let updatesContinuation: AsyncStream<WorkspaceSnapshot>.Continuation
    private var coalescerConsumerTask: Task<Void, Never>?

    var transportsByHostId: [String: any RemoteTransport] = [:]
    var connectionStatesByHostId: [String: TransportConnectionState] = [:]
    var hostNameById: [String: String] = [:]
    var capabilitiesByHostId: [String: HostCapabilities] = [:]
    var sessionsByKey: [SessionKey: SessionSummary] = [:]
    var reviewsByCompositeId: [String: PendingReviewItem] = [:]
    var uiRequestsByCompositeId: [String: PendingUIRequestItem] = [:]
    var streamsByKey: [SessionKey: SessionStreamState] = [:]
    var attachedSessionKey: SessionKey?
    var lastClosedReview: ClosedReviewEvent?
    var pendingReplies: [String: PendingReply] = [:]
    var connectionWaiters: [UUID: ConnectionWaiter] = [:]
    var lastGapResyncSeqByKey: [SessionKey: UInt64] = [:]
    var pendingAttachReplyIds: [String: SessionKey] = [:]
    var attachSettleTasks: [SessionKey: Task<Void, Never>] = [:]

    public init(
        coalescer: DeltaCoalescer = DeltaCoalescer(interval: .milliseconds(33)),
        draftStore: DraftStore = DraftStore(),
        sessionCacheStore: SessionCacheStore = SessionCacheStore.inMemory(),
        requestTimeout: Duration = .seconds(15),
        attachSettleTimeout: Duration = .milliseconds(600),
        nowProvider: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.coalescer = coalescer
        self.draftStore = draftStore
        self.sessionCacheStore = sessionCacheStore
        self.requestTimeout = requestTimeout
        self.attachSettleTimeout = attachSettleTimeout
        self.nowProvider = nowProvider

        let pair = AsyncStream.makeStream(of: WorkspaceSnapshot.self)
        updates = pair.stream
        updatesContinuation = pair.continuation
    }

    deinit {
        coalescerConsumerTask?.cancel()
        updatesContinuation.finish()
    }

    /// 启动内部 `DeltaCoalescer` 消费者（幂等）。
    public func start() {
        guard coalescerConsumerTask == nil else { return }
        let stream = coalescer.updates
        coalescerConsumerTask = Task { [weak self] in
            for await update in stream {
                await self?.applyCoalescedUpdate(update)
            }
        }
    }

    /// 优雅停止协调器、结束挂起请求并释放后台任务。
    public func stop() async {
        coalescerConsumerTask?.cancel()
        coalescerConsumerTask = nil
        await coalescer.finish()
        let replyIds = Array(pendingReplies.keys)
        for replyId in replyIds {
            if let pending = pendingReplies.removeValue(forKey: replyId) {
                pending.timeoutTask.cancel()
                pending.continuation.resume(
                    throwing: WorkspaceCoordinatorError.hostDisconnected(hostId: pending.hostId)
                )
            }
        }
        for task in attachSettleTasks.values {
            task.cancel()
        }
        attachSettleTasks.removeAll()
        pendingAttachReplyIds.removeAll()
        failAllConnectionWaiters()
        updatesContinuation.finish()
    }

    /// 注册或更新某台宿主机的传输实例与显示名。
    public func registerTransport(
        _ transport: any RemoteTransport,
        for hostId: String,
        hostName: String
    ) {
        start()
        transportsByHostId[hostId] = transport
        hostNameById[hostId] = hostName
        syncHostDisplayNames(hostId: hostId, hostName: hostName)
        publishSnapshot()
    }

    /// 更新主机本地重命名后的显示名称。
    public func updateHostName(_ hostName: String, for hostId: String) {
        hostNameById[hostId] = hostName
        syncHostDisplayNames(hostId: hostId, hostName: hostName)
        publishSnapshot()
    }

    /// 冷启动从本地缓存恢复各已知主机的会话摘要，供主机离线时立即可浏览上次同步列表。
    public func bootstrapSessionCache(for hostIds: Set<String>) async {
        guard !hostIds.isEmpty else { return }
        let cached = await sessionCacheStore.loadAll()
        var didChange = false
        for (hostId, summaries) in cached where hostIds.contains(hostId) {
            for summary in summaries {
                let key = SessionKey(hostId: hostId, sessionId: summary.sessionId)
                if sessionsByKey[key] == nil {
                    sessionsByKey[key] = summary
                    didChange = true
                }
            }
        }
        if didChange {
            publishSnapshot()
        }
    }

    /// 注销已解绑主机并彻底清理其会话、待审项、流状态、挂起请求、会话缓存与离线草稿。
    public func unregisterHost(_ hostId: String) async {
        transportsByHostId.removeValue(forKey: hostId)
        connectionStatesByHostId.removeValue(forKey: hostId)
        hostNameById.removeValue(forKey: hostId)
        capabilitiesByHostId.removeValue(forKey: hostId)

        failPendingReplies(for: hostId, error: .hostDisconnected(hostId: hostId))
        failConnectionWaiters(for: hostId, error: .hostDisconnected(hostId: hostId))

        let hostSessionKeys = sessionsByKey.keys.filter { $0.hostId == hostId }
        for key in hostSessionKeys {
            sessionsByKey.removeValue(forKey: key)
            streamsByKey.removeValue(forKey: key)
            lastGapResyncSeqByKey.removeValue(forKey: key)
            attachSettleTasks.removeValue(forKey: key)?.cancel()
            await coalescer.discard(for: key)
        }
        pendingAttachReplyIds = pendingAttachReplyIds.filter { $0.value.hostId != hostId }
        if attachedSessionKey?.hostId == hostId {
            attachedSessionKey = nil
        }

        reviewsByCompositeId = reviewsByCompositeId.filter { $0.value.hostId != hostId }
        uiRequestsByCompositeId = uiRequestsByCompositeId.filter { $0.value.hostId != hostId }
        await sessionCacheStore.removeHost(hostId)
        _ = await draftStore.removeHostDrafts(hostId: hostId)
        publishSnapshot()
    }

    /// 获取当前工作台状态快照。
    public func snapshot() -> WorkspaceSnapshot {
        WorkspaceSnapshot(
            capabilitiesByHostId: capabilitiesByHostId,
            sessionsByKey: sessionsByKey,
            hostNameById: hostNameById,
            pendingReviews: Array(reviewsByCompositeId.values),
            pendingUIRequests: Array(uiRequestsByCompositeId.values),
            streamsByKey: streamsByKey,
            attachedSessionKey: attachedSessionKey,
            lastClosedReview: lastClosedReview
        )
    }

    /// 手动向指定主机请求一次 `session.list` 全量快照。
    public func requestSessionList(for hostId: String) async {
        guard let transport = transportsByHostId[hostId] else { return }
        do {
            let envelope = try InnerEnvelope.makeEmpty(type: .sessionList)
            try await transport.send(envelope)
        } catch {
            Self.logger.debug("session.list skipped/failed for host \(hostId, privacy: .private)")
        }
    }

    /// 在指定在线主机的白名单目录（或 Scratchpad 随手聊隔离目录）下新建托管会话，等待 `ack.replyTo` 确认后返回唯一 `SessionKey`。
    public func createSession(
        hostId: String,
        cwd: String,
        title: String? = nil,
        mode: SessionMode = .normal,
        scratchpad: Bool = false
    ) async throws -> SessionKey {
        guard let transport = transportsByHostId[hostId] else {
            throw WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)
        }
        let targetCwd: String
        if scratchpad {
            targetCwd = ""
        } else {
            let trimmedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCwd.isEmpty else {
                throw WorkspaceCoordinatorError.rootNotAllowed(cwd: cwd)
            }
            if let capabilities = capabilitiesByHostId[hostId],
               !WorkspaceSnapshot.isPath(trimmedCwd, withinAllowedRoots: capabilities.allowedRoots) {
                throw WorkspaceCoordinatorError.rootNotAllowed(cwd: trimmedCwd)
            }
            targetCwd = trimmedCwd
        }

        let cleanedTitle: String?
        if let rawTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTitle.isEmpty {
            cleanedTitle = rawTitle
        } else {
            cleanedTitle = nil
        }

        let payload = SessionCreatePayload(
            cwd: targetCwd,
            title: cleanedTitle,
            mode: mode,
            scratchpad: scratchpad,
            worktree: WorktreeSpec(enabled: false, branch: nil),
            resumeSessionPath: nil,
            forceConcurrent: false
        )
        let envelope = try InnerEnvelope.make(type: .sessionCreate, payload: payload)
        let ackEnvelope = try await sendAndAwaitReply(
            hostId: hostId,
            envelope: envelope,
            action: "新建会话"
        )
        let ack = try ackEnvelope.decodePayload(AckPayload.self)
        let sessionId = ack.data?.objectValue?["sessionId"]?.stringValue ?? ackEnvelope.sessionId
        guard let sessionId, !sessionId.isEmpty else {
            throw WorkspaceCoordinatorError.invalidAck("session.create ack 缺少 sessionId")
        }

        let key = SessionKey(hostId: hostId, sessionId: sessionId)
        if streamsByKey[key] == nil {
            streamsByKey[key] = SessionStreamState(key: key, isAttached: false)
        }
        await transport.trackActiveSession(sessionId: sessionId, lastSeq: streamsByKey[key]?.lastAppliedSeq ?? 0)
        publishSnapshot()
        return key
    }

    /// 订阅指定会话实时流；如已订阅其他会话则先执行退订。
    public func attachSession(_ key: SessionKey) async {
        start()
        if let current = attachedSessionKey, current != key {
            await detachSession(current)
        }

        attachedSessionKey = key
        var streamState = streamsByKey[key] ?? SessionStreamState(key: key)
        streamState.isAttached = true
        let canExpectAttach = canExpectAttachSync(for: key.hostId)
        let shouldShowInitialSync = canExpectAttach
            && !streamState.hasCompletedInitialSync
            && streamState.messages.isEmpty
        streamState.isInitialSyncing = shouldShowInitialSync
        streamsByKey[key] = streamState
        lastGapResyncSeqByKey.removeValue(forKey: key)
        attachSettleTasks.removeValue(forKey: key)?.cancel()
        publishSnapshot()

        guard let transport = transportsByHostId[key.hostId] else { return }
        await transport.trackActiveSession(sessionId: key.sessionId, lastSeq: streamState.lastAppliedSeq)
        do {
            let envelope = try InnerEnvelope.make(
                type: .sessionAttach,
                sessionId: key.sessionId,
                payload: SessionAttachPayload(lastSeq: streamState.lastAppliedSeq)
            )
            if shouldShowInitialSync {
                pendingAttachReplyIds[envelope.id] = key
            }
            try await transport.send(envelope)
        } catch {
            clearInitialSyncing(for: key, markCompleted: false)
            Self.logger.debug("session.attach deferred until reconnect for \(key.sessionId, privacy: .private)")
        }
    }

    /// 取消订阅指定会话实时流，刷新挂起增量与草稿，避免后台继续接收无用事件。
    public func detachSession(_ key: SessionKey) async {
        await coalescer.flush(for: key)
        attachSettleTasks.removeValue(forKey: key)?.cancel()
        pendingAttachReplyIds = pendingAttachReplyIds.filter { $0.value != key }
        if attachedSessionKey == key {
            attachedSessionKey = nil
        }
        if var streamState = streamsByKey[key] {
            streamState.isAttached = false
            streamState.isInitialSyncing = false
            streamsByKey[key] = streamState
        }
        lastGapResyncSeqByKey.removeValue(forKey: key)
        _ = await draftStore.flushAll()
        publishSnapshot()

        guard let transport = transportsByHostId[key.hostId] else { return }
        await transport.untrackActiveSession(sessionId: key.sessionId)
        do {
            let envelope = try InnerEnvelope.makeEmpty(type: .sessionDetach, sessionId: key.sessionId)
            try await transport.send(envelope)
        } catch {
            Self.logger.debug("session.detach skipped while disconnected for \(key.sessionId, privacy: .private)")
        }
    }

    /// 中止指定会话的当前生成或工具执行。
    public func abortSession(_ key: SessionKey) async throws {
        let envelope = try InnerEnvelope.makeEmpty(type: .sessionAbort, sessionId: key.sessionId)
        _ = try await sendAndAwaitReply(hostId: key.hostId, envelope: envelope, action: "中止任务")
    }

    /// 回复阻塞型 `session.ui_request`，严格路由回原始 `(hostId, sessionId, requestId)`。
    public func respondToUIRequest(
        _ item: PendingUIRequestItem,
        cancelled: Bool,
        value: JSONValue
    ) async throws {
        if item.isExpired(at: nowProvider()) {
            uiRequestsByCompositeId.removeValue(forKey: item.id)
            publishSnapshot()
            throw WorkspaceCoordinatorError.uiRequestExpired
        }

        let payload = SessionUIResponsePayload(
            requestId: item.request.requestId,
            cancelled: cancelled,
            value: value
        )
        let envelope = try InnerEnvelope.make(
            type: .sessionUIResponse,
            sessionId: item.sessionId,
            payload: payload
        )

        do {
            _ = try await sendAndAwaitReply(
                hostId: item.hostId,
                envelope: envelope,
                action: "回复交互弹窗"
            )
            uiRequestsByCompositeId.removeValue(forKey: item.id)
            publishSnapshot()
        } catch let WorkspaceCoordinatorError.protocolError(code, message) where code == .uiRequestExpired {
            uiRequestsByCompositeId.removeValue(forKey: item.id)
            publishSnapshot()
            throw WorkspaceCoordinatorError.protocolError(code: code, message: message)
        }
    }

    /// 清理已超时的阻塞型 UI 请求。
    public func pruneExpiredUIRequests(nowMs: Int64? = nil) {
        let referenceNow = nowMs ?? nowProvider()
        let beforeCount = uiRequestsByCompositeId.count
        uiRequestsByCompositeId = uiRequestsByCompositeId.filter { !$0.value.isExpired(at: referenceNow) }
        if uiRequestsByCompositeId.count != beforeCount {
            publishSnapshot()
        }
    }
}

extension WorkspaceCoordinator {
    // MARK: - 内部请求/回复跟踪

    func sendAndAwaitReply(
        hostId: String,
        envelope: InnerEnvelope,
        action: String
    ) async throws -> InnerEnvelope {
        guard let transport = transportsByHostId[hostId] else {
            throw WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)
        }
        let messageId = envelope.id
        let timeout = requestTimeout

        return try await withCheckedThrowingContinuation { continuation in
            let timeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return
                }
                await self?.expirePendingReply(messageId: messageId, action: action)
            }
            pendingReplies[messageId] = PendingReply(
                hostId: hostId,
                continuation: continuation,
                timeoutTask: timeoutTask
            )
            Task { [weak self] in
                do {
                    try await transport.send(envelope)
                } catch {
                    await self?.failPendingReply(
                        messageId: messageId,
                        error: WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)
                    )
                }
            }
        }
    }

    func resolvePendingReply(messageId: String, envelope: InnerEnvelope) {
        guard let pending = pendingReplies.removeValue(forKey: messageId) else { return }
        pending.timeoutTask.cancel()
        pending.continuation.resume(returning: envelope)
    }

    func failPendingReply(messageId: String, error: any Error) {
        guard let pending = pendingReplies.removeValue(forKey: messageId) else { return }
        pending.timeoutTask.cancel()
        pending.continuation.resume(throwing: error)
    }

    func failPendingReplies(for hostId: String, error: WorkspaceCoordinatorError) {
        let matchingIds = pendingReplies.compactMap { $0.value.hostId == hostId ? $0.key : nil }
        for messageId in matchingIds {
            failPendingReply(messageId: messageId, error: error)
        }
    }

    func expirePendingReply(messageId: String, action: String) {
        failPendingReply(messageId: messageId, error: WorkspaceCoordinatorError.requestTimedOut(action: action))
    }

    func publishSnapshot() {
        updatesContinuation.yield(snapshot())
    }
}
