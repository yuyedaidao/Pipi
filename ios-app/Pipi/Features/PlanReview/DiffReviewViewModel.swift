import Foundation
import PipiProtocol
import PipiRuntime

/// 进入纯原生 `DiffReviewView` 的导航目标参数（与协议枚举 `DiffReviewTarget` 清晰区分）。
struct DiffReviewRoute: Hashable, Sendable {
    let sessionKey: SessionKey
    let projectName: String
    let initialStatus: GitStatusSummary?

    init(
        sessionKey: SessionKey,
        projectName: String,
        initialStatus: GitStatusSummary? = nil
    ) {
        self.sessionKey = sessionKey
        self.projectName = projectName
        self.initialStatus = initialStatus
    }
}

/// 纯原生 `DiffReviewView` 状态与业务编排（`@Observable` + `@MainActor`）。
@Observable
@MainActor
final class DiffReviewViewModel {
    let route: DiffReviewRoute

    var selectedTarget: DiffReviewTarget = .workingTree
    var snapshot: DiffReviewSnapshot?
    var selectedFilePath: String?
    var collapsedFilePaths: Set<String> = []
    var commentsByAnchorId: [String: DiffLineComment] = [:]
    var reviewSummary = ""
    var isLoading = false
    var isSubmitting = false
    var errorMessage: String?
    var statusBannerMessage: String?
    var completedOutcome: CompletionOutcome?

    enum CompletionOutcome: Equatable {
        case submittedComments
        case approved
    }

    init(route: DiffReviewRoute) {
        self.route = route
    }

    var commentCount: Int {
        commentsByAnchorId.count
    }

    var branchDisplayName: String {
        let raw = snapshot?.summary.branch ?? route.initialStatus?.branch ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "HEAD" : trimmed
    }

    var visibleFiles: [DiffFile] {
        guard let files = snapshot?.files else { return [] }
        guard let selectedFilePath else { return files }
        return files.filter { $0.path == selectedFilePath }
    }

    func commentCount(for filePath: String) -> Int {
        commentsByAnchorId.values.filter { $0.anchor.filePath == filePath }.count
    }

    func isFileCollapsed(_ filePath: String) -> Bool {
        collapsedFilePaths.contains(filePath)
    }

    func toggleFileCollapsed(_ filePath: String) {
        if collapsedFilePaths.contains(filePath) {
            collapsedFilePaths.remove(filePath)
        } else {
            collapsedFilePaths.insert(filePath)
        }
    }

    func saveComment(_ text: String, for anchor: DiffLineAnchor) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            commentsByAnchorId.removeValue(forKey: anchor.id)
        } else {
            commentsByAnchorId[anchor.id] = DiffLineComment(anchor: anchor, comment: trimmed)
        }
    }

    func deleteComment(for anchorId: String) {
        commentsByAnchorId.removeValue(forKey: anchorId)
    }

    func load(using appStore: AppStore, target: DiffReviewTarget? = nil) async {
        guard !isLoading else { return }
        let requestedTarget = target ?? selectedTarget
        selectedTarget = requestedTarget
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let fetched = try await appStore.fetchDiffReview(for: route.sessionKey, target: requestedTarget)
            snapshot = fetched
            if let selectedFilePath, !fetched.files.contains(where: { $0.path == selectedFilePath }) {
                self.selectedFilePath = nil
            }
            if fetched.truncated {
                statusBannerMessage = "改动内容超过单次传输上限，已自动截断部分文件或行内容。"
            } else {
                statusBannerMessage = nil
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func submitComments(using appStore: AppStore, runningDelivery: ChatDeliveryMode) async {
        guard !isSubmitting else { return }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            try await appStore.submitDiffReviewComments(
                for: route.sessionKey,
                target: selectedTarget,
                branch: snapshot?.summary.branch ?? route.initialStatus?.branch,
                summary: reviewSummary,
                comments: Array(commentsByAnchorId.values),
                runningDelivery: runningDelivery
            )
            completedOutcome = .submittedComments
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - `#Preview` 样例

    static func previewSample(empty: Bool = false) -> DiffReviewViewModel {
        let key = SessionKey(
            hostId: "9a1f2b3c-1111-4222-8333-444455556666",
            sessionId: "sess_preview_01"
        )
        let summary = GitStatusSummary(
            isGitRepo: true,
            branch: "main",
            changedFiles: empty ? 0 : 2,
            stagedFiles: empty ? 0 : 1,
            unstagedFiles: empty ? 0 : 1,
            untrackedFiles: 0,
            additions: empty ? 0 : 6,
            deletions: empty ? 0 : 2,
            updatedAt: Int64(Date().timeIntervalSince1970 * 1000)
        )
        let route = DiffReviewRoute(sessionKey: key, projectName: "Pipi", initialStatus: summary)
        let viewModel = DiffReviewViewModel(route: route)
        if empty {
            viewModel.snapshot = DiffReviewSnapshot(target: .workingTree, summary: summary, files: [])
            return viewModel
        }

        let file1 = DiffFile(
            path: "daemon/internal/hub/hub.go",
            status: .modified,
            additions: 4,
            deletions: 1,
            hunks: [
                DiffHunk(
                    header: "@@ -310,4 +310,7 @@ func (h *Hub) HandleMessage(...)",
                    oldStart: 310,
                    oldCount: 4,
                    newStart: 310,
                    newCount: 7,
                    lines: [
                        DiffLine(kind: .context, oldLine: 310, newLine: 310, content: "case protocol.TypeSessionUIResponse:"),
                        DiffLine(kind: .del, oldLine: 311, content: "    return h.handleSessionUIResponse(ctx, msg), nil"),
                        DiffLine(kind: .add, newLine: 311, content: "    return h.handleSessionUIResponse(ctx, msg), nil"),
                        DiffLine(kind: .add, newLine: 312, content: "case protocol.TypeSessionOpenDiffReview:"),
                        DiffLine(kind: .add, newLine: 313, content: "    return h.handleSessionOpenDiffReview(ctx, deviceID, msg), nil"),
                        DiffLine(kind: .add, newLine: 314, content: "    // sync updated gitStatus snapshot back to client"),
                        DiffLine(kind: .context, oldLine: 312, newLine: 315, content: "case protocol.TypeSessionClose:"),
                    ]
                ),
            ]
        )
        let file2 = DiffFile(
            path: "ios-app/Pipi/Features/Chat/GitStatusBar.swift",
            status: .added,
            additions: 2,
            deletions: 1,
            hunks: [
                DiffHunk(
                    header: "@@ -0,0 +1,2 @@",
                    oldStart: 0,
                    oldCount: 0,
                    newStart: 1,
                    newCount: 2,
                    lines: [
                        DiffLine(kind: .add, newLine: 1, content: "struct GitStatusBar: View {"),
                        DiffLine(kind: .add, newLine: 2, content: "    let status: GitStatusSummary"),
                    ]
                ),
            ]
        )
        viewModel.snapshot = DiffReviewSnapshot(
            target: .workingTree,
            summary: summary,
            files: [file1, file2]
        )
        let sampleAnchor = DiffLineAnchor(
            filePath: file1.path,
            hunkIndex: 0,
            lineIndex: 4,
            line: file1.hunks[0].lines[4]
        )
        viewModel.saveComment("这里建议补一条非法 target 的单测。", for: sampleAnchor)
        return viewModel
    }
}
