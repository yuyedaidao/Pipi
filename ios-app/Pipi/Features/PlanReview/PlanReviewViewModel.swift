import Foundation
import PipiMarkdown
import PipiProtocol
import PipiRuntime

/// 进入纯原生 `PlanReviewView` 的导航目标参数（支持关联会话与独立跨 Agent 审批）。
struct PlanReviewTarget: Hashable, Sendable {
    let hostId: String
    let reviewId: String
    let initialTitle: String?
    let initialSessionId: String?
    let initialMode: ReviewMode?

    var isStandalone: Bool {
        initialSessionId == nil
    }

    init(
        hostId: String,
        reviewId: String,
        initialTitle: String? = nil,
        initialSessionId: String? = nil,
        initialMode: ReviewMode? = nil
    ) {
        self.hostId = hostId
        self.reviewId = reviewId
        self.initialTitle = initialTitle
        self.initialSessionId = initialSessionId
        self.initialMode = initialMode
    }

    init(pendingItem: PendingReviewItem) {
        hostId = pendingItem.hostId
        reviewId = pendingItem.review.reviewId
        initialTitle = pendingItem.review.title
        initialSessionId = pendingItem.review.sessionId
        initialMode = pendingItem.review.mode
    }
}

/// 纯原生 `PlanReviewView` 状态与业务编排（`@Observable` + `@MainActor`）。
@Observable
@MainActor
final class PlanReviewViewModel {
    let target: PlanReviewTarget

    var detail: ReviewDetailPayload?
    var document = PlanDocument(blocks: [])
    var parseDurationMs = 0
    var isLoading = false
    var isSubmitting = false
    var errorMessage: String?
    var statusBannerMessage: String?

    var commentsByBlockId: [String: String] = [:]
    var selectedOptionsByQuestionId: [String: [String]] = [:]
    var questionNotesByQuestionId: [String: String] = [:]
    var denySummary = ""
    var approveNote = ""
    var completedOutcome: CompletionOutcome?

    enum CompletionOutcome: Equatable {
        case approved
        case denied
        case closedRemotely
    }

    init(target: PlanReviewTarget) {
        self.target = target
    }

    var commentCount: Int {
        commentsByBlockId.count
    }

    var answeredQuestionCount: Int {
        document.questions.filter { question in
            let selected = selectedOptionsByQuestionId[question.id] ?? []
            let note = questionNotesByQuestionId[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !selected.isEmpty || !note.isEmpty
        }.count
    }

    var totalFeedbackCount: Int {
        commentCount + answeredQuestionCount
    }

    var canApprove: Bool {
        detail?.canApprove ?? true
    }

    var displayTitle: String {
        if let title = detail?.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        if let initial = target.initialTitle, !initial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return initial
        }
        return target.reviewId
    }

    var projectDisplayName: String {
        let rawPath = detail?.target ?? ""
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return displayTitle }
        let url = URL(fileURLWithPath: trimmed)
        let last = url.lastPathComponent
        if last.hasSuffix(".md") {
            let parent = url.deletingLastPathComponent().lastPathComponent
            if !parent.isEmpty, parent != "/" {
                return parent
            }
        }
        return last.isEmpty ? displayTitle : last
    }

    var modeLabel: String {
        (detail?.mode ?? target.initialMode ?? .plan).rawValue
    }

    /// 拉取 `review.fetch` 并离线分块解析 Markdown；`preserveEdits` 为 `true` 时保留全部未提交批注与问答。
    func load(using appStore: AppStore, preserveEdits: Bool = false) async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let fetched = try await appStore.fetchReview(hostId: target.hostId, reviewId: target.reviewId)
            applyDetail(fetched, preserveEdits: preserveEdits)
        } catch let WorkspaceCoordinatorError.protocolError(code, _) where code == .reviewNotFound {
            completedOutcome = .closedRemotely
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func applyDetail(_ fetched: ReviewDetailPayload, preserveEdits: Bool) {
        let clock = ContinuousClock()
        let start = clock.now
        let parsed = PlanMarkdownParser.parse(fetched.markdown)
        let elapsed = start.duration(to: clock.now)
        let elapsedMs = max(
            1,
            Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        )

        detail = fetched
        document = parsed
        parseDurationMs = elapsedMs

        if !preserveEdits {
            commentsByBlockId = [:]
            selectedOptionsByQuestionId = [:]
            questionNotesByQuestionId = [:]
            denySummary = ""
        }

        for question in parsed.questions where selectedOptionsByQuestionId[question.id] == nil {
            let defaults = question.options.filter(\.isDefaultSelected).map(\.id)
            if !defaults.isEmpty {
                selectedOptionsByQuestionId[question.id] = question.selectionMode == .single
                    ? [defaults[0]]
                    : defaults
            }
        }
    }

    func saveComment(_ text: String, for blockId: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            commentsByBlockId.removeValue(forKey: blockId)
        } else {
            commentsByBlockId[blockId] = trimmed
        }
    }

    func deleteComment(for blockId: String) {
        commentsByBlockId.removeValue(forKey: blockId)
    }

    func toggleOption(_ option: PlanQuestionOption, in question: PlanQuestion) {
        var current = selectedOptionsByQuestionId[question.id] ?? []
        switch question.selectionMode {
        case .single:
            if current == [option.id] {
                current = []
            } else {
                current = [option.id]
            }
        case .multiple:
            if let idx = current.firstIndex(of: option.id) {
                current.remove(at: idx)
            } else {
                current.append(option.id)
            }
        }
        selectedOptionsByQuestionId[question.id] = current
    }

    func isOptionSelected(_ optionId: String, in questionId: String) -> Bool {
        selectedOptionsByQuestionId[questionId]?.contains(optionId) ?? false
    }

    func existingAnnotations(for block: PlanBlock) -> [ReviewAnnotation] {
        guard let annotations = detail?.existingAnnotations, !annotations.isEmpty else { return [] }
        return annotations.filter { block.matchesQuote($0.quote) }
    }

    func submitApprove(using appStore: AppStore, note: String?) async {
        guard !isSubmitting else { return }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            try await appStore.approveReview(hostId: target.hostId, reviewId: target.reviewId, note: note)
            completedOutcome = .approved
        } catch let WorkspaceCoordinatorError.protocolError(code, _) where code == .reviewStale {
            statusBannerMessage = "计划修订版已更新，已保留未提交批注并自动刷新正文。"
            await load(using: appStore, preserveEdits: true)
        } catch let WorkspaceCoordinatorError.protocolError(code, _) where code == .reviewNotFound {
            completedOutcome = .closedRemotely
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func submitDeny(using appStore: AppStore) async {
        guard !isSubmitting else { return }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        let comments = buildReviewComments()
        let answers = buildReviewAnswers()
        let trimmedSummary = denySummary.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            try await appStore.denyReview(
                hostId: target.hostId,
                reviewId: target.reviewId,
                summary: trimmedSummary,
                comments: comments,
                answers: answers
            )
            completedOutcome = .denied
        } catch let WorkspaceCoordinatorError.protocolError(code, _) where code == .reviewStale {
            statusBannerMessage = "计划修订版已更新，已保留全部未提交批注并自动刷新正文。"
            await load(using: appStore, preserveEdits: true)
        } catch let WorkspaceCoordinatorError.protocolError(code, _) where code == .reviewNotFound {
            completedOutcome = .closedRemotely
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func buildReviewComments() -> [ReviewComment] {
        var result: [ReviewComment] = []
        var matchedIds = Set<String>()

        for block in document.blocks {
            if let comment = commentsByBlockId[block.id], !comment.isEmpty {
                result.append(ReviewComment(blockId: block.id, quote: block.plainText, comment: comment))
                matchedIds.insert(block.id)
            }
        }
        // 保留刷新后原块被移除但用户仍写下的未提交批注，防止丢失意见
        for (blockId, comment) in commentsByBlockId where !matchedIds.contains(blockId) && !comment.isEmpty {
            result.append(ReviewComment(blockId: blockId, quote: "", comment: comment))
        }
        return result
    }

    private func buildReviewAnswers() -> [ReviewAnswer] {
        document.questions.compactMap { question in
            let selectedIds = Set(selectedOptionsByQuestionId[question.id] ?? [])
            let selectedTitles = question.options
                .filter { selectedIds.contains($0.id) }
                .map(\.title)
            let note = questionNotesByQuestionId[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !selectedTitles.isEmpty || !note.isEmpty else { return nil }
            return ReviewAnswer(question: question.prompt, selected: selectedTitles, note: note)
        }
    }

    // MARK: - `#Preview` 样例

    static func previewSample() -> PlanReviewViewModel {
        let target = PlanReviewTarget(
            hostId: "9a1f2b3c-1111-4222-8333-444455556666",
            reviewId: "pn-standalone-01",
            initialTitle: "重构认证刷新并发锁与宽限期机制",
            initialSessionId: nil,
            initialMode: .plan
        )
        let viewModel = PlanReviewViewModel(target: target)
        let sampleMarkdown = """
        # 重构认证刷新并发锁与宽限期机制

        当前弱网并发刷新同一 `refresh_token` 时会触发竞态覆盖，本计划引入单飞锁（singleflight）并设置 15 秒宽限期。

        ## 1. 数据库迁移

        ```sql
        ALTER TABLE refresh_tokens
          ADD COLUMN grace_until BIGINT DEFAULT 0;
        ```

        ## 2. 服务端并发控制

        - 使用 `singleflight.Group` 按用户会话维度合并并发刷新请求
        - 在宽限期内幂等返回最新令牌，超过宽限期触发重放熔断

        :::question
        弱网并发 RefreshToken 的处理策略？
        - [x] 保留 10s~15s 宽限期并幂等返回新 Token (Recommended)
          弱网并发体验最佳，配合重放熔断保证安全
        - [ ] 严格一次性轮换（不设宽限期）
          并发刷新直接 401，需客户端自建全局串行锁
        :::
        """
        viewModel.applyDetail(
            ReviewDetailPayload(
                replyTo: "preview",
                reviewId: target.reviewId,
                mode: .plan,
                title: "重构认证刷新并发锁与宽限期机制",
                target: "/Users/wyq/Work/Project/2026/auth-service/plan.md",
                markdown: sampleMarkdown,
                canApprove: true,
                existingAnnotations: []
            ),
            preserveEdits: false
        )
        if let firstParagraph = viewModel.document.blocks.first(where: {
            if case .paragraph = $0.kind { return true }
            return false
        }) {
            viewModel.saveComment("建议把宽限期做成可配置项，默认 10s，并补充并发竞态单测。", for: firstParagraph.id)
        }
        return viewModel
    }
}
