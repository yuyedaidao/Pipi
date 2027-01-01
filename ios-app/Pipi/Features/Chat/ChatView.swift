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
    @Environment(AppStore.self) var appStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let sessionKey: SessionKey
    var onOpenSession: ((SessionKey) -> Void)?

    @State var draftText = ""
    @State var textSelection: TextSelection?
    @State var stopRequested = false
    @State var requestedTurn: ComposerInteraction?
    @State private var hasLoadedDraft = false
    @State var isSending = false
    @State var isAborting = false
    @State var sendErrorMessage: String?
    @State private var isNearBottom = true
    @State var scrollToBottomSignal = 0
    @State private var presentedUIRequest: PendingUIRequestItem?
    @State private var dismissedUIRequestId: String?
    @State var abortFeedbackTrigger = 0
    @State var sendFeedbackTrigger = 0
    @State private var renameFeedbackTrigger = 0
    @State var showCreateReplacementSheet = false
    @State private var showRenameAlert = false
    @State private var renameDraft = ""
    @State private var isRenamingSession = false
    @State private var renameErrorMessage: String?
    @State var capabilities: SessionCapabilitiesResponse?
    @State var isLoadingCapabilities = false
    @State var capabilitiesError: String?
    @State var showModelSheet = false
    @State var activeComposerSheet: ComposerMenuSheetKind?
    @State var selectedTextMessage: ChatSelectableMessagePayload?
    @State var isUpdatingModel = false
    @State var isUpdatingThinking = false
    @State var dismissedAutocompleteKey: String?
    @State var mentionFiles: [WorkspaceFileEntry] = []
    @State var isSearchingFiles = false
    @State var mentionErrorMessage: String?
    @State var fileSearchTask: Task<Void, Never>?
    @State private var viewModel: ChatSessionViewModel
    @FocusState var isComposerFocused: Bool
    @Environment(\.dismiss) private var dismiss

    init(sessionKey: SessionKey, onOpenSession: ((SessionKey) -> Void)? = nil) {
        self.sessionKey = sessionKey
        self.onOpenSession = onOpenSession
        _viewModel = State(initialValue: ChatSessionViewModel(sessionKey: sessionKey))
    }

    var body: some View {
        VStack(spacing: 0) {
            topBannersSection

            MessageListView(
                sessionKey: sessionKey,
                streamState: streamState,
                sessionState: sessionSummary?.state ?? .idle,
                renderConfig: ChatTranscriptRenderConfig(
                    wrapCodeLines: appStore.preferences.wrapCodeLines,
                    toolCardDefaultState: appStore.preferences.toolCardDefaultState,
                    hapticsEnabled: appStore.preferences.hapticsEnabled
                ),
                expansionState: viewModel.transcriptExpansion,
                isNearBottom: $isNearBottom,
                scrollToBottomSignal: scrollToBottomSignal,
                onLoadOlder: {
                    Task {
                        await appStore.loadOlderEvents(for: sessionKey)
                    }
                },
                onToggleThinking: { entryId in
                    viewModel.toggleThinking(entryId)
                },
                onToggleToolEntry: { entryId, singleToolId, defaultExpanded in
                    viewModel.toggleToolEntry(
                        entryId,
                        singleToolId: singleToolId,
                        defaultExpanded: defaultExpanded
                    )
                },
                onToggleToolStep: { toolId in
                    viewModel.toggleToolStep(toolId)
                },
                onShowFullToolOutput: { toolId in
                    viewModel.showFullToolOutput(for: toolId)
                },
                onSelectMessageText: { messageId in
                    presentTextSelectionSheet(for: messageId)
                }
            )
            .overlay(alignment: .bottom) {
                if let trayMode = autocompleteTrayMode {
                    ComposerAutocompleteTray(
                        mode: trayMode,
                        onSelectCommand: applySelectedCommand,
                        onSelectFile: applySelectedFile,
                        onRetry: retryActiveAutocomplete,
                        onDismiss: {
                            dismissedAutocompleteKey = activeAutocompleteTrigger?.identityKey
                        }
                    )
                    .padding(.horizontal, PipiSpacing.medium)
                    .padding(.bottom, PipiSpacing.small)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if !isNearBottom {
                    ChatScrollToBottomButton {
                        scrollToBottomSignal += 1
                    }
                    .padding(.bottom, PipiSpacing.medium)
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(PipiMotion.standard(reduceMotion: reduceMotion), value: isNearBottom)
            .animation(PipiMotion.standard(reduceMotion: reduceMotion), value: autocompleteTrayMode != nil)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(PipiColor.bgCanvas.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomComposerInset
        }
        .navigationTitle(headerTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                ChatHeaderTitleView(
                    title: headerTitle,
                    subtitle: headerSubtitle,
                    dotColor: ChatHeaderFormatter.dotColor(
                        for: sessionSummary?.state,
                        isHostOnline: isHostOnline
                    )
                )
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

                ChatMoreMenu(
                    isScratchpad: sessionSummary?.isScratchpad == true,
                    gitStatus: sessionSummary?.gitStatus,
                    isHostOnline: isHostOnline,
                    isRenaming: isRenamingSession,
                    onOpenDiff: openDiffReview,
                    onRename: beginRenameSession
                )
            }
        }
        .task(id: sessionKey) {
            if viewModel.sessionKey != sessionKey {
                viewModel = ChatSessionViewModel(sessionKey: sessionKey)
            }
            appStore.registerChatViewModel(viewModel)
            await loadDraftAndAttach()
        }
        .onDisappear {
            stopRequested = false
            fileSearchTask?.cancel()
            fileSearchTask = nil
            let key = sessionKey
            let textToPersist = draftText
            let shouldDetach = !appStore.isChatSessionInNavigationStack(key)
            let trackedViewModel = viewModel
            Task {
                if hasLoadedDraft {
                    await appStore.saveDraftImmediately(for: key, text: textToPersist)
                }
                if shouldDetach {
                    appStore.unregisterChatViewModel(for: key, identity: trackedViewModel)
                    await appStore.detachSession(key)
                }
            }
        }
        .onChange(of: draftText) { _, newValue in
            guard hasLoadedDraft else { return }
            handleAutocompleteStateChange()
            let key = sessionKey
            Task {
                await appStore.scheduleDraftSave(for: key, text: newValue)
            }
        }
        .onChange(of: textSelection) { _, _ in
            guard hasLoadedDraft else { return }
            handleAutocompleteStateChange()
        }
        .onChange(of: sessionSummary?.model) { _, _ in
            syncCapabilitiesFromSummary(sessionSummary)
        }
        .onChange(of: sessionSummary?.thinkingLevel) { _, _ in
            syncCapabilitiesFromSummary(sessionSummary)
        }
        .onChange(of: sessionSummary?.state) { oldState, newState in
            if oldState == .closed && newState != .closed {
                Task { await loadCapabilitiesIfNeeded(force: true) }
            }
        }
        .onChange(of: activePendingUIRequest?.id) { _, _ in
            presentPendingUIRequestIfNeeded()
        }
        .onChange(of: interaction) { stopRequested = false }
        .onChange(of: sessionKey) {
            stopRequested = false
            activeComposerSheet = nil
            selectedTextMessage = nil
            capabilities = nil
            capabilitiesError = nil
            dismissedAutocompleteKey = nil
            mentionFiles = []
            mentionErrorMessage = nil
            textSelection = nil
        }
        .onChange(of: isHostOnline) { stopRequested = false }
        .sheet(isPresented: $showModelSheet) {
            ComposerModelSheet(
                capabilities: capabilities,
                isLoading: isLoadingCapabilities,
                errorMessage: capabilitiesError,
                isUpdatingModel: isUpdatingModel,
                isUpdatingThinking: isUpdatingThinking,
                recentModelKeys: appStore.preferences.recentModelKeys,
                onRetry: {
                    Task { await loadCapabilitiesIfNeeded(force: true) }
                },
                onSelectModel: handleSelectModel,
                onSelectThinkingLevel: handleSelectThinkingLevel
            )
        }
        .sheet(item: $activeComposerSheet) { kind in
            composerMenuSheetContent(for: kind)
        }
        .sheet(item: $selectedTextMessage) { payload in
            ChatMessageSelectTextSheet(
                payload: payload,
                hapticsEnabled: appStore.preferences.hapticsEnabled
            )
        }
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
        .alert("重命名会话", isPresented: $showRenameAlert) {
            TextField("会话名称", text: $renameDraft)
            Button("保存") {
                submitSessionRename()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("为当前会话设置新的显示名称。")
        }
        .alert(
            "无法重命名会话",
            isPresented: Binding(
                get: { renameErrorMessage != nil },
                set: { if !$0 { renameErrorMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) {
                renameErrorMessage = nil
            }
        } message: {
            Text(renameErrorMessage ?? "")
        }
        .sensoryFeedback(.warning, trigger: abortFeedbackTrigger)
        .sensoryFeedback(.selection, trigger: sendFeedbackTrigger)
        .sensoryFeedback(.success, trigger: renameFeedbackTrigger)
    }
}

extension ChatView {
    // MARK: - 派生状态

    var sessionSummary: SessionSummary? {
        viewModel.summary
    }

    var streamState: SessionStreamState {
        viewModel.streamState
    }

    private var activePendingReview: PendingReviewItem? {
        viewModel.pendingReview
    }

    private var activePendingUIRequest: PendingUIRequestItem? {
        viewModel.pendingUIRequest
    }

    private var hostName: String {
        viewModel.hostName.isEmpty ? sessionKey.hostId : viewModel.hostName
    }

    var isHostOnline: Bool {
        viewModel.isHostOnline
    }

    var isHistoricalSession: Bool {
        sessionSummary?.state == .closed
    }

    var isReadOnlyHistoricalSession: Bool {
        isHostOnline && isHistoricalSession && sessionSummary?.resumable != true
    }

    var isSessionRunning: Bool {
        guard let state = sessionSummary?.state else { return false }
        return state == .running || state == .waitingReview || state == .waitingUI
    }

    var interaction: ComposerInteraction {
        ComposerInteraction(running: isSessionRunning, turn: streamState.turnBoundary)
    }

    private var topBannersSection: some View {
        let hasReview = activePendingReview != nil
        return VStack(spacing: PipiSpacing.small) {
            if let review = activePendingReview {
                ChatPendingPlanBanner(review: review)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.horizontal, PipiSpacing.medium)
        .padding(.top, hasReview ? PipiSpacing.small : 0)
        .frame(maxWidth: PipiSpacing.maxReadableWidth)
        .frame(maxWidth: .infinity)
        .animation(
            PipiMotion.standard(reduceMotion: reduceMotion),
            value: activePendingReview?.id ?? ""
        )
    }

    private var headerTitle: String {
        ChatHeaderFormatter.title(for: sessionSummary, fallbackSessionId: sessionKey.sessionId)
    }

    private var headerSubtitle: String {
        ChatHeaderFormatter.subtitle(
            for: sessionSummary,
            hostName: hostName,
            isHostOnline: isHostOnline
        )
    }

    // MARK: - 交互动作

    private func openDiffReview() {
        isComposerFocused = false
        let route = DiffReviewRoute(
            sessionKey: sessionKey,
            projectName: sessionSummary?.projectName ?? sessionKey.sessionId,
            initialStatus: sessionSummary?.gitStatus
        )
        appStore.navigationRoutes.append(.diffReview(route))
    }

    private func beginRenameSession() {
        isComposerFocused = false
        renameErrorMessage = nil
        renameDraft = ChatHeaderFormatter.explicitTitle(for: sessionSummary) ?? ""
        showRenameAlert = true
    }

    private func submitSessionRename() {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRenamingSession else { return }
        isRenamingSession = true
        renameErrorMessage = nil
        Task {
            do {
                try await appStore.renameSession(sessionKey, title: trimmed)
                if appStore.preferences.hapticsEnabled {
                    renameFeedbackTrigger += 1
                }
            } catch {
                renameErrorMessage = error.localizedDescription
            }
            isRenamingSession = false
        }
    }

    private func loadDraftAndAttach() async {
        hasLoadedDraft = false
        sendErrorMessage = nil
        draftText = await appStore.loadDraft(for: sessionKey)
        hasLoadedDraft = true
        await appStore.attachSession(sessionKey)
        await appStore.pruneExpiredUIRequests()
        presentPendingUIRequestIfNeeded(forceIfAutoTarget: true)
        await loadCapabilitiesIfNeeded()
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
            isComposerFocused = false
            presentedUIRequest = item
            return
        }
        if dismissedUIRequestId != item.id, presentedUIRequest?.id != item.id {
            isComposerFocused = false
            presentedUIRequest = item
        }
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
