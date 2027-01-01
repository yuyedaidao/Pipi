import Foundation
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage
import Testing

@Suite("WorkspaceCoordinator 会话重命名单测")
struct SessionRenameCoordinatorTests {
    @Test("重命名会话发送 session.rename 并同步更新内存快照与离线缓存")
    func renameSessionUpdatesSnapshotAndCache() async throws {
        let transport = MockRemoteTransport()
        let cacheStore = SessionCacheStore.inMemory()
        let coordinator = WorkspaceCoordinator(
            draftStore: DraftStore.inMemory(),
            sessionCacheStore: cacheStore,
            requestTimeout: .seconds(2)
        )
        let hostId = "host-rename"
        await coordinator.registerTransport(transport, for: hostId, hostName: "Mac-Studio")
        await coordinator.handleTransportEvent(.stateChanged(.connected), for: hostId)

        let summary = makeSummary(sessionId: "sess_rn_1", project: "AIWork")
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(
                type: .sessionUpdated,
                sessionId: summary.sessionId,
                timestampMs: 1000,
                payload: summary
            )),
            for: hostId
        )

        let key = SessionKey(hostId: hostId, sessionId: summary.sessionId)
        let renameTask = Task {
            try await coordinator.renameSession(key, title: "  重构   消息列表 \n")
        }

        let renameEnvelope = try await waitForRenameEnvelope(on: transport, count: 1)
        #expect(renameEnvelope.sessionId == summary.sessionId)
        #expect(try renameEnvelope.decodePayload(SessionRenamePayload.self).title == "重构 消息列表")

        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(
                type: .ack,
                sessionId: summary.sessionId,
                payload: AckPayload(replyTo: renameEnvelope.id)
            )),
            for: hostId
        )
        try await renameTask.value

        let snap = await coordinator.snapshot()
        #expect(snap.sessionsByKey[key]?.title == "重构 消息列表")
        let cached = await cacheStore.loadAll()[hostId] ?? []
        #expect(cached.first(where: { $0.sessionId == summary.sessionId })?.title == "重构 消息列表")
    }

    @Test("重命名会话拦截空白标题并兼容旧版宿主机报错映射")
    func renameSessionRejectsEmptyTitleAndLegacyHost() async throws {
        let transport = MockRemoteTransport()
        let coordinator = WorkspaceCoordinator(
            draftStore: DraftStore.inMemory(),
            sessionCacheStore: SessionCacheStore.inMemory(),
            requestTimeout: .seconds(2)
        )
        let hostId = "host-legacy"
        await coordinator.registerTransport(transport, for: hostId, hostName: "Old-Mac")
        await coordinator.handleTransportEvent(.stateChanged(.connected), for: hostId)

        let key = SessionKey(hostId: hostId, sessionId: "sess_rn_2")
        await #expect(throws: WorkspaceCoordinatorError.emptySessionTitle) {
            try await coordinator.renameSession(key, title: "   \n\t ")
        }
        #expect(await transport.sentEnvelopes.isEmpty)

        let legacyTask = Task {
            try await coordinator.renameSession(key, title: "新名称")
        }
        let legacyEnvelope = try await waitForRenameEnvelope(on: transport, count: 1)
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(
                type: .error,
                sessionId: key.sessionId,
                payload: ErrorPayload(
                    replyTo: legacyEnvelope.id,
                    code: .reviewAdapterFailed,
                    message: "unsupported message type \"session.rename\""
                )
            )),
            for: hostId
        )
        await #expect(throws: WorkspaceCoordinatorError.unsupportedHostFeature("当前宿主机 pipid 版本较旧，升级后即可重命名会话。")) {
            try await legacyTask.value
        }
    }

    private func waitForRenameEnvelope(on transport: MockRemoteTransport, count: Int) async throws -> InnerEnvelope {
        for _ in 0 ..< 40 {
            let sent = await transport.sentEnvelopes.filter { $0.type == .sessionRename }
            if sent.count >= count {
                return sent[count - 1]
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw WorkspaceCoordinatorError.requestTimedOut(action: "session.rename")
    }

    private func makeSummary(sessionId: String, project: String) -> SessionSummary {
        SessionSummary(
            sessionId: sessionId,
            provider: "pi-rpc",
            source: .rpc,
            mode: .normal,
            cwd: "/Users/wyq/Work/\(project)",
            worktreePath: nil,
            projectName: project,
            title: "",
            state: .idle,
            latestSeq: 1,
            pendingReviewId: nil,
            pendingUIRequestId: nil,
            updatedAt: 1000
        )
    }
}
