import Foundation
import PipiProtocol
import PipiStorage

extension WorkspaceCoordinator {
    /// 拉取目标活跃会话的模型列表、可用思考档位与斜杠命令目录（`session.get_capabilities`）。
    public func fetchSessionCapabilities(for key: SessionKey) async throws -> SessionCapabilitiesResponse {
        let envelope = try InnerEnvelope.make(
            type: .sessionGetCapabilities,
            sessionId: key.sessionId,
            payload: EmptyComposerPayload()
        )
        let reply = try await sendComposerCommand(hostId: key.hostId, envelope: envelope, action: "读取模型与命令")
        let ack = try reply.decodePayload(AckPayload.self)
        guard let dataValue = ack.data else {
            throw WorkspaceCoordinatorError.invalidAck("session.get_capabilities ack 缺少 data")
        }
        let rawData = try JSONEncoder().encode(dataValue)
        return try JSONDecoder().decode(SessionCapabilitiesResponse.self, from: rawData)
    }

    /// 切换指定会话的模型，成功后同步本地会话摘要与离线缓存。
    public func setSessionModel(
        for key: SessionKey,
        provider: String,
        modelId: String
    ) async throws -> SessionModelUpdateResult {
        let envelope = try InnerEnvelope.make(
            type: .sessionSetModel,
            sessionId: key.sessionId,
            payload: SessionSetModelPayload(provider: provider, modelId: modelId)
        )
        let reply = try await sendComposerCommand(hostId: key.hostId, envelope: envelope, action: "切换模型")
        let ack = try reply.decodePayload(AckPayload.self)
        let result: SessionModelUpdateResult
        if let dataValue = ack.data {
            let rawData = try JSONEncoder().encode(dataValue)
            result = try JSONDecoder().decode(SessionModelUpdateResult.self, from: rawData)
        } else {
            result = SessionModelUpdateResult(
                currentProvider: provider,
                currentModelId: modelId,
                currentModelName: modelId
            )
        }

        if let current = sessionsByKey[key] {
            let updated = current.withModel(
                result.currentModelId,
                provider: result.currentProvider,
                thinkingLevel: result.thinkingLevel.isEmpty ? nil : result.thinkingLevel
            )
            sessionsByKey[key] = updated
            await sessionCacheStore.upsertSession(updated, for: key.hostId)
            publishSnapshot()
        }
        return result
    }

    /// 切换指定会话的思考深度，成功后同步本地会话摘要与离线缓存。
    public func setSessionThinkingLevel(
        for key: SessionKey,
        level: String
    ) async throws -> SessionThinkingUpdateResult {
        let envelope = try InnerEnvelope.make(
            type: .sessionSetThinkingLevel,
            sessionId: key.sessionId,
            payload: SessionSetThinkingLevelPayload(level: level)
        )
        let reply = try await sendComposerCommand(hostId: key.hostId, envelope: envelope, action: "切换思考深度")
        let ack = try reply.decodePayload(AckPayload.self)
        let result: SessionThinkingUpdateResult
        if let dataValue = ack.data {
            let rawData = try JSONEncoder().encode(dataValue)
            result = try JSONDecoder().decode(SessionThinkingUpdateResult.self, from: rawData)
        } else {
            result = SessionThinkingUpdateResult(thinkingLevel: level)
        }

        if let current = sessionsByKey[key] {
            let updated = current.withModel(
                current.model ?? "",
                provider: current.modelProvider,
                thinkingLevel: result.thinkingLevel
            )
            sessionsByKey[key] = updated
            await sessionCacheStore.upsertSession(updated, for: key.hostId)
            publishSnapshot()
        }
        return result
    }

    /// 异步触发当前会话上下文压缩（`/compact`）。
    public func compactSession(for key: SessionKey, customInstructions: String? = nil) async throws {
        let envelope = try InnerEnvelope.make(
            type: .sessionCompact,
            sessionId: key.sessionId,
            payload: SessionCompactPayload(customInstructions: customInstructions)
        )
        _ = try await sendComposerCommand(hostId: key.hostId, envelope: envelope, action: "压缩上下文")
    }

    /// 在目标会话工作目录内安全检索相对路径（用于输入框 `@` 文件引用）。
    public func searchSessionFiles(
        for key: SessionKey,
        query: String,
        limit: Int = 50
    ) async throws -> SessionSearchFilesResponse {
        let envelope = try InnerEnvelope.make(
            type: .sessionSearchFiles,
            sessionId: key.sessionId,
            payload: SessionSearchFilesPayload(query: query, limit: limit)
        )
        let reply = try await sendComposerCommand(hostId: key.hostId, envelope: envelope, action: "检索工作区文件")
        let ack = try reply.decodePayload(AckPayload.self)
        guard let dataValue = ack.data else {
            throw WorkspaceCoordinatorError.invalidAck("session.search_files ack 缺少 data")
        }
        let rawData = try JSONEncoder().encode(dataValue)
        return try JSONDecoder().decode(SessionSearchFilesResponse.self, from: rawData)
    }

    private func sendComposerCommand(
        hostId: String,
        envelope: InnerEnvelope,
        action: String
    ) async throws -> InnerEnvelope {
        do {
            return try await sendAndAwaitReply(hostId: hostId, envelope: envelope, action: action)
        } catch let WorkspaceCoordinatorError.protocolError(_, message)
            where message.localizedCaseInsensitiveContains("unsupported message type") {
            throw WorkspaceCoordinatorError.unsupportedHostFeature("当前宿主机 pipid 版本较旧，升级后即可使用「\(action)」。")
        }
    }
}

private struct EmptyComposerPayload: Encodable, Sendable {}
