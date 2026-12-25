import Foundation
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage
import Testing

private actor ReviewMockTransport: RemoteTransport {
    nonisolated let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private var onSendHook: (@Sendable (InnerEnvelope) async -> Void)?
    private var mockState: TransportConnectionState = .connected
    private(set) var sentEnvelopes: [InnerEnvelope] = []

    init(initialState: TransportConnectionState = .connected) {
        let pair = AsyncStream.makeStream(of: TransportEvent.self)
        events = pair.stream
        continuation = pair.continuation
        mockState = initialState
    }

    func setOnSend(_ hook: (@Sendable (InnerEnvelope) async -> Void)?) {
        onSendHook = hook
    }

    func setState(_ newState: TransportConnectionState) {
        mockState = newState
    }

    func start() async {}
    func stop() async {}
    func reconnectNow() async {}
    func trackActiveSession(sessionId _: String, lastSeq _: UInt64) async {}
    func untrackActiveSession(sessionId _: String) async {}
    func currentState() async -> TransportConnectionState {
        mockState
    }

    func send(_ envelope: InnerEnvelope) async throws {
        guard case .connected = mockState else {
            throw PipiNetworkError.transportDisconnected
        }
        sentEnvelopes.append(envelope)
        if let hook = onSendHook {
            await hook(envelope)
        }
    }
}

@Suite("WorkspaceCoordinator 纯原生审阅 RPC 测试")
struct ReviewCoordinatorTests {
    @Test("review.fetch -> review.detail 与 review.approve / review.deny 正常闭环")
    func fetchApproveAndDenyFlow() async throws {
        let coordinator = WorkspaceCoordinator(draftStore: DraftStore.inMemory(), requestTimeout: .seconds(5))
        let transport = ReviewMockTransport()
        let hostId = "host-1"
        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook-Pro")

        await transport.setOnSend { envelope in
            switch envelope.type {
            case .reviewFetch:
                let detail = ReviewDetailPayload(
                    replyTo: envelope.id,
                    reviewId: "pn-101",
                    mode: .plan,
                    title: "独立跨 Agent 审批测试",
                    target: "/Users/wyq/project/plan.md",
                    markdown: "# 改造计划\n\n第一段说明。",
                    canApprove: true,
                    existingAnnotations: []
                )
                if let reply = try? InnerEnvelope.make(type: .reviewDetail, payload: detail) {
                    await coordinator.handleTransportEvent(.innerMessage(reply), for: hostId)
                }

            case .reviewApprove, .reviewDeny:
                let ack = AckPayload(replyTo: envelope.id, data: nil)
                if let reply = try? InnerEnvelope.make(type: .ack, payload: ack) {
                    await coordinator.handleTransportEvent(.innerMessage(reply), for: hostId)
                }

            default:
                break
            }
        }

        // 先注入一条独立审批（sessionId == nil）
        let opened = try InnerEnvelope.make(
            type: .plannotatorOpened,
            payload: PlannotatorOpenedPayload(
                reviewId: "pn-101",
                mode: .plan,
                title: "独立跨 Agent 审批测试",
                target: "/Users/wyq/project/plan.md",
                sessionId: nil,
                openedAt: 1_700_000_000_000
            )
        )
        await coordinator.handleTransportEvent(.innerMessage(opened), for: hostId)
        #expect(await coordinator.snapshot().pendingReviews.count == 1)

        // 1. 拉取详情
        let detail = try await coordinator.fetchReview(hostId: hostId, reviewId: "pn-101")
        #expect(detail.reviewId == "pn-101")
        #expect(detail.canApprove)
        #expect(detail.markdown.contains("第一段说明"))

        // 2. 退回修改（带批注与问题回答）
        try await coordinator.denyReview(
            hostId: hostId,
            reviewId: "pn-101",
            summary: "请补充边界测试",
            comments: [ReviewComment(blockId: "b_01", quote: "第一段说明。", comment: "细化锁粒度")],
            answers: [ReviewAnswer(question: "策略？", selected: ["选项 A"], note: "")]
        )
        #expect(await coordinator.snapshot().pendingReviews.isEmpty)

        // 3. 批准执行（附带备注 note）
        try await coordinator.approveReview(hostId: hostId, reviewId: "pn-101", note: "LGTM")
        let sentTypes = await transport.sentEnvelopes.map(\.type)
        #expect(sentTypes.contains(.reviewFetch))
        #expect(sentTypes.contains(.reviewDeny))
        #expect(sentTypes.contains(.reviewApprove))
    }

    @Test("REVIEW_STALE 透传协议错误且 plannotator.closed 更新 lastClosedReview")
    func staleErrorAndClosedEvent() async throws {
        let coordinator = WorkspaceCoordinator(draftStore: DraftStore.inMemory(), requestTimeout: .seconds(5))
        let transport = ReviewMockTransport()
        let hostId = "host-1"
        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook-Pro")

        await transport.setOnSend { envelope in
            if envelope.type == .reviewApprove {
                let err = ErrorPayload(
                    replyTo: envelope.id,
                    code: .reviewStale,
                    message: "plan revision changed",
                    details: nil
                )
                if let reply = try? InnerEnvelope.make(type: .error, payload: err) {
                    await coordinator.handleTransportEvent(.innerMessage(reply), for: hostId)
                }
            }
        }

        await #expect(
            throws: WorkspaceCoordinatorError.protocolError(
                code: .reviewStale,
                message: "plan revision changed"
            )
        ) {
            try await coordinator.approveReview(hostId: hostId, reviewId: "pn-stale", note: nil)
        }

        let closed = try InnerEnvelope.make(
            type: .plannotatorClosed,
            payload: PlannotatorClosedPayload(reviewId: "pn-stale", sessionId: nil, closedAt: 1_700_000_005_000)
        )
        await coordinator.handleTransportEvent(.innerMessage(closed), for: hostId)
        let snap = await coordinator.snapshot()
        #expect(snap.lastClosedReview?.hostId == hostId)
        #expect(snap.lastClosedReview?.reviewId == "pn-stale")
    }

    @Test("冷启动/切前台重连期间调用 fetchReview 会等待握手就绪后成功拉取计划")
    func fetchReviewWaitsForHandshakeThenSucceeds() async throws {
        let coordinator = WorkspaceCoordinator(draftStore: DraftStore.inMemory(), requestTimeout: .seconds(5))
        let transport = ReviewMockTransport(initialState: .connecting)
        let hostId = "host-cold-start"
        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook-Pro")
        await coordinator.handleTransportEvent(.stateChanged(.connecting), for: hostId)

        await transport.setOnSend { envelope in
            if envelope.type == .reviewFetch {
                let detail = ReviewDetailPayload(
                    replyTo: envelope.id,
                    reviewId: "pn-cold-1",
                    mode: .plan,
                    title: "冷启动推送直达计划",
                    target: "/Users/wyq/project/plan.md",
                    markdown: "# Cold Start Plan\n\n握手完成后自动拉取成功。",
                    canApprove: true,
                    existingAnnotations: []
                )
                if let reply = try? InnerEnvelope.make(type: .reviewDetail, payload: detail) {
                    await coordinator.handleTransportEvent(.innerMessage(reply), for: hostId)
                }
            }
        }

        let fetchTask = Task {
            try await coordinator.fetchReview(hostId: hostId, reviewId: "pn-cold-1")
        }

        // 模拟 60ms 后 WSS 握手完成进入 connected
        try await Task.sleep(for: .milliseconds(60))
        await transport.setState(.connected)
        await coordinator.handleTransportEvent(.stateChanged(.connected), for: hostId)

        let detail = try await fetchTask.value
        #expect(detail.reviewId == "pn-cold-1")
        #expect(detail.markdown.contains("握手完成后自动拉取成功"))
    }

    @Test("等待建连期间确认 hostOffline 时立即终止等待并抛出 hostDisconnected")
    func fetchReviewFailsFastOnHostOfflineDuringWait() async throws {
        let coordinator = WorkspaceCoordinator(draftStore: DraftStore.inMemory(), requestTimeout: .seconds(5))
        let transport = ReviewMockTransport(initialState: .connecting)
        let hostId = "host-offline-fast"
        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook-Pro")
        await coordinator.handleTransportEvent(.stateChanged(.connecting), for: hostId)

        let fetchTask = Task {
            try await coordinator.fetchReview(hostId: hostId, reviewId: "pn-offline-1")
        }

        try await Task.sleep(for: .milliseconds(40))
        await transport.setState(.hostOffline(lastSeenAt: 1_700_000_000_000))
        await coordinator.handleTransportEvent(.stateChanged(.hostOffline(lastSeenAt: 1_700_000_000_000)), for: hostId)

        await #expect(throws: WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)) {
            _ = try await fetchTask.value
        }
    }
}
