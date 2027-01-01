import Foundation
import OSLog
import PipiNetwork
import PipiProtocol
import PipiStorage

extension WorkspaceCoordinator {
    /// 消费单台宿主机传输层发出的事件并更新工作台状态机。
    public func handleTransportEvent(_ event: TransportEvent, for hostId: String) async {
        start()
        switch event {
        case let .stateChanged(newState):
            connectionStatesByHostId[hostId] = newState
            switch newState {
            case .hostOffline, .unauthorized:
                failPendingReplies(for: hostId, error: .hostDisconnected(hostId: hostId))
                failConnectionWaiters(for: hostId, error: .hostDisconnected(hostId: hostId))
                clearInitialSyncingForHost(hostId)
            case .disconnected, .reconnecting:
                failPendingReplies(for: hostId, error: .hostDisconnected(hostId: hostId))
                clearInitialSyncingForHost(hostId)
            case .connected:
                resolveConnectionWaiters(for: hostId)
            case .connecting:
                break
            }

        case let .controlError(frame):
            if frame.errorCode == .hostOffline || frame.errorCode == .unauthorized {
                failPendingReplies(for: hostId, error: .hostDisconnected(hostId: hostId))
                failConnectionWaiters(for: hostId, error: .hostDisconnected(hostId: hostId))
            }

        case let .innerMessage(inner):
            await handleInnerMessage(inner, for: hostId)

        case .epochUpdated, .decryptRejected:
            break
        }
    }

    /// 强制刷出 `DeltaCoalescer` 缓冲（供测试或页面离场使用）。
    public func flushPendingDeltas() async {
        await coalescer.flushAll()
        if !streamsByKey.isEmpty {
            publishSnapshot()
        }
    }

    // MARK: - 内层业务信封路由

    private func handleInnerMessage(_ inner: InnerEnvelope, for hostId: String) async {
        switch inner.type {
        case .hostStatus:
            await handleHostStatus(inner, for: hostId)
        case .sessionSnapshot:
            await handleSessionSnapshot(inner, for: hostId)
        case .sessionUpdated:
            await handleSessionUpdated(inner, for: hostId)
        case .sessionEvent:
            await handleSessionEvent(inner, for: hostId)
        case .sessionEventsPage:
            handleSessionEventsPage(inner, for: hostId)
        case .sessionUIRequest:
            handleUIRequest(inner, for: hostId)
        default:
            await handleReviewOrControlMessage(inner, for: hostId)
        }
    }

    private func handleReviewOrControlMessage(_ inner: InnerEnvelope, for hostId: String) async {
        switch inner.type {
        case .plannotatorOpened:
            handlePlannotatorOpened(inner, for: hostId)
        case .plannotatorClosed:
            handlePlannotatorClosed(inner, for: hostId)
        case .reviewDetail:
            handleReviewDetail(inner)
        case .ack:
            handleAck(inner)
        case .error:
            await handleError(inner, for: hostId)
        default:
            break
        }
    }

    private func handleHostStatus(_ inner: InnerEnvelope, for hostId: String) async {
        guard let payload = try? inner.decodePayload(HostStatusPayload.self) else {
            Self.logger.warning("failed to decode host.status payload")
            return
        }
        capabilitiesByHostId[hostId] = HostCapabilities(payload: payload, updatedAtMs: inner.timestampMs)
        if hostNameById[hostId] == nil || hostNameById[hostId]?.isEmpty == true {
            hostNameById[hostId] = payload.hostName
        }
        connectionStatesByHostId[hostId] = .connected
        resolveConnectionWaiters(for: hostId)
        publishSnapshot()

        // 按交接规范：收到 host.status 后立即向该主机拉取 session.list 全量快照
        Task { [weak self] in
            await self?.requestSessionList(for: hostId)
        }
    }

    private func handleSessionSnapshot(_ inner: InnerEnvelope, for hostId: String) async {
        guard let payload = try? inner.decodePayload(SessionSnapshotPayload.self) else {
            Self.logger.warning("failed to decode session.snapshot payload")
            return
        }
        let hostName = resolvedHostName(for: hostId)

        // 1. 仅替换该主机的会话列表（保留各会话已加载的流状态）
        let oldKeys = sessionsByKey.keys.filter { $0.hostId == hostId }
        for key in oldKeys {
            sessionsByKey.removeValue(forKey: key)
        }
        var activeSessionIds = Set<String>()
        for summary in payload.sessions {
            let key = SessionKey(hostId: hostId, sessionId: summary.sessionId)
            sessionsByKey[key] = summary
            finalizeStaleStreamingIfCaughtUp(for: key, summary: summary)
            if summary.state != .closed {
                activeSessionIds.insert(summary.sessionId)
            }
        }

        // 2. 替换该主机的活跃 Plannotator 待审列表（含 sessionId == nil 独立审批）
        reviewsByCompositeId = reviewsByCompositeId.filter { $0.value.hostId != hostId }
        for review in payload.reviews {
            let item = PendingReviewItem(hostId: hostId, hostName: hostName, review: review)
            reviewsByCompositeId[item.id] = item
        }

        // 3. 清理该主机上已不存在或不再等待 UI 回复的陈旧阻塞弹窗
        uiRequestsByCompositeId = uiRequestsByCompositeId.filter { _, item in
            guard item.hostId == hostId else { return true }
            guard activeSessionIds.contains(item.sessionId) else { return false }
            let key = SessionKey(hostId: hostId, sessionId: item.sessionId)
            if let summary = sessionsByKey[key],
               let pendingId = summary.pendingUIRequestId {
                return pendingId == item.request.requestId
            }
            return false
        }

        await sessionCacheStore.saveSessions(payload.sessions, for: hostId)
        publishSnapshot()
    }

    private func handleSessionUpdated(_ inner: InnerEnvelope, for hostId: String) async {
        guard let summary = try? inner.decodePayload(SessionSummary.self) else {
            Self.logger.warning("failed to decode session.updated payload")
            return
        }
        let key = SessionKey(hostId: hostId, sessionId: summary.sessionId)
        sessionsByKey[key] = summary
        finalizeStaleStreamingIfCaughtUp(for: key, summary: summary)

        if summary.pendingUIRequestId == nil || summary.state == .closed {
            uiRequestsByCompositeId = uiRequestsByCompositeId.filter { $0.value.sessionKey != key }
        }

        if summary.latestSeq == 0,
           streamsByKey[key]?.isInitialSyncing == true,
           !pendingAttachReplyIds.values.contains(key) {
            clearInitialSyncing(for: key, markCompleted: true)
        }

        await sessionCacheStore.upsertSession(summary, for: hostId)
        publishSnapshot()
    }

    private func handleSessionEvent(_ inner: InnerEnvelope, for hostId: String) async {
        guard let sessionId = inner.sessionId,
              !sessionId.isEmpty,
              let payload = try? inner.decodePayload(SessionEventPayload.self)
        else {
            Self.logger.warning("failed to decode session.event payload")
            return
        }
        let key = SessionKey(hostId: hostId, sessionId: sessionId)
        let timestampMs = payload.timestampMs ?? inner.timestampMs
        await coalescer.push(key: key, payload: payload, timestampMs: timestampMs)
    }

    private func handleSessionEventsPage(_ inner: InnerEnvelope, for hostId: String) {
        guard let page = try? inner.decodePayload(SessionEventsPagePayload.self) else {
            Self.logger.warning("failed to decode session.events_page payload")
            return
        }
        if let replyTo = page.replyTo, !replyTo.isEmpty {
            resolvePendingReply(messageId: replyTo, envelope: inner)
            return
        }
        guard let sessionId = inner.sessionId, !sessionId.isEmpty else {
            return
        }
        let key = SessionKey(hostId: hostId, sessionId: sessionId)
        attachSettleTasks.removeValue(forKey: key)?.cancel()
        var state = streamsByKey[key] ?? SessionStreamState(key: key, isAttached: attachedSessionKey == key)
        SessionStreamReducer.prependHistoryPage(page, fallbackTimestampMs: inner.timestampMs, to: &state)
        streamsByKey[key] = state
        if let summary = sessionsByKey[key] {
            finalizeStaleStreamingIfCaughtUp(for: key, summary: summary)
        }
        publishSnapshot()
    }

    private func handleUIRequest(_ inner: InnerEnvelope, for hostId: String) {
        guard let sessionId = inner.sessionId,
              !sessionId.isEmpty,
              let payload = try? inner.decodePayload(SessionUIRequestPayload.self)
        else {
            Self.logger.warning("failed to decode session.ui_request payload")
            return
        }
        let key = SessionKey(hostId: hostId, sessionId: sessionId)
        let projectName = sessionsByKey[key]?.projectName ?? sessionId
        let item = PendingUIRequestItem(
            hostId: hostId,
            hostName: resolvedHostName(for: hostId),
            sessionId: sessionId,
            projectName: projectName,
            request: payload,
            receivedAtMs: inner.timestampMs > 0 ? inner.timestampMs : nowProvider()
        )
        uiRequestsByCompositeId[item.id] = item
        publishSnapshot()
    }

    private func handlePlannotatorOpened(_ inner: InnerEnvelope, for hostId: String) {
        guard let payload = try? inner.decodePayload(PlannotatorOpenedPayload.self) else {
            Self.logger.warning("failed to decode plannotator.opened payload")
            return
        }
        let item = PendingReviewItem(
            hostId: hostId,
            hostName: resolvedHostName(for: hostId),
            review: payload
        )
        reviewsByCompositeId[item.id] = item
        publishSnapshot()
    }

    private func handlePlannotatorClosed(_ inner: InnerEnvelope, for hostId: String) {
        guard let payload = try? inner.decodePayload(PlannotatorClosedPayload.self) else {
            Self.logger.warning("failed to decode plannotator.closed payload")
            return
        }
        let compositeId = "\(hostId)::\(payload.reviewId)"
        reviewsByCompositeId.removeValue(forKey: compositeId)
        lastClosedReview = ClosedReviewEvent(
            hostId: hostId,
            reviewId: payload.reviewId,
            closedAt: payload.closedAt
        )
        publishSnapshot()
    }

    private func handleReviewDetail(_ inner: InnerEnvelope) {
        guard let detail = try? inner.decodePayload(ReviewDetailPayload.self) else {
            Self.logger.warning("failed to decode review.detail payload")
            return
        }
        resolvePendingReply(messageId: detail.replyTo, envelope: inner)
    }

    private func handleAck(_ inner: InnerEnvelope) {
        guard let ack = try? inner.decodePayload(AckPayload.self) else { return }
        if let attachedKey = pendingAttachReplyIds.removeValue(forKey: ack.replyTo) {
            handleAttachAck(for: attachedKey)
        }
        resolvePendingReply(messageId: ack.replyTo, envelope: inner)
    }

    private func handleAttachAck(for key: SessionKey) {
        attachSettleTasks.removeValue(forKey: key)?.cancel()
        guard let stream = streamsByKey[key], stream.isInitialSyncing else { return }

        if !stream.messages.isEmpty || sessionsByKey[key]?.latestSeq == 0 {
            clearInitialSyncing(for: key, markCompleted: true)
            return
        }

        let delay = attachSettleTimeout
        attachSettleTasks[key] = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.finishInitialSyncAfterSettle(for: key)
        }
    }

    private func finishInitialSyncAfterSettle(for key: SessionKey) {
        attachSettleTasks.removeValue(forKey: key)
        clearInitialSyncing(for: key, markCompleted: true)
    }

    func canExpectAttachSync(for hostId: String) -> Bool {
        guard transportsByHostId[hostId] != nil else { return false }
        switch connectionStatesByHostId[hostId] {
        case .hostOffline, .disconnected, .unauthorized:
            return false
        case .connected, .connecting, .reconnecting, nil:
            return true
        }
    }

    func clearInitialSyncing(for key: SessionKey, markCompleted: Bool) {
        attachSettleTasks.removeValue(forKey: key)?.cancel()
        pendingAttachReplyIds = pendingAttachReplyIds.filter { $0.value != key }
        guard var state = streamsByKey[key] else { return }
        let didChange = state.isInitialSyncing || (markCompleted && !state.hasCompletedInitialSync)
        state.isInitialSyncing = false
        if markCompleted {
            state.hasCompletedInitialSync = true
        }
        streamsByKey[key] = state
        if didChange {
            publishSnapshot()
        }
    }

    private func clearInitialSyncingForHost(_ hostId: String) {
        pendingAttachReplyIds = pendingAttachReplyIds.filter { $0.value.hostId != hostId }
        var didChange = false
        for (key, var state) in streamsByKey where key.hostId == hostId {
            attachSettleTasks.removeValue(forKey: key)?.cancel()
            if state.isInitialSyncing {
                state.isInitialSyncing = false
                streamsByKey[key] = state
                didChange = true
            }
        }
        if didChange {
            publishSnapshot()
        }
    }

    private func handleError(_ inner: InnerEnvelope, for hostId: String) async {
        guard let errorPayload = try? inner.decodePayload(ErrorPayload.self) else { return }

        if errorPayload.code == .snapshotRequired, let sessionId = inner.sessionId {
            let key = SessionKey(hostId: hostId, sessionId: sessionId)
            var streamState = streamsByKey[key] ?? SessionStreamState(key: key)
            let earliestSeq = errorPayload.details?["earliestSeq"]?.intValue.map(UInt64.init)
            SessionStreamReducer.applySnapshotRequired(earliestSeq: earliestSeq, to: &streamState)
            streamsByKey[key] = streamState
            lastGapResyncSeqByKey.removeValue(forKey: key)
            publishSnapshot()
        }

        if errorPayload.code == .sessionNotFound, let sessionId = inner.sessionId {
            let key = SessionKey(hostId: hostId, sessionId: sessionId)
            sessionsByKey.removeValue(forKey: key)
            uiRequestsByCompositeId = uiRequestsByCompositeId.filter { $0.value.sessionKey != key }
            await sessionCacheStore.removeSession(sessionId: sessionId, for: hostId)
            publishSnapshot()
        }

        if let replyTo = errorPayload.replyTo, !replyTo.isEmpty {
            if let attachedKey = pendingAttachReplyIds.removeValue(forKey: replyTo) {
                clearInitialSyncing(for: attachedKey, markCompleted: true)
            }
            failPendingReply(
                messageId: replyTo,
                error: WorkspaceCoordinatorError.protocolError(
                    code: errorPayload.code,
                    message: errorPayload.message
                )
            )
        }
    }

    // MARK: - DeltaCoalescer 消费与序号缺口补帧

    func applyCoalescedUpdate(_ update: CoalescedSessionUpdate) async {
        let key: SessionKey
        let outcome: StreamReductionOutcome

        switch update {
        case let .deltaBatch(batch):
            key = batch.key
            var state = streamsByKey[key] ?? SessionStreamState(key: key, isAttached: attachedSessionKey == key)
            outcome = SessionStreamReducer.applyDeltaBatch(batch, to: &state)
            streamsByKey[key] = state

        case let .event(eventKey, payload, timestampMs):
            key = eventKey
            var state = streamsByKey[key] ?? SessionStreamState(key: key, isAttached: attachedSessionKey == key)
            outcome = SessionStreamReducer.applyEvent(payload, timestampMs: timestampMs, to: &state)
            streamsByKey[key] = state
        }

        switch outcome {
        case let .applied(lastSeq):
            lastGapResyncSeqByKey.removeValue(forKey: key)
            attachSettleTasks.removeValue(forKey: key)?.cancel()
            pendingAttachReplyIds = pendingAttachReplyIds.filter { $0.value != key }
            if let summary = sessionsByKey[key] {
                finalizeStaleStreamingIfCaughtUp(for: key, summary: summary)
            }
            if attachedSessionKey == key, let transport = transportsByHostId[key.hostId] {
                await transport.trackActiveSession(sessionId: key.sessionId, lastSeq: lastSeq)
            }
            scheduleStreamSnapshotPublish()

        case .duplicate:
            break

        case let .gapDetected(_, receivedSeq):
            let currentSeq = streamsByKey[key]?.lastAppliedSeq ?? 0
            publishSnapshot()
            guard lastGapResyncSeqByKey[key] != currentSeq else { return }
            lastGapResyncSeqByKey[key] = currentSeq
            Self.logger.info(
                "sequence gap detected for session (expected \(currentSeq + 1), got \(receivedSeq)); requesting attach resync"
            )
            if let transport = transportsByHostId[key.hostId] {
                let envelope = try? InnerEnvelope.make(
                    type: .sessionAttach,
                    sessionId: key.sessionId,
                    payload: SessionAttachPayload(lastSeq: currentSeq)
                )
                if let envelope {
                    Task {
                        try? await transport.send(envelope)
                    }
                }
            }
        }
    }

    private func resolvedHostName(for hostId: String) -> String {
        if let name = hostNameById[hostId], !name.isEmpty {
            return name
        }
        if let name = capabilitiesByHostId[hostId]?.hostName, !name.isEmpty {
            return name
        }
        return hostId
    }

    func publishSnapshot() {
        scheduledPublishTask?.cancel()
        scheduledPublishTask = nil
        updatesContinuation.yield(snapshot())
    }

    /// 对高频流式/进场回放事件做 16ms 单帧微批合并，避免连闪数十次 UI 刷新。
    func scheduleStreamSnapshotPublish() {
        guard scheduledPublishTask == nil else { return }
        scheduledPublishTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(16))
            } catch {
                return
            }
            await self?.flushScheduledSnapshotPublish()
        }
    }

    private func flushScheduledSnapshotPublish() {
        guard scheduledPublishTask != nil else { return }
        scheduledPublishTask = nil
        updatesContinuation.yield(snapshot())
    }

    private func finalizeStaleStreamingIfCaughtUp(for key: SessionKey, summary: SessionSummary) {
        guard summary.state == .idle || summary.state == .closed || summary.state == .error,
              summary.latestSeq > 0,
              var stream = streamsByKey[key],
              stream.lastAppliedSeq == summary.latestSeq
        else { return }
        var changed = false
        for idx in stream.messages.indices {
            let msg = stream.messages[idx]
            if msg.isStreaming || msg.tools.contains(where: { $0.status == .running }) {
                stream.messages[idx].finalizeStreaming()
                changed = true
            }
        }
        if changed {
            streamsByKey[key] = stream
        }
    }

    func expirePendingReply(messageId: String, action: String) {
        failPendingReply(messageId: messageId, error: WorkspaceCoordinatorError.requestTimedOut(action: action))
    }
}
