import PipiMarkdown
import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 纯原生 Plannotator 计划审阅页（零 WebView，`docs/ios-design.md §2.6` & 交互原型 v3）。
struct PlanReviewView: View {
    @Environment(AppStore.self) private var appStore
    @Environment(\.dismiss) private var dismiss

    @State private var viewModel: PlanReviewViewModel
    @State private var editingBlock: PlanBlock?
    @State private var isShowingApproveConfirm = false
    @State private var isShowingDenySheet = false
    @State private var selectionFeedbackTrigger = 0
    @State private var successFeedbackTrigger = 0
    @State private var warningFeedbackTrigger = 0

    init(target: PlanReviewTarget) {
        _viewModel = State(initialValue: PlanReviewViewModel(target: target))
    }

    /// 供 `#Preview` 直接注入预构建 ViewModel。
    init(previewViewModel: PlanReviewViewModel) {
        _viewModel = State(initialValue: previewViewModel)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            PipiColor.bgCanvas
                .ignoresSafeArea()

            contentBody

            if viewModel.detail != nil {
                PlanApprovalDock(
                    denyButtonTitle: denyButtonTitle,
                    canApprove: viewModel.canApprove,
                    isSubmitting: viewModel.isSubmitting,
                    onDeny: { isShowingDenySheet = true },
                    onApprove: handleApproveTap
                )
                .padding(.horizontal, PipiSpacing.large)
                .padding(.bottom, PipiSpacing.medium)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                headerTitleView
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task {
                        await viewModel.load(using: appStore, preserveEdits: true)
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(viewModel.isLoading)
                .accessibilityLabel("刷新计划")
            }
        }
        .task(id: viewModel.target) {
            if viewModel.detail == nil {
                await viewModel.load(using: appStore, preserveEdits: false)
            }
        }
        .onChange(of: isHostOnline) { _, online in
            // 主机从重连或离线恢复上线时，自动补拉尚未加载成功的计划正文，避免用户停留在离线错误态
            guard online,
                  viewModel.detail == nil,
                  !viewModel.isLoading,
                  viewModel.errorMessage != nil,
                  viewModel.completedOutcome == nil
            else { return }
            Task {
                await viewModel.load(using: appStore, preserveEdits: false)
            }
        }
        .onChange(of: appStore.workspace.lastClosedReview) { _, closed in
            guard let closed,
                  closed.hostId == viewModel.target.hostId,
                  closed.reviewId == viewModel.target.reviewId
            else { return }
            viewModel.completedOutcome = .closedRemotely
        }
        .onChange(of: viewModel.completedOutcome) { _, outcome in
            guard let outcome else { return }
            if appStore.preferences.hapticsEnabled {
                switch outcome {
                case .approved, .closedRemotely:
                    successFeedbackTrigger += 1
                case .denied:
                    warningFeedbackTrigger += 1
                }
            }
            isShowingApproveConfirm = false
            isShowingDenySheet = false
            Task {
                try? await Task.sleep(for: .milliseconds(220))
                dismiss()
            }
        }
        .sheet(item: $editingBlock) { block in
            PlanCommentSheet(
                block: block,
                initialComment: viewModel.commentsByBlockId[block.id] ?? "",
                onSave: { text in
                    viewModel.saveComment(text, for: block.id)
                    if appStore.preferences.hapticsEnabled {
                        selectionFeedbackTrigger += 1
                    }
                },
                onDelete: {
                    viewModel.deleteComment(for: block.id)
                }
            )
        }
        .sheet(isPresented: $isShowingApproveConfirm) {
            ApproveConfirmSheet(
                hostName: hostDisplayName,
                isSubmitting: viewModel.isSubmitting,
                note: $viewModel.approveNote,
                onConfirm: {
                    let note = viewModel.approveNote
                    Task {
                        await viewModel.submitApprove(using: appStore, note: note)
                    }
                }
            )
        }
        .sheet(isPresented: $isShowingDenySheet) {
            DenyReviewSheet(
                commentCount: viewModel.commentCount,
                answeredQuestionCount: viewModel.answeredQuestionCount,
                isSubmitting: viewModel.isSubmitting,
                summary: $viewModel.denySummary,
                onSubmit: {
                    Task {
                        await viewModel.submitDeny(using: appStore)
                    }
                }
            )
        }
        .sensoryFeedback(.selection, trigger: selectionFeedbackTrigger)
        .sensoryFeedback(.success, trigger: successFeedbackTrigger)
        .sensoryFeedback(.warning, trigger: warningFeedbackTrigger)
    }

    // MARK: - 主体视图

    @ViewBuilder
    private var contentBody: some View {
        if viewModel.isLoading, viewModel.detail == nil {
            VStack(spacing: PipiSpacing.medium) {
                ProgressView()
                Text("正在从 \(hostDisplayName) 拉取加密计划…")
                    .font(PipiTypography.secondary)
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.detail == nil, let errorMessage = viewModel.errorMessage {
            reviewErrorState(errorMessage)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: PipiSpacing.medium) {
                    metadataHeaderRow

                    if let statusBanner = viewModel.statusBannerMessage {
                        statusNoticeBanner(statusBanner, isError: false)
                    }

                    if let errorMessage = viewModel.errorMessage {
                        statusNoticeBanner(errorMessage, isError: true)
                    }

                    if viewModel.document.isEmpty {
                        ContentUnavailableView(
                            "计划正文为空",
                            systemImage: "doc.text",
                            description: Text("该 Plannotator 实例暂未返回可渲染的 Markdown 内容。")
                        )
                        .padding(.top, PipiSpacing.xLarge)
                    } else {
                        LazyVStack(alignment: .leading, spacing: PipiSpacing.medium) {
                            ForEach(viewModel.document.blocks) { block in
                                blockView(for: block)
                            }
                        }
                    }
                }
                .padding(.horizontal, PipiSpacing.large)
                .padding(.top, PipiSpacing.medium)
                .padding(.bottom, 112)
                .frame(maxWidth: PipiSpacing.maxReadableWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .refreshable {
                await viewModel.load(using: appStore, preserveEdits: true)
            }
        }
    }

    @ViewBuilder
    private func blockView(for block: PlanBlock) -> some View {
        if case let .question(question) = block.kind {
            QuestionCardView(
                question: question,
                selectedOptionIds: Set(viewModel.selectedOptionsByQuestionId[question.id] ?? []),
                note: Binding(
                    get: { viewModel.questionNotesByQuestionId[question.id] ?? "" },
                    set: { viewModel.questionNotesByQuestionId[question.id] = $0 }
                ),
                hapticsEnabled: appStore.preferences.hapticsEnabled,
                onToggleOption: { option in
                    viewModel.toggleOption(option, in: question)
                }
            )
        } else {
            PlanBlockView(
                block: block,
                comment: viewModel.commentsByBlockId[block.id],
                existingAnnotations: viewModel.existingAnnotations(for: block),
                wrapCodeLines: appStore.preferences.wrapCodeLines,
                hapticsEnabled: appStore.preferences.hapticsEnabled,
                onTapComment: {
                    editingBlock = block
                },
                onDeleteComment: {
                    viewModel.deleteComment(for: block.id)
                }
            )
        }
    }

    // MARK: - 顶栏与元信息

    private var headerTitleView: some View {
        VStack(spacing: 2) {
            Text("计划审阅")
                .font(PipiTypography.secondary.weight(.semibold))
                .foregroundStyle(PipiColor.textPrimary)

            HStack(spacing: 6) {
                Text(isStandalone ? "独立审批" : "Pipi 会话")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isStandalone ? PipiColor.semanticPending : PipiColor.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(
                        (isStandalone ? PipiColor.semanticPending : PipiColor.accent).opacity(0.14),
                        in: .rect(cornerRadius: 4, style: .continuous)
                    )

                Text("\(hostDisplayName) · \(viewModel.commentCount) 批注")
                    .font(.caption2.monospaced())
                    .foregroundStyle(PipiColor.textSecondary)
                    .lineLimit(1)
            }
        }
    }

    private var metadataHeaderRow: some View {
        HStack {
            Text("\(viewModel.projectDisplayName) · \(viewModel.modeLabel)")
                .font(.caption.monospaced())
                .foregroundStyle(PipiColor.textSecondary)
                .lineLimit(1)
            Spacer()
            if viewModel.parseDurationMs > 0 {
                Text("原生渲染 · \(viewModel.parseDurationMs)ms")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
            }
        }
        .padding(.bottom, PipiSpacing.small)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private func statusNoticeBanner(_ text: String, isError: Bool) -> some View {
        HStack(spacing: PipiSpacing.small) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "arrow.triangle.2.circlepath")
                .foregroundStyle(isError ? PipiColor.semanticDanger : PipiColor.semanticPending)
            Text(text)
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                if isError {
                    viewModel.errorMessage = nil
                } else {
                    viewModel.statusBannerMessage = nil
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(PipiSpacing.medium)
        .background(
            (isError ? PipiColor.semanticDanger : PipiColor.semanticPending).opacity(0.12),
            in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous)
        )
    }

    private func reviewErrorState(_ message: String) -> some View {
        VStack(spacing: PipiSpacing.large) {
            ContentUnavailableView {
                Label(
                    isHostOnline ? "无法拉取计划详情" : "宿主机当前离线",
                    systemImage: isHostOnline ? "exclamationmark.triangle" : "wifi.slash"
                )
            } description: {
                Text(offlineAwareDescription(fallback: message))
            } actions: {
                Button("重试加载") {
                    Task {
                        await appStore.reconnectHost(hostId: viewModel.target.hostId)
                        await viewModel.load(using: appStore, preserveEdits: true)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(PipiColor.accent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Helpers

    private var hostDisplayName: String {
        appStore.hostName(for: viewModel.target.hostId)
    }

    private var isHostOnline: Bool {
        appStore.runtimeByHostId[viewModel.target.hostId]?.isOnline ?? false
    }

    private var isStandalone: Bool {
        if let pending = appStore.workspace.pendingReviews.first(where: {
            $0.hostId == viewModel.target.hostId && $0.review.reviewId == viewModel.target.reviewId
        }) {
            return pending.isStandalone
        }
        return viewModel.target.isStandalone
    }

    private var denyButtonTitle: String {
        let feedbackTotal = viewModel.totalFeedbackCount
        return feedbackTotal > 0 ? "退回修改 (\(feedbackTotal))" : "退回修改"
    }

    private func handleApproveTap() {
        if appStore.preferences.confirmBeforeApprove {
            isShowingApproveConfirm = true
        } else {
            Task {
                await viewModel.submitApprove(using: appStore, note: nil)
            }
        }
    }

    private func offlineAwareDescription(fallback: String) -> String {
        if !isHostOnline,
           let lastSeenAt = appStore.runtimeByHostId[viewModel.target.hostId]?.lastSeenAt {
            let relative = HomeFormatters.relativeTime(timestampMs: lastSeenAt)
            return "\(hostDisplayName) 上次在线于 \(relative)。请确认电脑端 pipid 正在运行后点击重试。"
        }
        return fallback
    }
}

/// 底部原生 Liquid Glass 双操作栏（`GlassEffectContainer`）。
private struct PlanApprovalDock: View {
    let denyButtonTitle: String
    let canApprove: Bool
    let isSubmitting: Bool
    let onDeny: () -> Void
    let onApprove: () -> Void

    var body: some View {
        PipiGlassGroup(spacing: PipiSpacing.small) {
            HStack(spacing: PipiSpacing.small) {
                Button(action: onDeny) {
                    HStack(spacing: 6) {
                        Image(systemName: "text.bubble")
                        Text(denyButtonTitle)
                    }
                    .font(PipiTypography.secondary.weight(.semibold))
                    .foregroundStyle(PipiColor.semanticPending)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(
                        PipiColor.semanticPending.opacity(0.14),
                        in: .rect(cornerRadius: 19, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 19, style: .continuous)
                            .strokeBorder(PipiColor.semanticPending.opacity(0.28), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isSubmitting)

                if canApprove {
                    Button(action: onApprove) {
                        HStack(spacing: 6) {
                            if isSubmitting {
                                ProgressView()
                                    .tint(.white)
                            } else {
                                Image(systemName: "checkmark")
                                Text("批准执行")
                            }
                        }
                        .font(PipiTypography.secondary.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(
                            PipiColor.semanticSuccess,
                            in: .rect(cornerRadius: 19, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting)
                }
            }
            .padding(PipiSpacing.small)
            .pipiGlass(
                in: RoundedRectangle(cornerRadius: PipiRadius.floatingDock + 2, style: .continuous),
                interactive: false
            )
        }
        .frame(maxWidth: PipiSpacing.maxReadableWidth)
    }
}

#Preview("计划审阅 - 独立审批含批注与问题卡（浅色）") {
    NavigationStack {
        PlanReviewView(previewViewModel: PlanReviewViewModel.previewSample())
    }
    .environment(AppStore.preview(withSampleHosts: true))
    .preferredColorScheme(.light)
}

#Preview("计划审阅 - 深色模式") {
    NavigationStack {
        PlanReviewView(previewViewModel: PlanReviewViewModel.previewSample())
    }
    .environment(AppStore.preview(withSampleHosts: true))
    .preferredColorScheme(.dark)
}
