import Foundation
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage
import Testing

private actor M2MockTransport: RemoteTransport {
    nonisolated let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation

    private(set) var state: TransportConnectionState = .connected
    private(set) var sentEnvelopes: [InnerEnvelope] = []
    private var shouldFailSend = false
    private var onSendHook: (@Sendable (InnerEnvelope) async -> Void)?

    init() {
        let pair = AsyncStream.makeStream(of: TransportEvent.self)
        events = pair.stream
        continuation = pair.continuation
    }

    func setShouldFailSend(_ fail: Bool) { shouldFailSend = fail }
    func setOnSend(_ hook: (@Sendable (InnerEnvelope) async -> Void)?) { onSendHook = hook }

    func start() async {}
    func stop() async { state = .disconnected }
    func reconnectNow() async {}

    func send(_ envelope: InnerEnvelope) async throws {
        if shouldFailSend || state != .connected {
            throw PipiNetworkError.transportDisconnected
        }
        sentEnvelopes.append(envelope)
        if let hook = onSendHook {
            await hook(envelope)
        }
    }

    func trackActiveSession(sessionId: String, lastSeq: UInt64) async {}
    func untrackActiveSession(sessionId: String) async {}
    func currentState() async -> TransportConnectionState { state }
}

@Suite("M2-03 Plan-Only、follow_up 排队追问与会话向上分页测试")
struct M2InteractionAndPaginationTests {
    @Test("createSession 支持透传 plan_only 模式；sendMessage 在运行态按 follow_up / steer 分发并保护草稿")
    func planOnlyCreationAndFollowUpDelivery() async throws {
        let hostId = "host-m2"
        let sessionId = "sess_m2"
        let key = SessionKey(hostId: hostId, sessionId: sessionId)

        let transport = M2MockTransport()
        let draftStore = DraftStore.inMemory(debounceInterval: .milliseconds(10))
        let coordinator = WorkspaceCoordinator(
            coalescer: DeltaCoalescer(interval: .milliseconds(10)),
            draftStore: draftStore,
            requestTimeout: .seconds(2)
        )
        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook-Pro")
        await transport.setOnSend { outgoing in
            guard outgoing.type == .sessionCreate || outgoing.type == .sessionFollowUp
                || outgoing.type == .sessionSteer || outgoing.type == .sessionPrompt
            else {
                return
            }
            let ack = try? InnerEnvelope.make(
                type: .ack,
                sessionId: outgoing.type == .sessionCreate ? sessionId : outgoing.sessionId,
                payload: AckPayload(
                    replyTo: outgoing.id,
                    data: outgoing.type == .sessionCreate ? .object(["sessionId": .string(sessionId)]) : nil
                )
            )
            if let ack {
                await coordinator.handleTransportEvent(.innerMessage(ack), for: hostId)
            }
        }

        let created = try await coordinator.createSession(
            hostId: hostId,
            cwd: "/Users/wyq/Work/Pipi",
            title: "安全审查",
            mode: .planOnly
        )
        #expect(created == key)
        let createSent = try #require(await transport.sentEnvelopes.first(where: { $0.type == .sessionCreate }))
        #expect(try createSent.decodePayload(SessionCreatePayload.self).mode == .planOnly)

        // 空闲态即使传 followUp 也应发 session.prompt
        let idleSummary = SessionSummary(
            sessionId: sessionId, provider: "pi-rpc", source: .rpc, mode: .planOnly,
            cwd: "/Users/wyq/Work/Pipi", worktreePath: nil, projectName: "Pipi", title: "安全审查",
            state: .idle, latestSeq: 0, pendingReviewId: nil, pendingUIRequestId: nil, updatedAt: 100
        )
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(type: .sessionUpdated, sessionId: sessionId, payload: idleSummary)),
            for: hostId
        )
        try await coordinator.sendMessage(for: key, text: "先分析风险", runningDelivery: .followUp)
        #expect(await transport.sentEnvelopes.last?.type == .sessionPrompt)

        // 运行态切 follow_up 发 session.follow_up，切 steer 发 session.steer
        let runningSummary = SessionSummary(
            sessionId: sessionId, provider: "pi-rpc", source: .rpc, mode: .planOnly,
            cwd: "/Users/wyq/Work/Pipi", worktreePath: nil, projectName: "Pipi", title: "安全审查",
            state: .running, latestSeq: 1, pendingReviewId: nil, pendingUIRequestId: nil, updatedAt: 200
        )
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(type: .sessionUpdated, sessionId: sessionId, payload: runningSummary)),
            for: hostId
        )
        try await coordinator.sendMessage(for: key, text: "跑完后补测试", runningDelivery: .followUp)
        let followSent = try #require(await transport.sentEnvelopes.last)
        #expect(followSent.type == .sessionFollowUp)
        #expect(try followSent.decodePayload(SessionFollowUpPayload.self).text == "跑完后补测试")

        try await coordinator.sendMessage(for: key, text: "立刻聚焦鉴权", runningDelivery: .steer)
        #expect(await transport.sentEnvelopes.last?.type == .sessionSteer)

        // 离线失败保留草稿
        await transport.setShouldFailSend(true)
        await #expect(throws: WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)) {
            try await coordinator.sendMessage(for: key, text: "别丢排队草稿", runningDelivery: .followUp)
        }
        #expect(await draftStore.load(key: DraftKey(hostId: hostId, sessionId: sessionId)) == "别丢排队草稿")

        await coordinator.stop()
    }

    @Test("SessionStreamReducer.prependHistoryPage 合并跨页未闭合回复并保持既有首条消息 id 稳定")
    func prependHistoryPageBoundaryMerge() throws {
        let key = SessionKey(hostId: "h1", sessionId: "s1")
        var state = SessionStreamState(key: key)

        // 先加载较新的事件 seq 10..11（turn_02 後半段）
        let ev10 = SessionEventPayload(seq: 10, kind: "text_delta", turnId: "turn_02", timestampMs: 2010, data: .object(["delta": .string("后半段")]))
        let ev11 = SessionEventPayload(seq: 11, kind: "turn_end", turnId: "turn_02", timestampMs: 2011, data: .object(["stopReason": .string("end_turn")]))
        SessionStreamReducer.applyEvent(ev10, timestampMs: 2010, to: &state)
        SessionStreamReducer.applyEvent(ev11, timestampMs: 2011, to: &state)

        let originalFirstId = try #require(state.messages.first?.id)
        let originalFirstAnchorId = try #require(state.messages.first?.firstAnchorId)
        #expect(state.earliestLoadedSeq == 10)
        #expect(state.hasMoreHistory)
        #expect(state.prependGeneration == 0)

        // 前置历史页 seq 7..9（包含重复 seq 10 应自动忽略，且 seq 9 与 seq 10 属同 turn 应无缝合并）
        let page = SessionEventsPagePayload(
            replyTo: "req_1",
            events: [
                SessionEventPayload(seq: 7, kind: "user_message", turnId: "turn_01", timestampMs: 1007, data: .object(["text": .string("第一问"), "delivery": .string("prompt")])),
                SessionEventPayload(seq: 8, kind: "tool_start", turnId: "turn_02", timestampMs: 1008, data: .object(["toolCallId": .string("t1"), "name": .string("read"), "summary": .string("a.go")])),
                SessionEventPayload(seq: 9, kind: "text_delta", turnId: "turn_02", timestampMs: 1009, data: .object(["delta": .string("前半段-")])),
                SessionEventPayload(seq: 10, kind: "text_delta", turnId: "turn_02", timestampMs: 2010, data: .object(["delta": .string("DUP")])),
            ],
            hasMore: true,
            earliestSeq: 7
        )
        SessionStreamReducer.prependHistoryPage(page, fallbackTimestampMs: 9999, to: &state)

        #expect(state.messages.count == 2)
        #expect(state.messages[0].text == "第一问")
        #expect(state.messages[0].timestampMs == 1007)
        #expect(state.messages[1].id == originalFirstId)
        #expect(state.messages[1].text == "前半段-后半段")
        #expect(state.messages[1].tools.count == 1)
        #expect(state.messages[1].renderEntries.contains(where: { $0.id == originalFirstAnchorId }))
        #expect(state.prependGeneration == 1)
        #expect(state.earliestLoadedSeq == 7)
        #expect(state.hasMoreHistory)

        // 仅同消息前置合并（未新增顶层消息，messages.first?.id 不变）也必须推进 prependGeneration
        var singleAssistantState = SessionStreamState(key: key)
        SessionStreamReducer.applyEvent(ev10, timestampMs: 2010, to: &singleAssistantState)
        SessionStreamReducer.applyEvent(ev11, timestampMs: 2011, to: &singleAssistantState)
        let anchorBefore = try #require(singleAssistantState.messages.first?.firstAnchorId)
        let sameMsgPage = SessionEventsPagePayload(
            replyTo: "req_same",
            events: [
                SessionEventPayload(seq: 8, kind: "tool_start", turnId: "turn_02", timestampMs: 1008, data: .object(["toolCallId": .string("t_prev"), "name": .string("read"), "summary": .string("b.go")])),
                SessionEventPayload(seq: 9, kind: "text_delta", turnId: "turn_02", timestampMs: 1009, data: .object(["delta": .string("早段-")])),
            ],
            hasMore: false,
            earliestSeq: 8
        )
        SessionStreamReducer.prependHistoryPage(sameMsgPage, fallbackTimestampMs: 9999, to: &singleAssistantState)
        #expect(singleAssistantState.messages.count == 1)
        #expect(singleAssistantState.prependGeneration == 1)
        #expect(singleAssistantState.messages[0].renderEntries.contains(where: { $0.id == anchorBefore }))
        #expect(singleAssistantState.messages[0].text == "早段-后半段")

        // 尾页 seq 1..6（hasMore = false）
        let tailPage = SessionEventsPagePayload(replyTo: "req_2", events: [], hasMore: false, earliestSeq: 0)
        SessionStreamReducer.prependHistoryPage(tailPage, fallbackTimestampMs: 9999, to: &state)
        #expect(!state.hasMoreHistory)
        #expect(!state.isLoadingHistory)
    }

    @Test("attachSession 初载同步态防闪烁：空会话按 ack 收口、有历史按首事件收口、离线不阻塞")
    func initialAttachSyncLifecycle() async throws {
        let hostId = "host-sync"
        let emptyKey = SessionKey(hostId: hostId, sessionId: "sess_empty")
        let populatedKey = SessionKey(hostId: hostId, sessionId: "sess_pop")
        let settleKey = SessionKey(hostId: hostId, sessionId: "sess_settle")

        let transport = M2MockTransport()
        let coordinator = WorkspaceCoordinator(
            coalescer: DeltaCoalescer(interval: .milliseconds(10)),
            draftStore: DraftStore.inMemory(),
            requestTimeout: .seconds(2),
            attachSettleTimeout: .milliseconds(60)
        )
        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook-Pro")

        // 预置空会话 summary (latestSeq == 0)
        let emptySummary = SessionSummary(
            sessionId: emptyKey.sessionId, provider: "pi-rpc", source: .rpc, mode: .normal,
            cwd: "/Users/wyq/Work/Pipi", worktreePath: nil, projectName: "Pipi", title: "新会话",
            state: .idle, latestSeq: 0, pendingReviewId: nil, pendingUIRequestId: nil, updatedAt: 100
        )
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(type: .sessionUpdated, sessionId: emptyKey.sessionId, payload: emptySummary)),
            for: hostId
        )

        // 1. 首次 attach 空会话先进入 isInitialSyncing，收到 ack 后立刻收口
        await coordinator.attachSession(emptyKey)
        #expect(await coordinator.snapshot().streamsByKey[emptyKey]?.isInitialSyncing == true)
        let attachEnv1 = try #require(await transport.sentEnvelopes.last(where: { $0.type == .sessionAttach }))
        let ack1 = try InnerEnvelope.make(type: .ack, sessionId: emptyKey.sessionId, payload: AckPayload(replyTo: attachEnv1.id))
        await coordinator.handleTransportEvent(.innerMessage(ack1), for: hostId)
        #expect(await coordinator.snapshot().streamsByKey[emptyKey]?.isInitialSyncing == false)
        #expect(await coordinator.snapshot().streamsByKey[emptyKey]?.hasCompletedInitialSync == true)

        // 2. 已有历史会话收到 ack 后继续等待首个事件，首事件抵达立刻收口
        let popSummary = SessionSummary(
            sessionId: populatedKey.sessionId, provider: "pi-rpc", source: .rpc, mode: .normal,
            cwd: "/Users/wyq/Work/Pipi", worktreePath: nil, projectName: "Pipi", title: "旧会话",
            state: .idle, latestSeq: 5, pendingReviewId: nil, pendingUIRequestId: nil, updatedAt: 200
        )
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(type: .sessionUpdated, sessionId: populatedKey.sessionId, payload: popSummary)),
            for: hostId
        )
        await coordinator.attachSession(populatedKey)
        let attachEnv2 = try #require(await transport.sentEnvelopes.last(where: { $0.type == .sessionAttach }))
        let ack2 = try InnerEnvelope.make(type: .ack, sessionId: populatedKey.sessionId, payload: AckPayload(replyTo: attachEnv2.id))
        await coordinator.handleTransportEvent(.innerMessage(ack2), for: hostId)
        #expect(await coordinator.snapshot().streamsByKey[populatedKey]?.isInitialSyncing == true)

        let firstEvent = try InnerEnvelope.make(
            type: .sessionEvent,
            sessionId: populatedKey.sessionId,
            timestampMs: 300,
            payload: SessionEventPayload(seq: 5, kind: "user_message", data: .object(["text": .string("hi"), "delivery": .string("prompt")]))
        )
        await coordinator.handleTransportEvent(.innerMessage(firstEvent), for: hostId)
        await coordinator.flushPendingDeltas()
        let deadline = ContinuousClock.now + .milliseconds(800)
        while ContinuousClock.now < deadline {
            if await coordinator.snapshot().streamsByKey[populatedKey]?.isInitialSyncing == false {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await coordinator.snapshot().streamsByKey[populatedKey]?.isInitialSyncing == false)
        #expect(await coordinator.snapshot().streamsByKey[populatedKey]?.messages.count == 1)

        // 3. ack 之后一直没有事件时，经由 settle 超时自动收口（不会永久转圈）
        await coordinator.attachSession(settleKey)
        let attachEnv3 = try #require(await transport.sentEnvelopes.last(where: { $0.type == .sessionAttach }))
        let ack3 = try InnerEnvelope.make(type: .ack, sessionId: settleKey.sessionId, payload: AckPayload(replyTo: attachEnv3.id))
        await coordinator.handleTransportEvent(.innerMessage(ack3), for: hostId)
        let settleDeadline = ContinuousClock.now + .milliseconds(500)
        while ContinuousClock.now < settleDeadline {
            if await coordinator.snapshot().streamsByKey[settleKey]?.isInitialSyncing == false {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await coordinator.snapshot().streamsByKey[settleKey]?.isInitialSyncing == false)

        // 4. 宿主机离线时不进入同步加载圈
        await coordinator.handleTransportEvent(.stateChanged(.hostOffline(lastSeenAt: 1000)), for: hostId)
        let offlineKey = SessionKey(hostId: hostId, sessionId: "sess_offline")
        await coordinator.attachSession(offlineKey)
        #expect(await coordinator.snapshot().streamsByKey[offlineKey]?.isInitialSyncing == false)

        await coordinator.stop()
    }

    @Test("WorkspaceCoordinator.loadOlderEvents 支持多页加载、并发去重与错误恢复")
    func coordinatorLoadOlderEventsPaginationAndError() async throws {
        let hostId = "host-page"
        let sessionId = "sess_page"
        let key = SessionKey(hostId: hostId, sessionId: sessionId)

        let transport = M2MockTransport()
        let coordinator = WorkspaceCoordinator(
            coalescer: DeltaCoalescer(interval: .milliseconds(10)),
            draftStore: DraftStore.inMemory(),
            requestTimeout: .seconds(2)
        )
        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook-Pro")

        // 推入实时事件 seq 5
        let ev5 = try InnerEnvelope.make(
            type: .sessionEvent,
            sessionId: sessionId,
            timestampMs: 5005,
            payload: SessionEventPayload(seq: 5, kind: "text_delta", data: .object(["delta": .string("msg5")]))
        )
        await coordinator.handleTransportEvent(.innerMessage(ev5), for: hostId)
        await coordinator.flushPendingDeltas()
        let deadline = ContinuousClock.now + .milliseconds(1500)
        while ContinuousClock.now < deadline {
            if await coordinator.snapshot().streamsByKey[key]?.earliestLoadedSeq == 5 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await coordinator.snapshot().streamsByKey[key]?.earliestLoadedSeq == 5)
        #expect(await coordinator.snapshot().streamsByKey[key]?.hasMoreHistory == true)

        await transport.setOnSend { outgoing in
            guard outgoing.type == .sessionGetEvents else { return }
            let req = try? outgoing.decodePayload(SessionGetEventsPayload.self)
            guard let req else { return }
            let events: [SessionEventPayload]
            let hasMore: Bool
            let earliest: UInt64
            if req.beforeSeq == 5 {
                events = [
                    SessionEventPayload(seq: 3, kind: "user_message", timestampMs: 5003, data: .object(["text": .string("old3"), "delivery": .string("prompt")])),
                    SessionEventPayload(seq: 4, kind: "text_delta", timestampMs: 5004, data: .object(["delta": .string("old4-")])),
                ]
                hasMore = true
                earliest = 3
            } else {
                events = [
                    SessionEventPayload(seq: 1, kind: "user_message", timestampMs: 5001, data: .object(["text": .string("first"), "delivery": .string("prompt")])),
                ]
                hasMore = false
                earliest = 1
            }
            let reply = try? InnerEnvelope.make(
                type: .sessionEventsPage,
                sessionId: sessionId,
                timestampMs: 6000,
                payload: SessionEventsPagePayload(replyTo: outgoing.id, events: events, hasMore: hasMore, earliestSeq: earliest)
            )
            if let reply {
                await coordinator.handleTransportEvent(.innerMessage(reply), for: hostId)
            }
        }

        // 第 1 页
        try await coordinator.loadOlderEvents(for: key, limit: 2)
        var snap = await coordinator.snapshot().streamsByKey[key]
        #expect(snap?.earliestLoadedSeq == 3)
        #expect(snap?.hasMoreHistory == true)
        #expect(snap?.messages.first?.text == "old3")

        // 模拟网络失败 -> historyError 可见且 isLoadingHistory 复位
        await transport.setShouldFailSend(true)
        await #expect(throws: WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)) {
            try await coordinator.loadOlderEvents(for: key, limit: 2)
        }
        snap = await coordinator.snapshot().streamsByKey[key]
        #expect(snap?.isLoadingHistory == false)
        #expect(snap?.historyError != nil)

        // 恢复网络拉取尾页
        await transport.setShouldFailSend(false)
        try await coordinator.loadOlderEvents(for: key, limit: 2)
        snap = await coordinator.snapshot().streamsByKey[key]
        #expect(snap?.earliestLoadedSeq == 1)
        #expect(snap?.hasMoreHistory == false)
        #expect(snap?.historyError == nil)
        #expect(snap?.messages.first?.text == "first")

        await coordinator.stop()
    }
}
