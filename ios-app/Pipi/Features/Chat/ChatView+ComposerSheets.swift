import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

enum ComposerMenuSheetKind: String, Identifiable {
    case slashCommands
    case fileMentions

    var id: String {
        rawValue
    }
}

extension ChatView {
    @ViewBuilder
    func composerMenuSheetContent(for kind: ComposerMenuSheetKind) -> some View {
        switch kind {
        case .slashCommands:
            ComposerSlashCommandsSheet(
                initialCommands: capabilities?.commands ?? [],
                recentNames: appStore.preferences.recentSlashCommands,
                loadCommands: {
                    let fetched = try await appStore.fetchSessionCapabilities(for: sessionKey)
                    capabilities = fetched
                    capabilitiesError = nil
                    return fetched.commands
                },
                onSelectCommand: applyCommandFromSheet
            )
        case .fileMentions:
            ComposerFileMentionsSheet(
                searchFiles: { query in
                    try await appStore.searchSessionFiles(
                        for: sessionKey,
                        query: query,
                        limit: 100
                    )
                },
                onSelectFile: applyFileFromSheet
            )
        }
    }

    func presentComposerSheet(_ kind: ComposerMenuSheetKind) {
        dismissedAutocompleteKey = nil
        isComposerFocused = false
        Task { @MainActor in
            // 留出 popover 收起帧，避免 UIKit 并发 presentation 被丢弃。
            try? await Task.sleep(for: .milliseconds(80))
            activeComposerSheet = kind
        }
    }

    func applyCommandFromSheet(_ command: SlashCommandDescriptor) {
        appStore.recordRecentSlashCommand(command.name)
        let insertion = "/\(command.name) "
        let targetOffset: Int
        let trimmedLeading = draftText.drop(while: \.isWhitespace)
        if trimmedLeading.isEmpty {
            draftText = insertion
            targetOffset = insertion.count
        } else if trimmedLeading.first == "/" {
            let leadingSpaces = draftText.count - trimmedLeading.count
            let tokenLength = trimmedLeading.prefix { !$0.isWhitespace }.count
            let applied = ComposerAutocompleteParser.applyCompletion(
                in: draftText,
                startOffset: leadingSpaces,
                endOffset: leadingSpaces + tokenLength,
                insertion: insertion
            )
            draftText = applied.text
            targetOffset = applied.cursorOffset
        } else {
            draftText = insertion + draftText
            targetOffset = insertion.count
        }
        dismissedAutocompleteKey = nil
        focusComposerAfterSheetDismiss(cursorOffset: targetOffset)
    }

    func applyFileFromSheet(_ entry: WorkspaceFileEntry) {
        let insertionToken = "@\(entry.path) "
        let targetOffset: Int
        if let trigger = activeAutocompleteTrigger, case let .mention(_, start, end) = trigger {
            let applied = ComposerAutocompleteParser.applyCompletion(
                in: draftText,
                startOffset: start,
                endOffset: end,
                insertion: insertionToken
            )
            draftText = applied.text
            targetOffset = applied.cursorOffset
        } else {
            let cursor = currentCursorOffset()
            let idx = draftText.index(draftText.startIndex, offsetBy: min(cursor, draftText.count))
            let needsLeadingSpace = idx > draftText.startIndex && !draftText[draftText.index(before: idx)].isWhitespace
            let insertion = needsLeadingSpace ? " \(insertionToken)" : insertionToken
            var updated = draftText
            updated.insert(contentsOf: insertion, at: idx)
            draftText = updated
            targetOffset = cursor + insertion.count
        }
        dismissedAutocompleteKey = nil
        focusComposerAfterSheetDismiss(cursorOffset: targetOffset)
    }

    func presentTextSelectionSheet(for messageId: String) {
        guard let message = streamState.messages.first(where: { $0.id == messageId }),
              let payload = ChatSelectableMessagePayload.from(message)
        else { return }
        isComposerFocused = false
        selectedTextMessage = payload
    }

    func focusComposerAfterSheetDismiss(cursorOffset: Int) {
        moveCursor(to: cursorOffset)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            isComposerFocused = true
            moveCursor(to: cursorOffset)
        }
    }
}
