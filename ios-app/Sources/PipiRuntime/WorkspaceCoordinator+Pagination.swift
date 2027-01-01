import Foundation
import OSLog
import PipiProtocol
import PipiStorage

extension WorkspaceCoordinator {
    /// 向指定会话发送指令：空闲时走 `session.prompt`，运行中按 `runningDelivery` 走 `session.steer` 或 `session.follow_up`；
    /// 确认成功后清理本地草稿，失败时立刻落盘保留草稿并抛错。
    public func sendMessage(
        for key: SessionKey,
        text: String,
        runningDelivery: ChatDeliveryMode = .steer
    ) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WorkspaceCoordinatorError.emptyMessage
        }

        let draftKey = DraftKey(hostId: key.hostId, sessionId: key.sessionId)
        let currentState = sessionsByKey[key]?.state ?? .idle
        let isRunning = currentState == .running || currentState == .waitingReview || currentState == .waitingUI

        let envelope: InnerEnvelope
        let actionLabel: String
        if isRunning && runningDelivery == .followUp {
            envelope = try InnerEnvelope.make(
                type: .sessionFollowUp,
                sessionId: key.sessionId,
                payload: SessionFollowUpPayload(text: trimmed)
            )
            actionLabel = "排队追问"
        } else if isRunning {
            envelope = try InnerEnvelope.make(
                type: .sessionSteer,
                sessionId: key.sessionId,
                payload: SessionSteerPayload(text: trimmed)
            )
            actionLabel = "插话发送"
        } else {
            envelope = try InnerEnvelope.make(
                type: .sessionPrompt,
                sessionId: key.sessionId,
                payload: SessionPromptPayload(text: trimmed)
            )
            actionLabel = "发送指令"
        }

        do {
            _ = try await sendAndAwaitReply(
                hostId: key.hostId,
                envelope: envelope,
                action: actionLabel
            )
            _ = await draftStore.remove(key: draftKey)
        } catch {
            _ = await draftStore.saveNow(key: draftKey, text: text)
            throw error
        }
    }

    /// 向上分页拉取指定会话更早的历史标准化事件（M2-03 `session.get_events` → `session.events_page`）。
    ///
    /// 并发调用安全：同一会话正在加载时自动忽略重复请求；等待回包后重新读取 `streamsByKey[key]` 避免覆盖期间抵达的实时流事件。
    public func loadOlderEvents(for key: SessionKey, limit: Int = 500) async throws {
        var state = streamsByKey[key] ?? SessionStreamState(key: key, isAttached: attachedSessionKey == key)
        guard !state.isLoadingHistory else { return }
        if state.earliestLoadedSeq == 1 {
            state.hasMoreHistory = false
            streamsByKey[key] = state
            publishSnapshot()
            return
        }

        let beforeSeq = state.earliestLoadedSeq
        state.isLoadingHistory = true
        state.historyError = nil
        streamsByKey[key] = state
        publishSnapshot()

        do {
            let envelope = try InnerEnvelope.make(
                type: .sessionGetEvents,
                sessionId: key.sessionId,
                payload: SessionGetEventsPayload(beforeSeq: beforeSeq, limit: limit)
            )
            let reply = try await sendAndAwaitReply(
                hostId: key.hostId,
                envelope: envelope,
                action: "加载历史消息"
            )
            let page = try reply.decodePayload(SessionEventsPagePayload.self)
            var latest = streamsByKey[key] ?? SessionStreamState(key: key, isAttached: attachedSessionKey == key)
            SessionStreamReducer.prependHistoryPage(page, fallbackTimestampMs: reply.timestampMs, to: &latest)
            streamsByKey[key] = latest
            publishSnapshot()
        } catch {
            var latest = streamsByKey[key] ?? SessionStreamState(key: key, isAttached: attachedSessionKey == key)
            latest.isLoadingHistory = false
            latest.historyError = error.localizedDescription
            streamsByKey[key] = latest
            publishSnapshot()
            Self.logger.debug("loadOlderEvents failed for \(key.sessionId, privacy: .private)")
            throw error
        }
    }

    /// 重命名指定会话（同时支持活跃会话与宿主机 SQLite 历史会话），确认后同步本地快照与离线缓存。
    public func renameSession(_ key: SessionKey, title: String) async throws {
        let collapsed = title
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let normalized = String(collapsed.prefix(120)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw WorkspaceCoordinatorError.emptySessionTitle
        }

        let envelope = try InnerEnvelope.make(
            type: .sessionRename,
            sessionId: key.sessionId,
            payload: SessionRenamePayload(title: normalized)
        )

        do {
            _ = try await sendAndAwaitReply(
                hostId: key.hostId,
                envelope: envelope,
                action: "重命名会话"
            )
        } catch let WorkspaceCoordinatorError.protocolError(_, message)
            where message.localizedCaseInsensitiveContains("unsupported message type") {
            throw WorkspaceCoordinatorError.unsupportedHostFeature("当前宿主机 pipid 版本较旧，升级后即可重命名会话。")
        }

        if let current = sessionsByKey[key], current.title != normalized {
            let updated = current.withTitle(normalized)
            sessionsByKey[key] = updated
            await sessionCacheStore.upsertSession(updated, for: key.hostId)
            publishSnapshot()
        }
    }

    func syncHostDisplayNames(hostId: String, hostName: String) {
        for (id, item) in reviewsByCompositeId where item.hostId == hostId {
            reviewsByCompositeId[id] = PendingReviewItem(
                hostId: item.hostId,
                hostName: hostName,
                review: item.review
            )
        }
        for (id, item) in uiRequestsByCompositeId where item.hostId == hostId {
            uiRequestsByCompositeId[id] = PendingUIRequestItem(
                hostId: item.hostId,
                hostName: hostName,
                sessionId: item.sessionId,
                projectName: item.projectName,
                request: item.request,
                receivedAtMs: item.receivedAtMs
            )
        }
    }
}
