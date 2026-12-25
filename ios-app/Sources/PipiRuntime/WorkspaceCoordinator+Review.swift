import Foundation
import OSLog
import PipiNetwork
import PipiProtocol

extension WorkspaceCoordinator {
    /// 冷启动或前台唤醒重连期间等待宿主机 WSS 握手就绪的上限时长。
    private static let maxConnectWaitTimeout: Duration = .seconds(8)

    // MARK: - 纯原生 Plannotator 审阅（review.fetch / review.approve / review.deny）

    /// 拉取指定宿主机上 Plannotator 实例的完整 Markdown 计划与已有批注。
    ///
    /// 当用户点击锁屏推送冷启动或后台唤醒直达审阅页时，传输层可能正处于 `.connecting`/`.reconnecting`
    /// 握手窗口；本方法会先等待握手就绪（最多 8 秒）并在窗口期瞬断时自动重试一次，避免误报主机离线。
    public func fetchReview(hostId: String, reviewId: String) async throws -> ReviewDetailPayload {
        guard let transport = transportsByHostId[hostId] else {
            throw WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)
        }

        let maxAttempts = 2
        for attempt in 1 ... maxAttempts {
            try await waitForHostConnectedIfNeeded(hostId: hostId, transport: transport)
            let envelope = try InnerEnvelope.make(
                type: .reviewFetch,
                payload: ReviewFetchPayload(reviewId: reviewId)
            )
            do {
                let reply = try await sendAndAwaitReply(
                    hostId: hostId,
                    envelope: envelope,
                    action: "拉取计划详情"
                )
                return try reply.decodePayload(ReviewDetailPayload.self)
            } catch let WorkspaceCoordinatorError.protocolError(code, message) where code == .reviewNotFound {
                reviewsByCompositeId.removeValue(forKey: "\(hostId)::\(reviewId)")
                publishSnapshot()
                throw WorkspaceCoordinatorError.protocolError(code: code, message: message)
            } catch WorkspaceCoordinatorError.hostDisconnected where attempt < maxAttempts {
                let current = await resolvedConnectionState(for: hostId, transport: transport)
                if Self.isHardOfflineState(current) {
                    throw WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)
                }
                Self.logger.info(
                    "review.fetch hit transient disconnect during reconnect; waiting for handshake retry"
                )
            }
        }
        throw WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)
    }

    // MARK: - 传输层建连就绪等待（防冷启动 / 切前台重连瞬时竞态）

    func waitForHostConnectedIfNeeded(
        hostId: String,
        transport: any RemoteTransport
    ) async throws {
        let state = await resolvedConnectionState(for: hostId, transport: transport)
        switch state {
        case .connected:
            return
        case .hostOffline, .unauthorized:
            throw WorkspaceCoordinatorError.hostDisconnected(hostId: hostId)
        case .connecting, .reconnecting, .disconnected:
            break
        }

        let waitDuration = min(requestTimeout, Self.maxConnectWaitTimeout)
        let waiterId = UUID()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            // 二次检查：await currentState() 挂起期间连接可能已切换状态，避免错过唤醒信号
            if let latest = connectionStatesByHostId[hostId] {
                switch latest {
                case .connected:
                    continuation.resume()
                    return
                case .hostOffline, .unauthorized:
                    continuation.resume(throwing: WorkspaceCoordinatorError.hostDisconnected(hostId: hostId))
                    return
                case .connecting, .reconnecting, .disconnected:
                    break
                }
            }

            let timeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: waitDuration)
                } catch {
                    return
                }
                await self?.expireConnectionWaiter(waiterId: waiterId, hostId: hostId)
            }
            connectionWaiters[waiterId] = ConnectionWaiter(
                hostId: hostId,
                continuation: continuation,
                timeoutTask: timeoutTask
            )
        }
    }

    func resolveConnectionWaiters(for hostId: String) {
        let matchingIds = connectionWaiters.compactMap { $0.value.hostId == hostId ? $0.key : nil }
        for waiterId in matchingIds {
            guard let waiter = connectionWaiters.removeValue(forKey: waiterId) else { continue }
            waiter.timeoutTask.cancel()
            waiter.continuation.resume()
        }
    }

    func failConnectionWaiters(for hostId: String, error: WorkspaceCoordinatorError) {
        let matchingIds = connectionWaiters.compactMap { $0.value.hostId == hostId ? $0.key : nil }
        for waiterId in matchingIds {
            guard let waiter = connectionWaiters.removeValue(forKey: waiterId) else { continue }
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(throwing: error)
        }
    }

    func failAllConnectionWaiters() {
        let ids = Array(connectionWaiters.keys)
        for waiterId in ids {
            guard let waiter = connectionWaiters.removeValue(forKey: waiterId) else { continue }
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(
                throwing: WorkspaceCoordinatorError.hostDisconnected(hostId: waiter.hostId)
            )
        }
    }

    private func expireConnectionWaiter(waiterId: UUID, hostId: String) {
        guard let waiter = connectionWaiters.removeValue(forKey: waiterId) else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(throwing: WorkspaceCoordinatorError.hostDisconnected(hostId: hostId))
    }

    private func resolvedConnectionState(
        for hostId: String,
        transport: any RemoteTransport
    ) async -> TransportConnectionState {
        let liveState = await transport.currentState()
        if case .connected = liveState {
            return .connected
        }
        if let recorded = connectionStatesByHostId[hostId] {
            return recorded
        }
        return liveState
    }

    private static func isHardOfflineState(_ state: TransportConnectionState) -> Bool {
        switch state {
        case .hostOffline, .unauthorized:
            return true
        case .connected, .connecting, .reconnecting, .disconnected:
            return false
        }
    }

    /// 批准指定 Plannotator 计划执行（可附可选指导备注 `note`）。
    public func approveReview(hostId: String, reviewId: String, note: String? = nil) async throws {
        let cleanedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalNote = (cleanedNote?.isEmpty == false) ? cleanedNote : nil
        let envelope = try InnerEnvelope.make(
            type: .reviewApprove,
            payload: ReviewApprovePayload(reviewId: reviewId, note: finalNote)
        )
        do {
            _ = try await sendAndAwaitReply(
                hostId: hostId,
                envelope: envelope,
                action: "批准执行"
            )
            reviewsByCompositeId.removeValue(forKey: "\(hostId)::\(reviewId)")
            publishSnapshot()
        } catch let WorkspaceCoordinatorError.protocolError(code, message) where code == .reviewNotFound {
            reviewsByCompositeId.removeValue(forKey: "\(hostId)::\(reviewId)")
            publishSnapshot()
            throw WorkspaceCoordinatorError.protocolError(code: code, message: message)
        }
    }

    /// 退回修改并提交结构化段落 Comment、总评与 `:::question` 回答。
    public func denyReview(
        hostId: String,
        reviewId: String,
        summary: String,
        comments: [ReviewComment],
        answers: [ReviewAnswer]
    ) async throws {
        let envelope = try InnerEnvelope.make(
            type: .reviewDeny,
            payload: ReviewDenyPayload(
                reviewId: reviewId,
                summary: summary.trimmingCharacters(in: .whitespacesAndNewlines),
                comments: comments,
                answers: answers
            )
        )
        do {
            _ = try await sendAndAwaitReply(
                hostId: hostId,
                envelope: envelope,
                action: "提交批注退回"
            )
            reviewsByCompositeId.removeValue(forKey: "\(hostId)::\(reviewId)")
            publishSnapshot()
        } catch let WorkspaceCoordinatorError.protocolError(code, message) where code == .reviewNotFound {
            reviewsByCompositeId.removeValue(forKey: "\(hostId)::\(reviewId)")
            publishSnapshot()
            throw WorkspaceCoordinatorError.protocolError(code: code, message: message)
        }
    }
}
