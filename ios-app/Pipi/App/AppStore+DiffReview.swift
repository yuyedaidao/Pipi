import Foundation
import PipiProtocol
import PipiRuntime

extension AppStore {
    // MARK: - 原生 Git Diff Review 操作

    func fetchDiffReview(
        for key: SessionKey,
        target: DiffReviewTarget = .workingTree
    ) async throws -> DiffReviewSnapshot {
        let snapshot = try await workspaceCoordinator.fetchDiffReview(for: key, target: target)
        appendDiagnosticLog("已拉取 Git Diff：\(target.rawValue)（\(snapshot.files.count) 文件）")
        return snapshot
    }

    func submitDiffReviewComments(
        for key: SessionKey,
        target: DiffReviewTarget,
        branch: String?,
        summary: String,
        comments: [DiffLineComment],
        runningDelivery: ChatDeliveryMode = .steer
    ) async throws {
        try await workspaceCoordinator.submitDiffReviewComments(
            for: key,
            target: target,
            branch: branch,
            summary: summary,
            comments: comments,
            runningDelivery: runningDelivery
        )
        appendDiagnosticLog("已提交 Diff 审阅评论（\(comments.count) 条）")
    }
}
