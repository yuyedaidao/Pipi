import Foundation

public struct SessionRenamePayload: Sendable, Codable, Equatable {
    public let title: String

    public init(title: String) {
        self.title = title
    }
}

extension SessionSummary {
    /// 返回仅替换 `title` 字段的会话摘要副本（供本地乐观更新与缓存同步使用）。
    public func withTitle(_ newTitle: String) -> SessionSummary {
        SessionSummary(
            sessionId: sessionId,
            provider: provider,
            source: source,
            mode: mode,
            cwd: cwd,
            worktreePath: worktreePath,
            projectName: projectName,
            title: newTitle,
            state: state,
            model: model,
            modelProvider: modelProvider,
            thinkingLevel: thinkingLevel,
            usage: usage,
            latestSeq: latestSeq,
            pendingReviewId: pendingReviewId,
            pendingUIRequestId: pendingUIRequestId,
            gitStatus: gitStatus,
            isScratchpad: isScratchpad,
            resumable: resumable,
            updatedAt: updatedAt
        )
    }
}
