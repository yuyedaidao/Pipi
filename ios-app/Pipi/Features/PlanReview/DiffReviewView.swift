import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 纯原生 Git Diff Review 页面（第二护城河：补齐「审 Plan → 写代码 → 审 Diff」闭环，`docs/prd.md §2.2`）。
struct DiffReviewView: View {
    @Environment(AppStore.self) private var appStore
    @Environment(\.dismiss) private var dismiss

    @State private var viewModel: DiffReviewViewModel
    @State private var editingAnchor: DiffLineAnchor?
    @State private var isShowingSubmitSheet = false
    @State private var runningSendMode: RunningSendMode = .steer
    @State private var selectionFeedbackTrigger = 0
    @State private var successFeedbackTrigger = 0
    @State private var warningFeedbackTrigger = 0

    init(route: DiffReviewRoute) {
        _viewModel = State(initialValue: DiffReviewViewModel(route: route))
    }

    /// 供 `#Preview` 注入预构建 ViewModel。
    init(previewViewModel: DiffReviewViewModel) {
        _viewModel = State(initialValue: previewViewModel)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            PipiColor.bgCanvas
                .ignoresSafeArea()

            contentBody

            if viewModel.snapshot != nil {
                DiffApprovalDock(
                    commentCount: viewModel.commentCount,
                    isSubmitting: viewModel.isSubmitting,
                    onSubmitComments: { isShowingSubmitSheet = true },
                    onApprove: {
                        viewModel.completedOutcome = .approved
                    }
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
                        await viewModel.load(using: appStore)
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(viewModel.isLoading)
                .accessibilityLabel("刷新 Diff")
            }
        }
        .task(id: viewModel.route) {
            runningSendMode = appStore.preferences.runningSendMode
            if viewModel.snapshot == nil {
                await viewModel.load(using: appStore)
            }
        }
        .onChange(of: isHostOnline) { _, online in
            guard online,
                  viewModel.snapshot == nil,
                  !viewModel.isLoading,
                  viewModel.errorMessage != nil
            else { return }
            Task {
                await viewModel.load(using: appStore)
            }
        }
        .onChange(of: viewModel.completedOutcome) { _, outcome in
            guard let outcome else { return }
            if appStore.preferences.hapticsEnabled {
                switch outcome {
                case .approved:
                    successFeedbackTrigger += 1
                case .submittedComments:
                    warningFeedbackTrigger += 1
                }
            }
            isShowingSubmitSheet = false
            Task {
                try? await Task.sleep(for: .milliseconds(200))
                dismiss()
            }
        }
        .sheet(item: $editingAnchor) { anchor in
            DiffLineCommentSheet(
                anchor: anchor,
                initialComment: viewModel.commentsByAnchorId[anchor.id]?.comment ?? "",
                onSave: { text in
                    viewModel.saveComment(text, for: anchor)
                    if appStore.preferences.hapticsEnabled {
                        selectionFeedbackTrigger += 1
                    }
                },
                onDelete: {
                    viewModel.deleteComment(for: anchor.id)
                }
            )
        }
        .sheet(isPresented: $isShowingSubmitSheet) {
            SubmitDiffReviewSheet(
                commentCount: viewModel.commentCount,
                isSessionRunning: isSessionRunning,
                isSubmitting: viewModel.isSubmitting,
                summary: $viewModel.reviewSummary,
                runningSendMode: $runningSendMode,
                onSubmit: {
                    let delivery: ChatDeliveryMode = runningSendMode == .followUp ? .followUp : .steer
                    Task {
                        await viewModel.submitComments(using: appStore, runningDelivery: delivery)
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
        if viewModel.isLoading, viewModel.snapshot == nil {
            VStack(spacing: PipiSpacing.medium) {
                ProgressView()
                Text("正在从 \(hostDisplayName) 拉取 Git Diff…")
                    .font(PipiTypography.secondary)
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.snapshot == nil, let errorMessage = viewModel.errorMessage {
            errorState(errorMessage)
        } else if let snapshot = viewModel.snapshot {
            ScrollView {
                VStack(alignment: .leading, spacing: PipiSpacing.medium) {
                    summaryCard(snapshot)

                    if let statusBanner = viewModel.statusBannerMessage {
                        noticeBanner(statusBanner, isError: false)
                    }
                    if let errorMessage = viewModel.errorMessage {
                        noticeBanner(errorMessage, isError: true)
                    }

                    if !snapshot.summary.isGitRepo {
                        ContentUnavailableView(
                            "非 Git 仓库目录",
                            systemImage: "folder.badge.questionmark",
                            description: Text("当前会话工作区未检测到 Git 仓库。")
                        )
                        .padding(.top, PipiSpacing.xLarge)
                    } else if snapshot.files.isEmpty {
                        ContentUnavailableView(
                            "当前范围无代码改动",
                            systemImage: "checkmark.circle",
                            description: Text("可切换上方范围或下拉刷新查看最新变更。")
                        )
                        .padding(.top, PipiSpacing.xLarge)
                    } else {
                        if snapshot.files.count >= 2 {
                            fileFilterChips(snapshot.files)
                        }

                        LazyVStack(alignment: .leading, spacing: PipiSpacing.medium) {
                            ForEach(viewModel.visibleFiles) { file in
                                DiffFileCardView(
                                    file: file,
                                    isCollapsed: viewModel.isFileCollapsed(file.path),
                                    commentsByAnchorId: viewModel.commentsByAnchorId,
                                    wrapCodeLines: appStore.preferences.wrapCodeLines,
                                    onToggleCollapse: {
                                        viewModel.toggleFileCollapsed(file.path)
                                    },
                                    onTapLine: { anchor in
                                        editingAnchor = anchor
                                    },
                                    onDeleteComment: { anchorId in
                                        viewModel.deleteComment(for: anchorId)
                                    }
                                )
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
                await viewModel.load(using: appStore)
            }
        }
    }

    // MARK: - 顶栏与摘要区

    private var headerTitleView: some View {
        VStack(spacing: 2) {
            Text("代码 Diff 审阅")
                .font(PipiTypography.secondary.weight(.semibold))
                .foregroundStyle(PipiColor.textPrimary)

            HStack(spacing: 6) {
                Text(viewModel.branchDisplayName)
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(PipiColor.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(
                        PipiColor.accent.opacity(0.14),
                        in: .rect(cornerRadius: 4, style: .continuous)
                    )

                Text("\(hostDisplayName) · \(viewModel.commentCount) 评论")
                    .font(.caption2.monospaced())
                    .foregroundStyle(PipiColor.textSecondary)
                    .lineLimit(1)
            }
        }
    }

    private func summaryCard(_ snapshot: DiffReviewSnapshot) -> some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            HStack(spacing: PipiSpacing.small) {
                Text("\(snapshot.files.count) 个文件")
                    .font(PipiTypography.secondary.weight(.semibold))
                    .foregroundStyle(PipiColor.textPrimary)

                if viewModel.isLoading {
                    ProgressView()
                        .controlSize(.mini)
                }

                Spacer()

                HStack(spacing: 8) {
                    Text("+\(snapshot.summary.additions)")
                        .foregroundStyle(PipiColor.semanticSuccess)
                    Text("-\(snapshot.summary.deletions)")
                        .foregroundStyle(PipiColor.semanticDanger)
                }
                .font(.caption.monospaced().weight(.semibold))
            }

            Picker("Diff 范围", selection: targetBinding) {
                ForEach(DiffReviewTarget.allCases, id: \.self) { target in
                    Text(target.displayName).tag(target)
                }
            }
            .pickerStyle(.segmented)
        }
        .padding(PipiSpacing.medium)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
        )
    }

    private func fileFilterChips(_ files: [DiffFile]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: PipiSpacing.small) {
                filterChip(title: "全部 (\(files.count))", isSelected: viewModel.selectedFilePath == nil) {
                    viewModel.selectedFilePath = nil
                }

                ForEach(files) { file in
                    let baseName = URL(fileURLWithPath: file.path).lastPathComponent
                    filterChip(title: baseName, isSelected: viewModel.selectedFilePath == file.path) {
                        viewModel.selectedFilePath = file.path
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func filterChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.monospaced().weight(.medium))
                .lineLimit(1)
                .padding(.horizontal, PipiSpacing.medium)
                .padding(.vertical, 6)
                .foregroundStyle(isSelected ? PipiColor.bgCanvas : PipiColor.textSecondary)
                .background(isSelected ? PipiColor.textPrimary : PipiColor.bgSurface, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func noticeBanner(_ text: String, isError: Bool) -> some View {
        HStack(spacing: PipiSpacing.small) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(isError ? PipiColor.semanticDanger : PipiColor.semanticPending)
            Text(text)
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(PipiSpacing.medium)
        .background(
            (isError ? PipiColor.semanticDanger : PipiColor.semanticPending).opacity(0.12),
            in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous)
        )
    }

    private func errorState(_ message: String) -> some View {
        ContentUnavailableView {
            Label(
                isHostOnline ? "无法拉取 Git Diff" : "宿主机当前离线",
                systemImage: isHostOnline ? "exclamationmark.triangle" : "wifi.slash"
            )
        } description: {
            Text(message)
        } actions: {
            Button("重试加载") {
                Task {
                    await appStore.reconnectHost(hostId: viewModel.route.sessionKey.hostId)
                    await viewModel.load(using: appStore)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(PipiColor.accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Helpers

    private var targetBinding: Binding<DiffReviewTarget> {
        Binding(
            get: { viewModel.selectedTarget },
            set: { newTarget in
                guard newTarget != viewModel.selectedTarget else { return }
                Task {
                    await viewModel.load(using: appStore, target: newTarget)
                }
            }
        )
    }

    private var hostDisplayName: String {
        appStore.hostName(for: viewModel.route.sessionKey.hostId)
    }

    private var isHostOnline: Bool {
        appStore.runtimeByHostId[viewModel.route.sessionKey.hostId]?.isOnline ?? false
    }

    private var isSessionRunning: Bool {
        guard let state = appStore.workspace.sessionsByKey[viewModel.route.sessionKey]?.state else {
            return false
        }
        return state == .running || state == .waitingReview || state == .waitingUI
    }
}

/// 底部原生 Liquid Glass 双操作栏（视觉对齐 `PlanApprovalDock`）。
private struct DiffApprovalDock: View {
    let commentCount: Int
    let isSubmitting: Bool
    let onSubmitComments: () -> Void
    let onApprove: () -> Void

    var body: some View {
        PipiGlassGroup(spacing: PipiSpacing.small) {
            HStack(spacing: PipiSpacing.small) {
                Button(action: onSubmitComments) {
                    HStack(spacing: 6) {
                        Image(systemName: "text.bubble")
                        Text(commentCount > 0 ? "提交评论 (\(commentCount))" : "提交评论")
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

                Button(action: onApprove) {
                    HStack(spacing: 6) {
                        if isSubmitting {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Image(systemName: "checkmark")
                            Text("审阅通过")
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
            .padding(PipiSpacing.small)
            .pipiGlass(
                in: RoundedRectangle(cornerRadius: PipiRadius.floatingDock + 2, style: .continuous),
                interactive: false
            )
        }
        .frame(maxWidth: PipiSpacing.maxReadableWidth)
    }
}

#Preview("Diff 审阅 - 有改动含行级评论（浅色）") {
    NavigationStack {
        DiffReviewView(previewViewModel: DiffReviewViewModel.previewSample())
    }
    .environment(AppStore.preview(withSampleHosts: true))
    .preferredColorScheme(.light)
}

#Preview("Diff 审阅 - 深色模式") {
    NavigationStack {
        DiffReviewView(previewViewModel: DiffReviewViewModel.previewSample())
    }
    .environment(AppStore.preview(withSampleHosts: true))
    .preferredColorScheme(.dark)
}

#Preview("Diff 审阅 - 无改动空态") {
    NavigationStack {
        DiffReviewView(previewViewModel: DiffReviewViewModel.previewSample(empty: true))
    }
    .environment(AppStore.preview(withSampleHosts: true))
    .preferredColorScheme(.light)
}
