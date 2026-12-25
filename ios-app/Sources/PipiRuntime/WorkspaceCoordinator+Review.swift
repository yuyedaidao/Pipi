import Foundation
import PipiProtocol

extension WorkspaceCoordinator {
    // MARK: - 纯原生 Plannotator 审阅（review.fetch / review.approve / review.deny）

    /// 拉取指定宿主机上 Plannotator 实例的完整 Markdown 计划与已有批注。
    public func fetchReview(hostId: String, reviewId: String) async throws -> ReviewDetailPayload {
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
