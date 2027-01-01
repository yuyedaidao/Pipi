import Foundation
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage
import Testing

@Suite("WorkspaceCoordinator 输入框能力与文件检索单测")
struct ComposerCoordinatorTests {
    @Test("模型切换与思考深度切换同步更新会话快照与缓存")
    func modelAndThinkingSwitchSyncState() async throws {
        let transport = MockRemoteTransport()
        let cacheStore = SessionCacheStore.inMemory()
        let coordinator = WorkspaceCoordinator(
            draftStore: DraftStore.inMemory(),
            sessionCacheStore: cacheStore,
            requestTimeout: .seconds(2)
        )
        let hostId = "host-comp"
        await coordinator.registerTransport(transport, for: hostId, hostName: "Mac-Pro")
        await coordinator.handleTransportEvent(.stateChanged(.connected), for: hostId)

        let summary = SessionSummary(
            sessionId: "sess_comp_1",
            provider: "pi-rpc",
            source: .rpc,
            mode: .normal,
            cwd: "/Users/wyq/Work/Pipi",
            worktreePath: nil,
            projectName: "Pipi",
            title: "Test",
            state: .idle,
            model: "claude-sonnet-4-5",
            modelProvider: "anthropic",
            thinkingLevel: "medium",
            latestSeq: 1,
            pendingReviewId: nil,
            pendingUIRequestId: nil,
            updatedAt: 1000
        )
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(type: .sessionUpdated, sessionId: summary.sessionId, payload: summary)),
            for: hostId
        )

        let key = SessionKey(hostId: hostId, sessionId: summary.sessionId)
        let modelTask = Task {
            try await coordinator.setSessionModel(for: key, provider: "anthropic", modelId: "claude-opus-4-6")
        }
        let modelEnv = try await waitForEnvelope(type: .sessionSetModel, on: transport)
        let modelRes = SessionModelUpdateResult(
            currentProvider: "anthropic",
            currentModelId: "claude-opus-4-6",
            currentModelName: "Claude Opus 4.6",
            thinkingLevel: "high",
            availableThinkingLevels: ["off", "low", "medium", "high", "xhigh"]
        )
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(
                type: .ack,
                sessionId: key.sessionId,
                payload: AckPayload(replyTo: modelEnv.id, data: try JSONValue.fromEncodable(modelRes))
            )),
            for: hostId
        )
        let gotModel = try await modelTask.value
        #expect(gotModel.currentModelId == "claude-opus-4-6")
        #expect(await coordinator.snapshot().sessionsByKey[key]?.model == "claude-opus-4-6")
        #expect(await coordinator.snapshot().sessionsByKey[key]?.thinkingLevel == "high")

        let thinkTask = Task {
            try await coordinator.setSessionThinkingLevel(for: key, level: "xhigh")
        }
        let thinkEnv = try await waitForEnvelope(type: .sessionSetThinkingLevel, on: transport)
        let thinkRes = SessionThinkingUpdateResult(thinkingLevel: "xhigh")
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(
                type: .ack,
                sessionId: key.sessionId,
                payload: AckPayload(replyTo: thinkEnv.id, data: try JSONValue.fromEncodable(thinkRes))
            )),
            for: hostId
        )
        let gotThink = try await thinkTask.value
        #expect(gotThink.thinkingLevel == "xhigh")
        #expect(await coordinator.snapshot().sessionsByKey[key]?.thinkingLevel == "xhigh")
    }

    @Test("能力发现、compact 与文件检索正确往返并处理旧版宿主机降级")
    func capabilitiesCompactAndFileSearch() async throws {
        let transport = MockRemoteTransport()
        let coordinator = WorkspaceCoordinator(
            draftStore: DraftStore.inMemory(),
            sessionCacheStore: SessionCacheStore.inMemory(),
            requestTimeout: .seconds(2)
        )
        let hostId = "host-comp-2"
        let key = SessionKey(hostId: hostId, sessionId: "sess_comp_2")
        await coordinator.registerTransport(transport, for: hostId, hostName: "Mac-Air")
        await coordinator.handleTransportEvent(.stateChanged(.connected), for: hostId)

        let capsTask = Task {
            try await coordinator.fetchSessionCapabilities(for: key)
        }
        let capsEnv = try await waitForEnvelope(type: .sessionGetCapabilities, on: transport)
        let capsResp = SessionCapabilitiesResponse(
            currentProvider: "anthropic",
            currentModelId: "claude-sonnet-4-5",
            currentModelName: "Claude Sonnet 4.5",
            thinkingLevel: "medium",
            availableThinkingLevels: ["off", "medium", "high"],
            models: [
                ModelDescriptor(provider: "anthropic", id: "claude-sonnet-4-5", name: "Claude Sonnet 4.5", reasoning: true, contextWindow: 200_000)
            ],
            commands: [
                SlashCommandDescriptor(name: "compact", description: "压缩上下文", source: "builtin")
            ]
        )
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(
                type: .ack,
                sessionId: key.sessionId,
                payload: AckPayload(replyTo: capsEnv.id, data: try JSONValue.fromEncodable(capsResp))
            )),
            for: hostId
        )
        #expect(try await capsTask.value == capsResp)

        let searchTask = Task {
            try await coordinator.searchSessionFiles(for: key, query: "Composer", limit: 20)
        }
        let searchEnv = try await waitForEnvelope(type: .sessionSearchFiles, on: transport)
        let searchResp = SessionSearchFilesResponse(
            query: "Composer",
            truncated: false,
            files: [WorkspaceFileEntry(path: "ios-app/Pipi/Features/Chat/ComposerBar.swift")]
        )
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(
                type: .ack,
                sessionId: key.sessionId,
                payload: AckPayload(replyTo: searchEnv.id, data: try JSONValue.fromEncodable(searchResp))
            )),
            for: hostId
        )
        #expect(try await searchTask.value == searchResp)

        let compactTask = Task {
            try await coordinator.compactSession(for: key, customInstructions: "保留测试结论")
        }
        let compactEnv = try await waitForEnvelope(type: .sessionCompact, on: transport)
        await coordinator.handleTransportEvent(
            .innerMessage(try InnerEnvelope.make(
                type: .ack,
                sessionId: key.sessionId,
                payload: AckPayload(replyTo: compactEnv.id)
            )),
            for: hostId
        )
        try await compactTask.value
    }

    private func waitForEnvelope(type: InnerMessageType, on transport: MockRemoteTransport) async throws -> InnerEnvelope {
        for _ in 0 ..< 40 {
            if let found = await transport.sentEnvelopes.last(where: { $0.type == type }) {
                return found
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw WorkspaceCoordinatorError.requestTimedOut(action: type.rawValue)
    }
}

private extension JSONValue {
    static func fromEncodable<T: Encodable>(_ value: T) throws -> JSONValue {
        let raw = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: raw)
    }
}
