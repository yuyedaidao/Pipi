import Foundation
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage
import Testing

private actor FSMockTransport: RemoteTransport {
    nonisolated let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private var onSendHook: (@Sendable (InnerEnvelope) async -> Void)?
    private(set) var sentEnvelopes: [InnerEnvelope] = []

    init() {
        let pair = AsyncStream.makeStream(of: TransportEvent.self)
        events = pair.stream
        continuation = pair.continuation
    }

    func setOnSend(_ hook: (@Sendable (InnerEnvelope) async -> Void)?) {
        onSendHook = hook
    }

    func start() async {}
    func stop() async {}
    func reconnectNow() async {}
    func trackActiveSession(sessionId _: String, lastSeq _: UInt64) async {}
    func untrackActiveSession(sessionId _: String) async {}
    func currentState() async -> TransportConnectionState { .connected }

    func send(_ envelope: InnerEnvelope) async throws {
        sentEnvelopes.append(envelope)
        if let hook = onSendHook {
            await hook(envelope)
        }
    }
}

@Suite("M3-02 项目分组、Scratchpad 与远程目录浏览测试")
struct WorkspaceGroupingAndFileSystemTests {
    @Test("groupedSessions 按项目目录与 Scratchpad 分组并按最近活跃倒排")
    func groupedSessionsAndFiltering() {
        let hostA = "host-a"
        let hostB = "host-b"
        let pipiOld = makeSummary(id: "s1", cwd: "/Users/me/Work/Pipi", project: "Pipi", updatedAt: 100)
        let pipiNew = makeSummary(id: "s2", cwd: "/Users/me/Work/Pipi/", project: "Pipi", updatedAt: 300)
        let authSession = makeSummary(id: "s3", cwd: "/Users/me/Work/auth", project: "auth", updatedAt: 200)
        let scratchSession = makeSummary(id: "sp", cwd: "/tmp/sp/1", project: "Scratchpad", isScratchpad: true, updatedAt: 250)
        let linuxSession = makeSummary(id: "sB", cwd: "/srv/api", project: "api", updatedAt: 400)

        let snapshot = WorkspaceSnapshot(
            capabilitiesByHostId: [:],
            sessionsByKey: [
                SessionKey(hostId: hostA, sessionId: "s1"): pipiOld,
                SessionKey(hostId: hostA, sessionId: "s2"): pipiNew,
                SessionKey(hostId: hostA, sessionId: "s3"): authSession,
                SessionKey(hostId: hostA, sessionId: "sp"): scratchSession,
                SessionKey(hostId: hostB, sessionId: "sB"): linuxSession
            ],
            hostNameById: [hostA: "MacBook", hostB: "Linux"],
            pendingReviews: [],
            pendingUIRequests: [],
            streamsByKey: [:],
            attachedSessionKey: nil
        )

        let allGroups = snapshot.groupedSessions()
        #expect(allGroups.map(\.projectName) == ["api", "Pipi", "随手聊", "auth"])
        #expect(allGroups[1].sessions.map(\.summary.sessionId) == ["s2", "s1"])
        #expect(allGroups[2].isScratchpad)
        #expect(allGroups[2].id == "scratchpad")

        let hostAGroups = snapshot.groupedSessions(filteredByHostId: hostA)
        #expect(hostAGroups.map(\.projectName) == ["Pipi", "随手聊", "auth"])
    }

    @Test("isPath 按路径段校验白名单前缀，避免兄弟目录误匹配")
    func isPathWithinAllowedRoots() {
        let roots = ["/Users/me/Work/"]
        #expect(WorkspaceSnapshot.isPath("/Users/me/Work", withinAllowedRoots: roots))
        #expect(WorkspaceSnapshot.isPath("/Users/me/Work/Pipi", withinAllowedRoots: roots))
        #expect(!WorkspaceSnapshot.isPath("/Users/me/WorkEvil/Pipi", withinAllowedRoots: roots))
        #expect(!WorkspaceSnapshot.isPath("/tmp/other", withinAllowedRoots: roots))
    }

    @Test("createSession 支持白名单子目录与 Scratchpad，拒绝越界路径")
    func createSessionSubdirAndScratchpad() async throws {
        let coordinator = WorkspaceCoordinator(draftStore: DraftStore.inMemory(), requestTimeout: .seconds(5))
        let transport = FSMockTransport()
        let hostId = "host-1"
        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook")

        let status = HostStatusPayload(
            hostId: hostId,
            hostName: "MacBook",
            allowedRoots: ["/Users/me/Work"],
            providers: ["pi-rpc"],
            plannotatorAvailable: true,
            sleepPrevented: false
        )
        let statusEnv = try InnerEnvelope.make(type: .hostStatus, payload: status)
        await coordinator.handleTransportEvent(.innerMessage(statusEnv), for: hostId)

        await transport.setOnSend { env in
            if env.type == .sessionCreate {
                let ack = AckPayload(replyTo: env.id, data: .object(["sessionId": .string("sess_created")]))
                if let ackEnv = try? InnerEnvelope.make(type: .ack, sessionId: "sess_created", payload: ack) {
                    await coordinator.handleTransportEvent(.innerMessage(ackEnv), for: hostId)
                }
            }
        }

        // 1. Subdirectory within allowed_roots succeeds.
        let subKey = try await coordinator.createSession(
            hostId: hostId,
            cwd: "/Users/me/Work/Pipi",
            title: "Subdir test"
        )
        #expect(subKey == SessionKey(hostId: hostId, sessionId: "sess_created"))

        // 2. Outside root rejected locally.
        await #expect(throws: WorkspaceCoordinatorError.rootNotAllowed(cwd: "/Users/me/WorkEvil")) {
            _ = try await coordinator.createSession(hostId: hostId, cwd: "/Users/me/WorkEvil")
        }

        // 3. Scratchpad with empty cwd succeeds and sets scratchpad=true.
        _ = try await coordinator.createSession(
            hostId: hostId,
            cwd: "",
            title: "Brainstorm",
            scratchpad: true
        )
        let sent = await transport.sentEnvelopes
        let lastCreate = try #require(sent.last { $0.type == .sessionCreate })
        let decodedCreate = try lastCreate.decodePayload(SessionCreatePayload.self)
        #expect(decodedCreate.scratchpad)
        #expect(decodedCreate.cwd.isEmpty)
    }

    @Test("listDirectory 发送 fs.list_dir 并正确解码 ack.data")
    func listDirectoryRoundTrip() async throws {
        let coordinator = WorkspaceCoordinator(draftStore: DraftStore.inMemory(), requestTimeout: .seconds(5))
        let transport = FSMockTransport()
        let hostId = "host-fs"
        await coordinator.registerTransport(transport, for: hostId, hostName: "MacBook")

        let expected = FsListDirResponse(
            path: "/Users/me/Work",
            parentPath: "/Users/me",
            canGoUp: true,
            truncated: false,
            entries: [
                DirEntry(name: "Pipi", path: "/Users/me/Work/Pipi", isGitRepo: true)
            ]
        )

        await transport.setOnSend { env in
            if env.type == .fsListDir {
                let data = try? JSONEncoder().encode(expected)
                let jsonValue = data.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
                let ack = AckPayload(replyTo: env.id, data: jsonValue)
                if let ackEnv = try? InnerEnvelope.make(type: .ack, payload: ack) {
                    await coordinator.handleTransportEvent(.innerMessage(ackEnv), for: hostId)
                }
            }
        }

        let got = try await coordinator.listDirectory(hostId: hostId, path: "/Users/me/Work")
        #expect(got == expected)
    }

    private func makeSummary(
        id: String,
        cwd: String,
        project: String,
        isScratchpad: Bool = false,
        updatedAt: Int64
    ) -> SessionSummary {
        SessionSummary(
            sessionId: id,
            provider: "pi-rpc",
            source: .rpc,
            mode: .normal,
            cwd: cwd,
            worktreePath: nil,
            projectName: project,
            title: "Title \(id)",
            state: .idle,
            latestSeq: 1,
            pendingReviewId: nil,
            pendingUIRequestId: nil,
            isScratchpad: isScratchpad,
            updatedAt: updatedAt
        )
    }
}
