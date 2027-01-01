import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

extension ChatView {
    // MARK: - 底部输入卡与提交控制

    @ViewBuilder
    var bottomComposerInset: some View {
        if isReadOnlyHistoricalSession {
            ReadOnlyHistoricalSessionBar {
                showCreateReplacementSheet = true
            }
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.bottom, PipiSpacing.small)
        } else {
            ComposerBar(
                text: $draftText,
                textSelection: $textSelection,
                isFocused: $isComposerFocused,
                interaction: interaction,
                isAborting: isAborting,
                haptics: appStore.preferences.hapticsEnabled,
                modelChipTitle: modelChipTitle,
                isModelChipEnabled: isModelChipEnabled,
                isModelLoading: isUpdatingModel || isUpdatingThinking,
                isHostOffline: !isHostOnline,
                isSending: isSending,
                errorMessage: sendErrorMessage,
                requestStop: {
                    requestedTurn = interaction
                    stopRequested = true
                },
                onTapModelChip: handleTapModelChip,
                onSelectSlashMenu: handleSelectSlashMenu,
                onSelectMentionMenu: handleSelectMentionMenu,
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

    func submitMessage(_ delivery: ChatDeliveryMode) {
        guard isHostOnline, !isAborting, (delivery != .prompt) == isSessionRunning else { return }
        let textToSend = draftText
        guard !textToSend.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isSending else {
            return
        }

        let compactCheck = ComposerAutocompleteParser.parseCompactSubmission(textToSend)
        if compactCheck.isCompact {
            guard !isSessionRunning else {
                sendErrorMessage = "当前任务运行中，请等待完成或停止后再执行 /compact"
                return
            }
            submitCompact(instructions: compactCheck.customInstructions)
            return
        }

        isComposerFocused = false
        isSending = true
        sendErrorMessage = nil
        dismissedAutocompleteKey = nil
        if appStore.preferences.hapticsEnabled {
            sendFeedbackTrigger += 1
        }
        if let cmdName = ComposerAutocompleteParser.extractLeadingCommandName(from: textToSend) {
            appStore.recordRecentSlashCommand(cmdName)
        }

        Task {
            do {
                try await appStore.sendMessage(
                    for: sessionKey,
                    text: textToSend,
                    runningDelivery: delivery
                )
                draftText = ""
                textSelection = nil
                isSending = false
                scrollToBottomSignal += 1
            } catch {
                isSending = false
                sendErrorMessage = error.localizedDescription
            }
        }
    }

    func submitCompact(instructions: String?) {
        isComposerFocused = false
        isSending = true
        sendErrorMessage = nil
        dismissedAutocompleteKey = nil
        if appStore.preferences.hapticsEnabled {
            sendFeedbackTrigger += 1
        }
        Task {
            do {
                try await appStore.compactSession(for: sessionKey, customInstructions: instructions)
                draftText = ""
                textSelection = nil
            } catch {
                sendErrorMessage = error.localizedDescription
            }
            isSending = false
        }
    }

    func triggerAbort() {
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

    // MARK: - 模型芯片与能力发现

    var modelChipTitle: String {
        let modelId = capabilities?.currentModelId.isEmpty == false
            ? capabilities?.currentModelId
            : sessionSummary?.model
        let modelName = capabilities?.currentModelName.isEmpty == false
            ? capabilities?.currentModelName
            : nil
        let provider = capabilities?.currentProvider.isEmpty == false
            ? capabilities?.currentProvider
            : sessionSummary?.modelProvider
        let thinking = sessionSummary?.thinkingLevel?.isEmpty == false
            ? sessionSummary?.thinkingLevel
            : capabilities?.thinkingLevel
        let showThinking: Bool
        if let levels = capabilities?.availableThinkingLevels, !levels.isEmpty {
            showThinking = levels.count > 1 || levels.first?.lowercased() != "off"
        } else {
            showThinking = true
        }
        return ThinkingLevelDisplay.compositeChipTitle(
            modelName: modelName,
            modelId: modelId,
            provider: provider,
            thinkingLevel: thinking,
            showThinking: showThinking
        )
    }

    var isModelChipEnabled: Bool {
        isHostOnline && !isHistoricalSession && !isSending
    }

    var activeAutocompleteTrigger: ComposerAutocompleteTrigger? {
        guard isHostOnline, !isReadOnlyHistoricalSession else { return nil }
        let offset = currentCursorOffset()
        guard let trigger = ComposerAutocompleteParser.detectTrigger(in: draftText, cursorOffset: offset) else {
            return nil
        }
        if dismissedAutocompleteKey == trigger.identityKey {
            return nil
        }
        return trigger
    }

    var autocompleteTrayMode: ComposerAutocompleteTray.Mode? {
        guard let trigger = activeAutocompleteTrigger else { return nil }
        switch trigger {
        case let .slash(query, _, _):
            let filtered = ComposerAutocompleteParser.filterCommands(
                capabilities?.commands ?? [],
                query: query,
                recentNames: appStore.preferences.recentSlashCommands
            )
            return .slash(
                commands: filtered,
                isLoading: isLoadingCapabilities,
                errorMessage: capabilities == nil ? capabilitiesError : nil
            )
        case let .mention(query, _, _):
            return .mention(
                files: mentionFiles,
                isLoading: isSearchingFiles,
                query: query,
                errorMessage: mentionErrorMessage
            )
        }
    }

    func currentCursorOffset() -> Int {
        guard let selection = textSelection,
              case let .selection(range) = selection.indices
        else {
            return draftText.count
        }
        let clampedLower = min(max(range.lowerBound, draftText.startIndex), draftText.endIndex)
        return draftText.distance(from: draftText.startIndex, to: clampedLower)
    }

    func moveCursor(to offset: Int) {
        let safeOffset = min(max(offset, 0), draftText.count)
        let idx = draftText.index(draftText.startIndex, offsetBy: safeOffset)
        textSelection = TextSelection(insertionPoint: idx)
    }

    func loadCapabilitiesIfNeeded(force: Bool = false) async {
        guard isHostOnline, !isHistoricalSession else { return }
        if !force && capabilities != nil { return }
        if isLoadingCapabilities { return }
        isLoadingCapabilities = true
        capabilitiesError = nil
        do {
            let fetched = try await appStore.fetchSessionCapabilities(for: sessionKey)
            capabilities = fetched
            capabilitiesError = nil
        } catch {
            capabilitiesError = error.localizedDescription
        }
        isLoadingCapabilities = false
    }

    func handleTapModelChip() {
        isComposerFocused = false
        showModelSheet = true
        Task {
            await loadCapabilitiesIfNeeded(force: capabilities == nil)
        }
    }

    func handleSelectModel(_ model: ModelDescriptor) {
        guard !isUpdatingModel else { return }
        isUpdatingModel = true
        capabilitiesError = nil
        Task {
            do {
                let result = try await appStore.setSessionModel(
                    for: sessionKey,
                    provider: model.provider,
                    modelId: model.id
                )
                if let current = capabilities {
                    capabilities = current.updatingModel(result)
                }
                if appStore.preferences.hapticsEnabled {
                    sendFeedbackTrigger += 1
                }
            } catch {
                capabilitiesError = error.localizedDescription
            }
            isUpdatingModel = false
        }
    }

    func handleSelectThinkingLevel(_ level: String) {
        guard !isUpdatingThinking else { return }
        isUpdatingThinking = true
        capabilitiesError = nil
        Task {
            do {
                let result = try await appStore.setSessionThinkingLevel(for: sessionKey, level: level)
                if let current = capabilities {
                    capabilities = current.updatingThinkingLevel(result.thinkingLevel)
                }
                if appStore.preferences.hapticsEnabled {
                    sendFeedbackTrigger += 1
                }
            } catch {
                capabilitiesError = error.localizedDescription
            }
            isUpdatingThinking = false
        }
    }

    // MARK: - `+` 菜单与浮层补全

    func handleSelectSlashMenu() {
        presentComposerSheet(.slashCommands)
    }

    func handleSelectMentionMenu() {
        presentComposerSheet(.fileMentions)
    }

    func retryActiveAutocomplete() {
        guard let trigger = activeAutocompleteTrigger else { return }
        switch trigger {
        case .slash:
            Task { await loadCapabilitiesIfNeeded(force: true) }
        case let .mention(query, _, _):
            scheduleMentionSearch(query: query)
        }
    }

    func handleAutocompleteStateChange() {
        guard let trigger = activeAutocompleteTrigger else {
            fileSearchTask?.cancel()
            fileSearchTask = nil
            isSearchingFiles = false
            return
        }
        switch trigger {
        case .slash:
            fileSearchTask?.cancel()
            fileSearchTask = nil
            isSearchingFiles = false
            if capabilities == nil && !isLoadingCapabilities {
                Task { await loadCapabilitiesIfNeeded() }
            }
        case let .mention(query, _, _):
            scheduleMentionSearch(query: query)
        }
    }

    func scheduleMentionSearch(query: String) {
        fileSearchTask?.cancel()
        let targetKey = sessionKey
        isSearchingFiles = true
        mentionErrorMessage = nil
        fileSearchTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            do {
                let response = try await appStore.searchSessionFiles(for: targetKey, query: query, limit: 50)
                guard !Task.isCancelled else { return }
                mentionFiles = response.files
                mentionErrorMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                mentionFiles = []
                mentionErrorMessage = error.localizedDescription
            }
            isSearchingFiles = false
        }
    }

    func applySelectedCommand(_ command: SlashCommandDescriptor) {
        appStore.recordRecentSlashCommand(command.name)
        guard let trigger = activeAutocompleteTrigger else { return }
        if case let .slash(_, start, end) = trigger {
            let applied = ComposerAutocompleteParser.applyCompletion(
                in: draftText,
                startOffset: start,
                endOffset: end,
                insertion: "/\(command.name) "
            )
            draftText = applied.text
            moveCursor(to: applied.cursorOffset)
            dismissedAutocompleteKey = nil
            isComposerFocused = true
        }
    }

    func applySelectedFile(_ entry: WorkspaceFileEntry) {
        guard let trigger = activeAutocompleteTrigger else { return }
        if case let .mention(_, start, end) = trigger {
            let applied = ComposerAutocompleteParser.applyCompletion(
                in: draftText,
                startOffset: start,
                endOffset: end,
                insertion: "@\(entry.path) "
            )
            draftText = applied.text
            moveCursor(to: applied.cursorOffset)
            dismissedAutocompleteKey = nil
            isComposerFocused = true
        }
    }

    func syncCapabilitiesFromSummary(_ summary: SessionSummary?) {
        guard let summary, let current = capabilities else { return }
        let nextModelId = summary.model ?? ""
        let nextProvider = summary.modelProvider ?? current.currentProvider
        let nextThinking = summary.thinkingLevel ?? current.thinkingLevel
        guard (!nextModelId.isEmpty && nextModelId != current.currentModelId)
            || nextThinking != current.thinkingLevel
            || nextProvider != current.currentProvider
        else { return }
        let matched = current.models.first { $0.provider == nextProvider && $0.id == nextModelId }
        capabilities = SessionCapabilitiesResponse(
            currentProvider: nextProvider,
            currentModelId: nextModelId.isEmpty ? current.currentModelId : nextModelId,
            currentModelName: matched?.name ?? (nextModelId.isEmpty ? current.currentModelName : nextModelId),
            thinkingLevel: nextThinking,
            availableThinkingLevels: matched?.availableThinkingLevels ?? current.availableThinkingLevels,
            models: current.models,
            commands: current.commands
        )
    }
}
