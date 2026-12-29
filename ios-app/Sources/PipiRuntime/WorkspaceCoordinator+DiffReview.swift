import Foundation
import PipiNetwork
import PipiProtocol

extension WorkspaceCoordinator {
    // MARK: - 原生 Git Diff Review（session.open_diff_review -> ack.data）

    /// 拉取目标会话当前工作区的 Git 状态摘要与结构化 Diff 快照。
    ///
    /// 自动等待重连握手窗口，并同步刷新本地 `sessionsByKey[key]` 的 `gitStatus` 快照。
    public func fetchDiffReview(
        for key: SessionKey,
        target: DiffReviewTarget = .workingTree
    ) async throws -> DiffReviewSnapshot {
        guard let transport = transportsByHostId[key.hostId] else {
            throw WorkspaceCoordinatorError.hostDisconnected(hostId: key.hostId)
        }

        let maxAttempts = 2
        for attempt in 1 ... maxAttempts {
            try await waitForHostConnectedIfNeeded(hostId: key.hostId, transport: transport)
            let envelope = try InnerEnvelope.make(
                type: .sessionOpenDiffReview,
                sessionId: key.sessionId,
                payload: SessionOpenDiffReviewPayload(target: target)
            )
            do {
                let reply = try await sendAndAwaitReply(
                    hostId: key.hostId,
                    envelope: envelope,
                    action: "拉取 Git Diff"
                )
                let ack = try reply.decodePayload(AckPayload.self)
                guard let dataValue = ack.data else {
                    throw WorkspaceCoordinatorError.invalidAck("session.open_diff_review ack 缺少 data")
                }
                let rawData = try JSONEncoder().encode(dataValue)
                let snapshot = try JSONDecoder().decode(DiffReviewSnapshot.self, from: rawData)
                applyUpdatedGitStatus(snapshot.summary, for: key)
                return snapshot
            } catch WorkspaceCoordinatorError.hostDisconnected where attempt < maxAttempts {
                let current = await transport.currentState()
                if case .hostOffline = current {
                    throw WorkspaceCoordinatorError.hostDisconnected(hostId: key.hostId)
                }
                if case .unauthorized = current {
                    throw WorkspaceCoordinatorError.hostDisconnected(hostId: key.hostId)
                }
            }
        }
        throw WorkspaceCoordinatorError.hostDisconnected(hostId: key.hostId)
    }

    /// 将 Diff Review 的总评与行级评论格式化并发送给会话（不覆盖或清空 `DraftStore` 中暂存的输入框草稿）。
    public func submitDiffReviewComments(
        for key: SessionKey,
        target: DiffReviewTarget,
        branch: String?,
        summary: String,
        comments: [DiffLineComment],
        runningDelivery: ChatDeliveryMode = .steer
    ) async throws {
        let formatted = DiffFeedbackFormatter.format(
            target: target,
            branch: branch,
            summary: summary,
            comments: comments
        )
        guard !formatted.isEmpty else {
            throw WorkspaceCoordinatorError.emptyMessage
        }

        let currentState = sessionsByKey[key]?.state ?? .idle
        let isRunning = currentState == .running || currentState == .waitingReview || currentState == .waitingUI

        let envelope: InnerEnvelope
        let actionLabel: String
        if isRunning && runningDelivery == .followUp {
            envelope = try InnerEnvelope.make(
                type: .sessionFollowUp,
                sessionId: key.sessionId,
                payload: SessionFollowUpPayload(text: formatted)
            )
            actionLabel = "排队发送 Diff 评论"
        } else if isRunning {
            envelope = try InnerEnvelope.make(
                type: .sessionSteer,
                sessionId: key.sessionId,
                payload: SessionSteerPayload(text: formatted)
            )
            actionLabel = "插话发送 Diff 评论"
        } else {
            envelope = try InnerEnvelope.make(
                type: .sessionPrompt,
                sessionId: key.sessionId,
                payload: SessionPromptPayload(text: formatted)
            )
            actionLabel = "发送 Diff 评论"
        }

        _ = try await sendAndAwaitReply(
            hostId: key.hostId,
            envelope: envelope,
            action: actionLabel
        )
    }

    private func applyUpdatedGitStatus(_ status: GitStatusSummary, for key: SessionKey) {
        guard let existing = sessionsByKey[key] else { return }
        sessionsByKey[key] = SessionSummary(
            sessionId: existing.sessionId,
            provider: existing.provider,
            source: existing.source,
            mode: existing.mode,
            cwd: existing.cwd,
            worktreePath: existing.worktreePath,
            projectName: existing.projectName,
            title: existing.title,
            state: existing.state,
            model: existing.model,
            thinkingLevel: existing.thinkingLevel,
            usage: existing.usage,
            latestSeq: existing.latestSeq,
            pendingReviewId: existing.pendingReviewId,
            pendingUIRequestId: existing.pendingUIRequestId,
            gitStatus: status,
            isScratchpad: existing.isScratchpad,
            resumable: existing.resumable,
            updatedAt: existing.updatedAt
        )
        publishSnapshot()
    }
}
