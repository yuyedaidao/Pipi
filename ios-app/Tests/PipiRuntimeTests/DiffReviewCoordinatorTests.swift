import Foundation
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage
import Testing

private actor DiffMockTransport: RemoteTransport {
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

    func setState(_ state: TransportConnectionState) {
        mockState = state
    }

    func start() async {}
    func stop() async {}
    func reconnectNow() async {}
    func trackActiveSession(sessionId _: String, lastSeq _: UInt64) async {}
    func untrackActiveSession(sessionId _: String) async {}
    func currentState() async -> TransportConnectionState { mockState }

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

@Suite("WorkspaceCoordinator Diff Review 测试")
struct DiffReviewCoordinatorTests {
    @Test("fetchDiffReview 正确解码 ack.data 并回写会话 gitStatus")
    func fetchDiffReviewDecodesAndUpdatesGitStatus() async throws {
        let draftStore = DraftStore.inMemory()
        let coordinator = WorkspaceCoordinator(draftStore: draftStore, requestTimeout: .seconds(5))
        let transport = DiffMockTransport(initialState: .connecting)
        let hostId = "host-diff"
        let sessionId = "sess_diff_1"
        let key = SessionKey(hostId: hostId, sessionId: sessionId)

        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook-Pro")
        let initialSummary = SessionSummary(
            sessionId: sessionId,
            provider: "pi-rpc",
            source: .rpc,
            mode: .normal,
            cwd: "/tmp/repo",
            worktreePath: nil,
            projectName: "Pipi",
            title: "Diff test",
            state: .idle,
            latestSeq: 1,
            pendingReviewId: nil,
            pendingUIRequestId: nil,
            updatedAt: 1000
        )
        let updEnv = try InnerEnvelope.make(type: .sessionUpdated, sessionId: sessionId, payload: initialSummary)
        await coordinator.handleTransportEvent(.innerMessage(updEnv), for: hostId)
        await coordinator.handleTransportEvent(.stateChanged(.connecting), for: hostId)

        let expectedSnap = DiffReviewSnapshot(
            target: .staged,
            summary: GitStatusSummary(
                isGitRepo: true,
                branch: "feat/diff",
                changedFiles: 1,
                stagedFiles: 1,
                additions: 2,
                deletions: 1,
                updatedAt: 2000
            ),
            files: [
                DiffFile(
                    path: "main.go",
                    status: .modified,
                    additions: 2,
                    deletions: 1,
                    hunks: [
                        DiffHunk(
                            header: "@@ -1,1 +1,2 @@",
                            oldStart: 1,
                            oldCount: 1,
                            newStart: 1,
                            newCount: 2,
                            lines: [
                                DiffLine(kind: .del, oldLine: 1, content: "old"),
                                DiffLine(kind: .add, newLine: 1, content: "new1"),
                                DiffLine(kind: .add, newLine: 2, content: "new2"),
                            ]
                        ),
                    ]
                ),
            ]
        )

        await transport.setOnSend { envelope in
            if envelope.type == .sessionOpenDiffReview,
               let raw = try? JSONEncoder().encode(expectedSnap),
               let dataValue = try? JSONDecoder().decode(JSONValue.self, from: raw) {
                let ack = AckPayload(replyTo: envelope.id, data: dataValue)
                if let reply = try? InnerEnvelope.make(type: .ack, sessionId: sessionId, payload: ack) {
                    await coordinator.handleTransportEvent(.innerMessage(reply), for: hostId)
                }
            }
        }

        let fetchTask = Task {
            try await coordinator.fetchDiffReview(for: key, target: .staged)
        }
        try await Task.sleep(for: .milliseconds(50))
        await transport.setState(.connected)
        await coordinator.handleTransportEvent(.stateChanged(.connected), for: hostId)

        let snapshot = try await fetchTask.value
        #expect(snapshot == expectedSnap)

        let storedStatus = await coordinator.snapshot().sessionsByKey[key]?.gitStatus
        #expect(storedStatus?.branch == "feat/diff")
        #expect(storedStatus?.changedFiles == 1)
    }

    @Test("submitDiffReviewComments 格式化评论并保护 DraftStore 现有草稿")
    func submitDiffCommentsPreservesDraftAndRoutesByState() async throws {
        let draftStore = DraftStore.inMemory()
        let coordinator = WorkspaceCoordinator(draftStore: draftStore, requestTimeout: .seconds(5))
        let transport = DiffMockTransport()
        let hostId = "host-diff-2"
        let sessionId = "sess_diff_2"
        let key = SessionKey(hostId: hostId, sessionId: sessionId)
        let draftKey = DraftKey(hostId: hostId, sessionId: sessionId)

        _ = await draftStore.saveNow(key: draftKey, text: "未发送的输入框草稿")
        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook-Pro")

        let runningSummary = SessionSummary(
            sessionId: sessionId,
            provider: "pi-rpc",
            source: .rpc,
            mode: .normal,
            cwd: "/tmp/repo",
            worktreePath: nil,
            projectName: "Pipi",
            title: "Diff test",
            state: .running,
            latestSeq: 2,
            pendingReviewId: nil,
            pendingUIRequestId: nil,
            updatedAt: 2000
        )
        let updEnv = try InnerEnvelope.make(type: .sessionUpdated, sessionId: sessionId, payload: runningSummary)
        await coordinator.handleTransportEvent(.innerMessage(updEnv), for: hostId)

        await transport.setOnSend { envelope in
            let ack = AckPayload(replyTo: envelope.id)
            if let reply = try? InnerEnvelope.make(type: .ack, sessionId: sessionId, payload: ack) {
                await coordinator.handleTransportEvent(.innerMessage(reply), for: hostId)
            }
        }

        // 空内容必须拦截。
        await #expect(throws: WorkspaceCoordinatorError.emptyMessage) {
            try await coordinator.submitDiffReviewComments(
                for: key,
                target: .workingTree,
                branch: "main",
                summary: "  ",
                comments: []
            )
        }

        let anchor = DiffLineAnchor(
            filePath: "daemon/internal/hub/hub.go",
            hunkIndex: 0,
            lineIndex: 1,
            line: DiffLine(kind: .add, newLine: 42, content: "if err != nil { return }")
        )
        try await coordinator.submitDiffReviewComments(
            for: key,
            target: .workingTree,
            branch: "main",
            summary: "整体清晰，请补一条日志。",
            comments: [DiffLineComment(anchor: anchor, comment: "这里建议记录 warn 日志")],
            runningDelivery: .followUp
        )

        let sent = await transport.sentEnvelopes.last
        #expect(sent?.type == .sessionFollowUp)
        let payload = try sent?.decodePayload(SessionFollowUpPayload.self)
        #expect(payload?.text.contains("daemon/internal/hub/hub.go") == true)
        #expect(payload?.text.contains("+L42") == true)
        #expect(payload?.text.contains("这里建议记录 warn 日志") == true)

        // 验证输入框草稿未被清空或修改。
        let remainingDraft = await draftStore.load(key: draftKey)
        #expect(remainingDraft == "未发送的输入框草稿")
    }
}
