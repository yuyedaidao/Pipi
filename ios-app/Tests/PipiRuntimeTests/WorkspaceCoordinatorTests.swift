import Foundation
import os
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage
import Testing

/// 测试专用可控 `RemoteTransport`，记录全部出站信封、活跃会话登记状态，并支持可编程失败注入。
private actor MockRemoteTransport: RemoteTransport {
    nonisolated let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation

    private(set) var state: TransportConnectionState = .connected
    private(set) var sentEnvelopes: [InnerEnvelope] = []
    private(set) var trackedSessions: [String: UInt64] = [:]
    private var shouldFailSend = false
    private var onSendHook: (@Sendable (InnerEnvelope) async -> Void)?

    init(initialState: TransportConnectionState = .connected) {
        state = initialState
        let pair = AsyncStream.makeStream(of: TransportEvent.self)
        events = pair.stream
        continuation = pair.continuation
    }

    func setShouldFailSend(_ fail: Bool) {
        shouldFailSend = fail
    }

    func setOnSend(_ hook: (@Sendable (InnerEnvelope) async -> Void)?) {
        onSendHook = hook
    }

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

    func trackActiveSession(sessionId: String, lastSeq: UInt64) async {
        let existing = trackedSessions[sessionId] ?? 0
        trackedSessions[sessionId] = max(existing, lastSeq)
    }

    func untrackActiveSession(sessionId: String) async {
        trackedSessions.removeValue(forKey: sessionId)
    }

    func currentState() async -> TransportConnectionState {
        state
    }
}

@Suite("WorkspaceCoordinator 单机派活、多机隔离、流式补帧、UI 弹窗与草稿闭环测试")
struct WorkspaceCoordinatorTests {
    @Test("单机派活：host.status 触发 session.list、白名单校验、session.create 按 replyTo 确认与失败处理")
    func singleHostBootstrapAndCreateSession() async throws {
        let hostId = "host-mac"
        let transport = MockRemoteTransport()
        let coordinator = WorkspaceCoordinator(
            coalescer: DeltaCoalescer(interval: .milliseconds(10)),
            draftStore: DraftStore.inMemory(debounceInterval: .milliseconds(10)),
            requestTimeout: .seconds(2)
        )
        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook-Pro")

        // 1. 收到 host.status 后自动拉取 session.list
        let statusEnv = try InnerEnvelope.make(
            type: .hostStatus,
            payload: HostStatusPayload(
                hostId: hostId,
                hostName: "MacBook-Pro",
                allowedRoots: ["/Users/wyq/Work/Pipi"],
                providers: ["pi-rpc"],
                plannotatorAvailable: true,
                sleepPrevented: false
            )
        )
        await coordinator.handleTransportEvent(.innerMessage(statusEnv), for: hostId)
        try await waitUntil { await transport.sentEnvelopes.contains(where: { $0.type == .sessionList }) }

        // 2. 不在白名单的目录被本地拒绝
        await #expect(throws: WorkspaceCoordinatorError.rootNotAllowed(cwd: "/etc/passwd")) {
            _ = try await coordinator.createSession(hostId: hostId, cwd: "/etc/passwd", title: nil)
        }

        // 3. 合法目录创建会话并按 ack.replyTo 返回 SessionKey
        await transport.setOnSend { outgoing in
            guard outgoing.type == .sessionCreate else { return }
            let ack = try? InnerEnvelope.make(
                type: .ack,
                sessionId: "sess_created_01",
                payload: AckPayload(
                    replyTo: outgoing.id,
                    data: .object(["sessionId": .string("sess_created_01")])
                )
            )
            if let ack {
                await coordinator.handleTransportEvent(.innerMessage(ack), for: hostId)
            }
        }
        let createdKey = try await coordinator.createSession(
            hostId: hostId,
            cwd: "/Users/wyq/Work/Pipi",
            title: "实现 M1-09"
        )
        #expect(createdKey == SessionKey(hostId: hostId, sessionId: "sess_created_01"))
        #expect(await transport.trackedSessions["sess_created_01"] == 0)

        // 4. 宿主机返回 error(replyTo:) 时正确透传错误
        await transport.setOnSend { outgoing in
            guard outgoing.type == .sessionCreate else { return }
            let err = try? InnerEnvelope.make(
                type: .error,
                payload: ErrorPayload(
                    replyTo: outgoing.id,
                    code: .piStartFailed,
                    message: "pi binary missing"
                )
            )
            if let err {
                await coordinator.handleTransportEvent(.innerMessage(err), for: hostId)
            }
        }
        await #expect(throws: WorkspaceCoordinatorError.protocolError(code: .piStartFailed, message: "pi binary missing")) {
            _ = try await coordinator.createSession(hostId: hostId, cwd: "/Users/wyq/Work/Pipi", title: nil)
        }

        await coordinator.stop()
    }

    @Test("流式对话、缺口自动补帧、切换退订以及 prompt/steer/abort 与草稿防丢失")
    func streamingGapResyncDetachAndDraftProtection() async throws {
        let hostId = "host-mac"
        let sessionId = "sess_stream"
        let key = SessionKey(hostId: hostId, sessionId: sessionId)
        let otherKey = SessionKey(hostId: hostId, sessionId: "sess_other")

        let transport = MockRemoteTransport()
        let draftStore = DraftStore.inMemory(debounceInterval: .milliseconds(15))
        let coordinator = WorkspaceCoordinator(
            coalescer: DeltaCoalescer(interval: .milliseconds(15)),
            draftStore: draftStore,
            requestTimeout: .seconds(2)
        )
        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook-Pro")
        await installAutoAck(on: transport, coordinator: coordinator, hostId: hostId)

        let idleSummary = makeSummary(sessionId: sessionId, state: .idle, updatedAt: 1000)
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(type: .sessionUpdated, sessionId: sessionId, payload: idleSummary)),
            for: hostId
        )

        // Attach 后推入 1, 2 -> 重复 2 + 缺口 4 -> 自动补发 attach(lastSeq: 2) -> 补帧 3, 4
        await coordinator.attachSession(key)
        try await waitUntil { await transport.sentEnvelopes.contains(where: { $0.type == .sessionAttach }) }
        try await pushTextEvents([(1, "AB"), (2, "CD")], sessionId: sessionId, hostId: hostId, to: coordinator)
        try await waitUntil { await coordinator.snapshot().streamsByKey[key]?.lastAppliedSeq == 2 }

        try await pushTextEvents([(2, "DUP"), (4, "EF")], sessionId: sessionId, hostId: hostId, to: coordinator)
        try await waitUntil { await transport.sentEnvelopes.filter { $0.type == .sessionAttach }.count >= 2 }
        let resyncAttach = try #require(await transport.sentEnvelopes.last(where: { $0.type == .sessionAttach }))
        #expect(try resyncAttach.decodePayload(SessionAttachPayload.self).lastSeq == 2)

        try await pushTextEvents([(3, "E"), (4, "F")], sessionId: sessionId, hostId: hostId, to: coordinator)
        try await waitUntil { await coordinator.snapshot().streamsByKey[key]?.lastAppliedSeq == 4 }
        #expect(await coordinator.snapshot().streamsByKey[key]?.messages.first?.text == "ABCDEF")

        // 空闲发 prompt 清空草稿 -> 运行中切 steer + abort -> 离线失败保留草稿 -> 切换会话退订
        let draftKey = DraftKey(hostId: hostId, sessionId: sessionId)
        _ = await draftStore.saveNow(key: draftKey, text: "先检查测试")
        try await coordinator.sendMessage(for: key, text: "先检查测试")
        #expect(await draftStore.load(key: draftKey).isEmpty)
        #expect(await transport.sentEnvelopes.last?.type == .sessionPrompt)

        let runningSummary = makeSummary(sessionId: sessionId, state: .running, updatedAt: 2000)
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(type: .sessionUpdated, sessionId: sessionId, payload: runningSummary)),
            for: hostId
        )
        try await coordinator.sendMessage(for: key, text: "聚焦鉴权模块")
        #expect(await transport.sentEnvelopes.last?.type == .sessionSteer)
        try await coordinator.abortSession(key)
        #expect(await transport.sentEnvelopes.last?.type == .sessionAbort)

        await transport.setShouldFailSend(true)
        await #expect(throws: WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)) {
            try await coordinator.sendMessage(for: key, text: "离线时不能丢的草稿")
        }
        #expect(await draftStore.load(key: draftKey) == "离线时不能丢的草稿")

        await transport.setShouldFailSend(false)
        await coordinator.attachSession(otherKey)
        #expect(await transport.trackedSessions[sessionId] == nil)
        #expect(await transport.trackedSessions[otherKey.sessionId] == 0)
        #expect(await transport.sentEnvelopes.contains(where: { $0.type == .sessionDetach && $0.sessionId == sessionId }))

        await coordinator.stop()
    }

    @Test("多机同名 sessionId 隔离、跨主机待审聚合不随主机筛选丢失、UI 弹窗归属原主机与超时失效")
    func multiHostIsolationPendingBarAndUIRequestRouting() async throws {
        let hostA = "host-a"
        let hostB = "host-b"
        let sharedSessionId = "sess_shared"

        let transportA = MockRemoteTransport()
        let transportB = MockRemoteTransport()
        let clockLock = OSAllocatedUnfairLock(initialState: Int64(10_000))
        let coordinator = WorkspaceCoordinator(
            coalescer: DeltaCoalescer(interval: .milliseconds(10)),
            draftStore: DraftStore.inMemory(),
            requestTimeout: .seconds(2),
            nowProvider: { clockLock.withLock { $0 } }
        )
        await coordinator.registerTransport(transportA, for: hostA, hostName: "MacBook-Pro")
        await coordinator.registerTransport(transportB, for: hostB, hostName: "Dev-Linux")
        await installAutoAck(on: transportB, coordinator: coordinator, hostId: hostB)
        try await seedMultiHostFixtures(coordinator: coordinator, hostA: hostA, hostB: hostB, sessionId: sharedSessionId)

        let snap = await coordinator.snapshot()
        #expect(snap.sortedSessions(filteredByHostId: nil).count == 2)
        #expect(snap.sortedSessions(filteredByHostId: hostA).map(\.summary.projectName) == ["Pipi"])
        #expect(snap.sortedSessions(filteredByHostId: hostB).map(\.summary.projectName) == ["api-gateway"])
        #expect(snap.allPendingActions.count == 4)

        let itemB = try #require(snap.pendingUIRequests.first(where: { $0.request.requestId == "ui_select_b" }))
        try await coordinator.respondToUIRequest(itemB, cancelled: false, value: .string("staging"))

        let sentToB = await transportB.sentEnvelopes.filter { $0.type == .sessionUIResponse }
        #expect(sentToB.count == 1)
        #expect(await transportA.sentEnvelopes.filter { $0.type == .sessionUIResponse }.isEmpty)
        let decodedResp = try sentToB[0].decodePayload(SessionUIResponsePayload.self)
        #expect(decodedResp == SessionUIResponsePayload(requestId: "ui_select_b", cancelled: false, value: .string("staging")))

        clockLock.withLock { $0 = 12_000 }
        let itemA = try #require(snap.pendingUIRequests.first(where: { $0.request.requestId == "ui_input_a" }))
        await #expect(throws: WorkspaceCoordinatorError.uiRequestExpired) {
            try await coordinator.respondToUIRequest(itemA, cancelled: true, value: .null)
        }
        #expect(await coordinator.snapshot().pendingUIRequests.isEmpty)

        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(
                type: .plannotatorClosed,
                payload: PlannotatorClosedPayload(reviewId: "pn-standalone-a", sessionId: nil, closedAt: 13_000)
            )),
            for: hostA
        )
        #expect(await coordinator.snapshot().pendingReviews.map(\.review.reviewId) == ["pn-session-b"])

        await coordinator.stop()
    }

    private func installAutoAck(
        on transport: MockRemoteTransport,
        coordinator: WorkspaceCoordinator,
        hostId: String
    ) async {
        await transport.setOnSend { outgoing in
            switch outgoing.type {
            case .sessionPrompt, .sessionSteer, .sessionAbort, .sessionUIResponse:
                if let ack = try? InnerEnvelope.make(
                    type: .ack,
                    sessionId: outgoing.sessionId,
                    payload: AckPayload(replyTo: outgoing.id)
                ) {
                    await coordinator.handleTransportEvent(.innerMessage(ack), for: hostId)
                }
            default:
                break
            }
        }
    }

    private func pushTextEvents(
        _ pairs: [(UInt64, String)],
        sessionId: String,
        hostId: String,
        to coordinator: WorkspaceCoordinator
    ) async throws {
        for (seq, delta) in pairs {
            let env = try InnerEnvelope.make(
                type: .sessionEvent,
                sessionId: sessionId,
                payload: SessionEventPayload(seq: seq, kind: "text_delta", data: .object(["delta": .string(delta)]))
            )
            await coordinator.handleTransportEvent(.innerMessage(env), for: hostId)
        }
        await coordinator.flushPendingDeltas()
    }

    private func seedMultiHostFixtures(
        coordinator: WorkspaceCoordinator,
        hostA: String,
        hostB: String,
        sessionId: String
    ) async throws {
        let snapA = SessionSnapshotPayload(
            sessions: [makeSummary(sessionId: sessionId, project: "Pipi", state: .running, updatedAt: 2000)],
            reviews: [
                PlannotatorOpenedPayload(
                    reviewId: "pn-standalone-a", mode: .plan, title: "独立跨 Agent 审批",
                    target: "/Users/wyq/auth/plan.md", sessionId: nil, openedAt: 2100
                ),
            ]
        )
        let snapB = SessionSnapshotPayload(
            sessions: [makeSummary(sessionId: sessionId, project: "api-gateway", state: .waitingUI, updatedAt: 1500)],
            reviews: [
                PlannotatorOpenedPayload(
                    reviewId: "pn-session-b", mode: .plan, title: "网关改造计划",
                    target: "/srv/api-gateway/plan.md", sessionId: sessionId, openedAt: 1900
                ),
            ]
        )
        await coordinator.handleTransportEvent(.innerMessage(try InnerEnvelope.make(type: .sessionSnapshot, payload: snapA)), for: hostA)
        await coordinator.handleTransportEvent(.innerMessage(try InnerEnvelope.make(type: .sessionSnapshot, payload: snapB)), for: hostB)

        let uiB = SessionUIRequestPayload(
            requestId: "ui_select_b", kind: "select", title: "选择迁移目标", message: "请选择环境",
            options: [UIOption(id: "staging", label: "Staging")], defaultValue: nil, timeoutMs: 60_000
        )
        let uiA = SessionUIRequestPayload(
            requestId: "ui_input_a", kind: "input", title: "输入说明", message: "补充备注",
            options: [], defaultValue: .string("默认"), timeoutMs: 1_000
        )
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(type: .sessionUIRequest, sessionId: sessionId, timestampMs: 10_000, payload: uiB)),
            for: hostB
        )
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(type: .sessionUIRequest, sessionId: sessionId, timestampMs: 10_000, payload: uiA)),
            for: hostA
        )
    }

    @Test("终端桥接会话展示 terminal 来源且重连幂等去重")
    func terminalBridgeSessionAppearsAndDeduplicatesOnReconnect() async throws {
        let transport = MockRemoteTransport()
        let coordinator = WorkspaceCoordinator(draftStore: DraftStore.inMemory())
        let hostId = "host-bridge"
        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook-Pro")

        let terminalV1 = SessionSummary(
            sessionId: "sess_br_abc123456789",
            provider: "pi-bridge",
            source: .terminal,
            mode: .normal,
            cwd: "/Users/wyq/Work/api-gateway",
            worktreePath: nil,
            projectName: "api-gateway",
            title: "Fix Rate Limiter",
            state: .idle,
            latestSeq: 2,
            pendingReviewId: nil,
            pendingUIRequestId: nil,
            updatedAt: 20_000
        )
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(
                type: .sessionUpdated,
                sessionId: terminalV1.sessionId,
                timestampMs: 20_000,
                payload: terminalV1
            )),
            for: hostId
        )

        var snapshot = await coordinator.snapshot()
        let key = SessionKey(hostId: hostId, sessionId: terminalV1.sessionId)
        #expect(snapshot.sessionsByKey.count == 1)
        #expect(snapshot.sessionsByKey[key]?.source == SessionSource.terminal)
        #expect(snapshot.sessionsByKey[key]?.provider == "pi-bridge")

        // 模拟 pipid 重启后 pi-extension 幂等重连并推送更新后的同 sessionId 摘要。
        let terminalV2 = SessionSummary(
            sessionId: terminalV1.sessionId,
            provider: "pi-bridge",
            source: .terminal,
            mode: .normal,
            cwd: "/Users/wyq/Work/api-gateway",
            worktreePath: nil,
            projectName: "api-gateway",
            title: "Fix Rate Limiter (Resumed)",
            state: .running,
            latestSeq: 5,
            pendingReviewId: nil,
            pendingUIRequestId: nil,
            updatedAt: 25_000
        )
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(
                type: .sessionUpdated,
                sessionId: terminalV2.sessionId,
                timestampMs: 25_000,
                payload: terminalV2
            )),
            for: hostId
        )

        snapshot = await coordinator.snapshot()
        #expect(snapshot.sessionsByKey.count == 1)
        #expect(snapshot.sessionsByKey[key]?.sessionId == terminalV1.sessionId)
        #expect(snapshot.sessionsByKey[key]?.state == SessionState.running)
        #expect(snapshot.sessionsByKey[key]?.latestSeq == 5)
    }

    private func makeSummary(
        sessionId: String,
        project: String = "Pipi",
        state: SessionState,
        updatedAt: Int64
    ) -> SessionSummary {
        SessionSummary(
            sessionId: sessionId,
            provider: "pi-rpc",
            source: .rpc,
            mode: .normal,
            cwd: "/Users/wyq/Work/\(project)",
            worktreePath: nil,
            projectName: project,
            title: "测试任务",
            state: state,
            latestSeq: 0,
            pendingReviewId: nil,
            pendingUIRequestId: state == .waitingUI ? "ui_select_b" : nil,
            updatedAt: updatedAt
        )
    }

    private func waitUntil(timeoutMs: Int = 1500, condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while ContinuousClock.now < deadline {
            if await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw PipiNetworkError.invalidResponse("等待测试条件超时 (\(timeoutMs)ms)")
    }
}
