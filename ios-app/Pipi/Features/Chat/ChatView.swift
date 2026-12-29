import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 极简高性能流式对话页（`docs/ios-design.md §2.6`）。
///
/// 职责边界：
/// - 进场挂载 `session.attach(lastSeq:)` 并恢复本地草稿，离场自动刷盘草稿并 `session.detach`；
/// - 消费 33ms `DeltaCoalescer` 聚合后的消息流，用户上滑浏览历史时绝不抢滚动条并浮现「回到底部」玻璃圆钮；
/// - 支持空闲 `prompt`、运行中排队、插话与确认停止；
/// - 收到阻塞型 `session.ui_request` 自动弹出原生 `UIRequestSheet`。
struct ChatView: View {
    @Environment(AppStore.self) private var appStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let sessionKey: SessionKey
    var onOpenSession: ((SessionKey) -> Void)?

    @State private var draftText = ""
    @State private var stopRequested = false
    @State private var requestedTurn: ComposerInteraction?
    @State private var hasLoadedDraft = false
    @State private var isSending = false
    @State private var isAborting = false
    @State private var sendErrorMessage: String?
    @State private var isNearBottom = true
    @State private var scrollToBottomSignal = 0
    @State private var presentedUIRequest: PendingUIRequestItem?
    @State private var dismissedUIRequestId: String?
    @State private var abortFeedbackTrigger = 0
    @State private var sendFeedbackTrigger = 0
    @State private var showCreateReplacementSheet = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .bottom) {
            PipiColor.bgCanvas
                .ignoresSafeArea()

            VStack(spacing: 0) {
                if let review = activePendingReview {
                    ChatPendingPlanBanner(review: review)
                        .padding(.horizontal, PipiSpacing.medium)
                        .padding(.top, PipiSpacing.small)
                }

                if let gitStatus = sessionSummary?.gitStatus, gitStatus.isGitRepo {
                    GitStatusBar(
                        status: gitStatus,
                        sessionKey: sessionKey,
                        projectName: sessionSummary?.projectName ?? sessionKey.sessionId
                    )
                    .padding(.horizontal, PipiSpacing.medium)
                    .padding(.top, PipiSpacing.small)
                }

                MessageListView(
                    messages: streamState.messages,
                    sessionState: sessionSummary?.state ?? .idle,
                    isInitialSyncing: streamState.isInitialSyncing,
                    prependGeneration: streamState.prependGeneration,
                    hasMoreHistory: streamState.hasMoreHistory,
                    isLoadingHistory: streamState.isLoadingHistory,
                    historyError: streamState.historyError,
                    snapshotNotice: streamState.snapshotNotice,
                    hasSeqGap: streamState.hasSeqGap,
                    wrapCodeLines: appStore.preferences.wrapCodeLines,
                    toolCardDefaultState: appStore.preferences.toolCardDefaultState,
                    hapticsEnabled: appStore.preferences.hapticsEnabled,
                    isNearBottom: $isNearBottom,
                    scrollToBottomSignal: scrollToBottomSignal,
                    onLoadOlder: {
                        Task {
                            await appStore.loadOlderEvents(for: sessionKey)
                        }
                    }
                )
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .trailing, spacing: PipiSpacing.small) {
                if !isNearBottom {
                    ChatScrollToBottomButton {
                        scrollToBottomSignal += 1
                    }
                    .padding(.trailing, PipiSpacing.large)
                    .transition(.scale.combined(with: .opacity))
                }

                if isReadOnlyHistoricalSession {
                    ReadOnlyHistoricalSessionBar {
                        showCreateReplacementSheet = true
                    }
                    .padding(.horizontal, PipiSpacing.medium)
                    .padding(.bottom, PipiSpacing.small)
                } else {
                    ComposerBar(
                        text: $draftText,
                        interaction: interaction,
                        isAborting: isAborting,
                        haptics: appStore.preferences.hapticsEnabled,
                        requestStop: {
                            requestedTurn = interaction
                            stopRequested = true
                        },
                        isHostOffline: !isHostOnline,
                        isSending: isSending,
                        errorMessage: sendErrorMessage,
                        onDismissError: { sendErrorMessage = nil },
                        onSend: submitMessage
                    )
                    .id(sessionKey)
                    .alert("停止当前任务？", isPresented: $stopRequested) {
                        Button("停止任务", role: .destructive) {
                            guard requestedTurn?.canStop(current: interaction, enabled: isHostOnline) == true else { return }
                            triggerAbort()
                        }
                        Button("取消", role: .cancel) {}
                    }
                    .padding(.horizontal, PipiSpacing.medium)
                    .padding(.bottom, PipiSpacing.small)
                }
            }
            .animation(PipiMotion.standard(reduceMotion: reduceMotion), value: isNearBottom)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                chatHeaderTitle
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let uiRequest = activePendingUIRequest {
                    Button {
                        presentedUIRequest = uiRequest
                    } label: {
                        Text("待确认")
                            .font(PipiTypography.caption.weight(.semibold))
                            .foregroundStyle(PipiColor.semanticPending)
                    }
                    .accessibilityLabel("查看待确认事项")
                }

            }
        }
        .task(id: sessionKey) {
            await loadDraftAndAttach()
        }
        .onDisappear {
            stopRequested = false
            let key = sessionKey
            let textToPersist = draftText
            Task {
                if hasLoadedDraft {
                    await appStore.saveDraftImmediately(for: key, text: textToPersist)
                }
                await appStore.detachSession(key)
            }
        }
        .onChange(of: draftText) { _, newValue in
            guard hasLoadedDraft else { return }
            let key = sessionKey
            Task {
                await appStore.scheduleDraftSave(for: key, text: newValue)
            }
        }
        .onChange(of: activePendingUIRequest?.id) { _, _ in
            presentPendingUIRequestIfNeeded()
        }
        .onChange(of: interaction) { stopRequested = false }
        .onChange(of: sessionKey) { stopRequested = false }
        .onChange(of: isHostOnline) { stopRequested = false }
        .sheet(item: $presentedUIRequest) { item in
            UIRequestSheet(
                item: item,
                onDefer: {
                    dismissedUIRequestId = item.id
                    presentedUIRequest = nil
                },
                onResolved: {
                    dismissedUIRequestId = nil
                    presentedUIRequest = nil
                }
            )
        }
        .sheet(isPresented: $showCreateReplacementSheet) {
            CreateSessionSheet(
                lockedHostId: sessionKey.hostId,
                onOpenHosts: {
                    showCreateReplacementSheet = false
                    dismiss()
                },
                onCreated: { newKey in
                    showCreateReplacementSheet = false
                    if let onOpenSession {
                        onOpenSession(newKey)
                    } else {
                        dismiss()
                    }
                }
            )
        }
        .sensoryFeedback(.warning, trigger: abortFeedbackTrigger)
        .sensoryFeedback(.selection, trigger: sendFeedbackTrigger)
    }

    // MARK: - 派生状态

    private var sessionSummary: SessionSummary? {
        appStore.workspace.sessionsByKey[sessionKey]
    }

    private var streamState: SessionStreamState {
        appStore.workspace.streamsByKey[sessionKey] ?? SessionStreamState(key: sessionKey)
    }

    private var activePendingReview: PendingReviewItem? {
        appStore.workspace.pendingReview(for: sessionKey)
    }

    private var activePendingUIRequest: PendingUIRequestItem? {
        appStore.workspace.pendingUIRequest(for: sessionKey)
    }

    private var hostName: String {
        appStore.hostName(for: sessionKey.hostId)
    }

    private var isHostOnline: Bool {
        appStore.runtimeByHostId[sessionKey.hostId]?.isOnline ?? false
    }

    private var isHistoricalSession: Bool {
        sessionSummary?.state == .closed
    }

    private var isReadOnlyHistoricalSession: Bool {
        isHostOnline && isHistoricalSession && sessionSummary?.resumable != true
    }

    private var isSessionRunning: Bool {
        guard let state = sessionSummary?.state else { return false }
        return state == .running || state == .waitingReview || state == .waitingUI
    }

    private var interaction: ComposerInteraction {
        ComposerInteraction(running: isSessionRunning, turn: streamState.turnBoundary)
    }

    // MARK: - 子视图

    private var chatHeaderTitle: some View {
        VStack(spacing: 1) {
            HStack(spacing: 6) {
                PipiStatusDot(color: headerDotColor, size: 7)
                Text(headerTitle)
                    .font(PipiTypography.secondary.weight(.semibold))
                    .foregroundStyle(PipiColor.textPrimary)
                    .lineLimit(1)
            }

            Text(headerSubtitle)
                .font(.caption2.monospaced())
                .foregroundStyle(PipiColor.textSecondary)
                .lineLimit(1)
        }
    }

    private var headerDotColor: Color {
        guard isHostOnline else { return PipiColor.textSecondary }
        switch sessionSummary?.state {
        case .running:
            return PipiColor.accent
        case .waitingReview, .waitingUI:
            return PipiColor.semanticPending
        case .error:
            return PipiColor.semanticDanger
        case .closed:
            return PipiColor.textSecondary
        default:
            return PipiColor.semanticSuccess
        }
    }

    private var headerTitle: String {
        guard let summary = sessionSummary else { return sessionKey.sessionId }
        if summary.isScratchpad {
            let trimmed = summary.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed != "Scratchpad" {
                return trimmed
            }
            return "随手聊"
        }
        return summary.projectName
    }

    private var headerSubtitle: String {
        var parts = [hostName]
        if sessionSummary?.mode == .planOnly {
            parts.append("仅计划")
        }
        if isHistoricalSession, isHostOnline {
            parts.append("历史会话")
        }
        if !isHostOnline {
            parts.append("离线")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 交互动作

    private func loadDraftAndAttach() async {
        hasLoadedDraft = false
        sendErrorMessage = nil
        draftText = await appStore.loadDraft(for: sessionKey)
        hasLoadedDraft = true
        await appStore.attachSession(sessionKey)
        await appStore.pruneExpiredUIRequests()
        presentPendingUIRequestIfNeeded(forceIfAutoTarget: true)
    }

    private func presentPendingUIRequestIfNeeded(forceIfAutoTarget: Bool = false) {
        guard let item = activePendingUIRequest else {
            presentedUIRequest = nil
            return
        }
        let isAutoTarget = appStore.pendingAutoPresentUIRequestId == item.request.requestId
        if isAutoTarget {
            appStore.pendingAutoPresentUIRequestId = nil
        }
        if forceIfAutoTarget && isAutoTarget {
            dismissedUIRequestId = nil
            presentedUIRequest = item
            return
        }
        if dismissedUIRequestId != item.id, presentedUIRequest?.id != item.id {
            presentedUIRequest = item
        }
    }

    private func submitMessage(_ delivery: ChatDeliveryMode) {
        guard isHostOnline, !isAborting, (delivery != .prompt) == isSessionRunning else { return }
        let textToSend = draftText
        guard !textToSend.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isSending else {
            return
        }
        isSending = true
        sendErrorMessage = nil
        if appStore.preferences.hapticsEnabled {
            sendFeedbackTrigger += 1
        }

        Task {
            do {
                try await appStore.sendMessage(
                    for: sessionKey,
                    text: textToSend,
                    runningDelivery: delivery
                )
                draftText = ""
                isSending = false
                scrollToBottomSignal += 1
            } catch {
                isSending = false
                sendErrorMessage = error.localizedDescription
            }
        }
    }

    private func triggerAbort() {
        guard isSessionRunning, isHostOnline, !isSending, !isAborting else { return }
        isAborting = true
        if appStore.preferences.hapticsEnabled {
            abortFeedbackTrigger += 1
        }
        Task {
            do {
                try await appStore.abortSession(sessionKey)
            } catch {
                sendErrorMessage = error.localizedDescription
            }
            isAborting = false
        }
    }
}

private struct ChatPendingPlanBanner: View {
    let review: PendingReviewItem

    var body: some View {
        NavigationLink(value: AppRoute.planReview(PlanReviewTarget(pendingItem: review))) {
            HStack(spacing: PipiSpacing.medium) {
                PipiStatusDot(color: PipiColor.semanticPending, size: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text("待审阅")
                        .font(PipiTypography.caption.weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)
                    Text(review.review.title.isEmpty ? review.projectDisplayName : review.review.title)
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .padding(.horizontal, PipiSpacing.medium + 2)
            .padding(.vertical, PipiSpacing.small + 2)
            .pipiGlass(in: RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous), interactive: true)
        }
        .buttonStyle(.plain)
    }
}

private struct ChatScrollToBottomButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(PipiColor.textPrimary)
                .frame(width: 38, height: 38)
                .pipiGlass(in: Circle(), interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("回到底部")
    }
}

private struct ReadOnlyHistoricalSessionBar: View {
    let onCreateSession: () -> Void

    var body: some View {
        HStack(spacing: PipiSpacing.medium) {
            Text("历史会话（仅可查看）")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
            Spacer()
            Button("新建会话", action: onCreateSession)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, PipiSpacing.medium)
        .padding(.vertical, PipiSpacing.small + 2)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
        )
    }
}

#Preview("对话流 - 运行中含待审（浅色）") {
    let store = AppStore.preview(withSampleHosts: true)
    let key = SessionKey(
        hostId: "9a1f2b3c-1111-4222-8333-444455556666",
        sessionId: "sess_preview_01"
    )
    NavigationStack {
        ChatView(sessionKey: key)
    }
    .environment(store)
    .preferredColorScheme(.light)
}

#Preview("对话流 - 深色模式") {
    let store = AppStore.preview(withSampleHosts: true)
    let key = SessionKey(
        hostId: "9a1f2b3c-1111-4222-8333-444455556666",
        sessionId: "sess_preview_01"
    )
    NavigationStack {
        ChatView(sessionKey: key)
    }
    .environment(store)
    .preferredColorScheme(.dark)
}

#Preview("对话流 - 空白会话") {
    let store = AppStore.preview(withSampleHosts: true)
    let key = SessionKey(
        hostId: "9a1f2b3c-1111-4222-8333-444455556666",
        sessionId: "sess_preview_sp"
    )
    NavigationStack {
        ChatView(sessionKey: key)
    }
    .environment(store)
}
