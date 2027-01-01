import PipiMarkdown
import PipiProtocol
import PipiRuntime
import PipiStorage
import UIKit

extension ChatTranscriptSpacingTier {
    var topPadding: CGFloat {
        switch self {
        case .none:
            return 0
        case .intraAssistant:
            return PipiSpacing.medium
        case .interItem:
            return PipiSpacing.large
        }
    }
}

/// 供 8 类纯 UIKit `CellRegistration` 回调到协调器的交互路由。
@MainActor
struct ChatCollectionCellCallbacks {
    let lookupItem: (String) -> ChatTranscriptItem?
    let lookupAssistantMeta: (String) -> ChatTranscriptAssistantMeta?
    let onLoadOlder: () -> Void
    let onToggleThinking: (String, String) -> Void
    let onToggleToolEntry: (String, String, String?) -> Void
    let onToggleToolStep: (String, String) -> Void
    let onShowFullToolOutput: (String, String) -> Void
    let onSelectMessageText: (String) -> Void
}

/// 100% 纯 UIKit 的 8 类同构 Cell 复用池（零 `UIHostingConfiguration`、零 SwiftUI 宿主、确定性同步高度测量）。
@MainActor
final class ChatCollectionCellPools {
    private let userBubbleRegistration: UICollectionView.CellRegistration<ChatUserBubbleCollectionViewCell, String>
    private let proseRegistration: UICollectionView.CellRegistration<ChatProseCollectionViewCell, String>
    private let codeBlockRegistration: UICollectionView.CellRegistration<ChatCodeBlockCollectionViewCell, String>
    private let tableRegistration: UICollectionView.CellRegistration<ChatTableCollectionViewCell, String>
    private let thinkingRegistration: UICollectionView.CellRegistration<ChatThinkingCollectionViewCell, String>
    private let toolRunRegistration: UICollectionView.CellRegistration<ChatToolRunCollectionViewCell, String>
    private let copyBarRegistration: UICollectionView.CellRegistration<ChatCopyBarCollectionViewCell, String>
    private let chromeRegistration: UICollectionView.CellRegistration<ChatChromeCollectionViewCell, String>

    init(callbacks: ChatCollectionCellCallbacks) {
        userBubbleRegistration = Self.makeUserBubbleRegistration(callbacks: callbacks)
        proseRegistration = Self.makeProseRegistration(callbacks: callbacks)
        codeBlockRegistration = Self.makeCodeBlockRegistration(callbacks: callbacks)
        tableRegistration = Self.makeTableRegistration(callbacks: callbacks)
        thinkingRegistration = Self.makeThinkingRegistration(callbacks: callbacks)
        toolRunRegistration = Self.makeToolRunRegistration(callbacks: callbacks)
        copyBarRegistration = Self.makeCopyBarRegistration(callbacks: callbacks)
        chromeRegistration = Self.makeChromeRegistration(callbacks: callbacks)
    }

    private static func makeUserBubbleRegistration(
        callbacks: ChatCollectionCellCallbacks
    ) -> UICollectionView.CellRegistration<ChatUserBubbleCollectionViewCell, String> {
        UICollectionView.CellRegistration { cell, _, itemId in
            guard let item = callbacks.lookupItem(itemId),
                  case let .userBubble(messageId, text, delivery, timestampMs) = item.kind
            else {
                return
            }
            cell.configure(
                ChatUserBubbleCollectionViewCell.Configuration(
                    messageId: messageId,
                    text: text,
                    delivery: delivery,
                    timestampMs: timestampMs,
                    topPadding: item.spacingTier.topPadding,
                    onSelectMessageText: callbacks.onSelectMessageText
                )
            )
        }
    }

    private static func makeProseRegistration(
        callbacks: ChatCollectionCellCallbacks
    ) -> UICollectionView.CellRegistration<ChatProseCollectionViewCell, String> {
        UICollectionView.CellRegistration { cell, _, itemId in
            guard let item = callbacks.lookupItem(itemId) else { return }
            let messageId: String
            let content: ChatProseCollectionViewCell.Content
            switch item.kind {
            case let .assistantMarkdownProse(msgId, _, blocks):
                messageId = msgId
                content = .blocks(blocks)
            case let .assistantMarkdownFallback(msgId, _, rawText):
                messageId = msgId
                content = .fallback(rawText)
            case let .assistantMarkdownBlock(msgId, _, block, _, _):
                messageId = msgId
                content = .blocks([block])
            default:
                return
            }
            cell.configure(
                ChatProseCollectionViewCell.Configuration(
                    messageId: messageId,
                    content: content,
                    topPadding: item.spacingTier.topPadding,
                    resolveMeta: callbacks.lookupAssistantMeta,
                    onSelectMessageText: callbacks.onSelectMessageText
                )
            )
        }
    }

    private static func makeCodeBlockRegistration(
        callbacks: ChatCollectionCellCallbacks
    ) -> UICollectionView.CellRegistration<ChatCodeBlockCollectionViewCell, String> {
        UICollectionView.CellRegistration { cell, _, itemId in
            guard let item = callbacks.lookupItem(itemId),
                  case let .assistantMarkdownBlock(messageId, _, block, wrapCodeLines, hapticsEnabled) = item.kind,
                  case let .codeBlock(language, code, tokens) = block.kind
            else {
                return
            }
            cell.configure(
                ChatCodeBlockCollectionViewCell.Configuration(
                    messageId: messageId,
                    language: language,
                    code: code,
                    tokens: tokens,
                    wrapLines: wrapCodeLines,
                    hapticsEnabled: hapticsEnabled,
                    topPadding: item.spacingTier.topPadding,
                    resolveMeta: callbacks.lookupAssistantMeta,
                    onSelectMessageText: callbacks.onSelectMessageText
                )
            )
        }
    }

    private static func makeTableRegistration(
        callbacks: ChatCollectionCellCallbacks
    ) -> UICollectionView.CellRegistration<ChatTableCollectionViewCell, String> {
        UICollectionView.CellRegistration { cell, _, itemId in
            guard let item = callbacks.lookupItem(itemId),
                  case let .assistantMarkdownBlock(messageId, _, block, _, _) = item.kind,
                  case let .table(table) = block.kind
            else {
                return
            }
            cell.configure(
                ChatTableCollectionViewCell.Configuration(
                    messageId: messageId,
                    table: table,
                    topPadding: item.spacingTier.topPadding,
                    resolveMeta: callbacks.lookupAssistantMeta,
                    onSelectMessageText: callbacks.onSelectMessageText
                )
            )
        }
    }

    private static func makeThinkingRegistration(
        callbacks: ChatCollectionCellCallbacks
    ) -> UICollectionView.CellRegistration<ChatThinkingCollectionViewCell, String> {
        UICollectionView.CellRegistration { cell, _, itemId in
            guard let item = callbacks.lookupItem(itemId),
                  case let .assistantThinking(messageId, entryId, text, isStreaming, isExpanded) = item.kind
            else {
                return
            }
            cell.configure(
                ChatThinkingCollectionViewCell.Configuration(
                    messageId: messageId,
                    text: text,
                    isStreaming: isStreaming,
                    isExpanded: isExpanded,
                    topPadding: item.spacingTier.topPadding,
                    resolveMeta: callbacks.lookupAssistantMeta,
                    onToggle: { callbacks.onToggleThinking(item.id, entryId) },
                    onSelectMessageText: callbacks.onSelectMessageText
                )
            )
        }
    }

    private static func makeToolRunRegistration(
        callbacks: ChatCollectionCellCallbacks
    ) -> UICollectionView.CellRegistration<ChatToolRunCollectionViewCell, String> {
        UICollectionView.CellRegistration { cell, _, itemId in
            guard let item = callbacks.lookupItem(itemId),
                  case let .assistantToolRun(
                      messageId,
                      entryId,
                      tools,
                      isGroupExpanded,
                      expandedStepIds,
                      fullOutputIds,
                      wrapCodeLines,
                      hapticsEnabled
                  ) = item.kind
            else {
                return
            }
            let singleToolId = tools.count == 1 ? tools.first?.id : nil
            cell.configure(
                ChatToolRunCollectionViewCell.Configuration(
                    messageId: messageId,
                    tools: tools,
                    isGroupExpanded: isGroupExpanded,
                    expandedStepIds: expandedStepIds,
                    fullOutputIds: fullOutputIds,
                    wrapCodeLines: wrapCodeLines,
                    hapticsEnabled: hapticsEnabled,
                    resolveMeta: callbacks.lookupAssistantMeta,
                    topPadding: item.spacingTier.topPadding,
                    onToggleGroup: { callbacks.onToggleToolEntry(item.id, entryId, singleToolId) },
                    onToggleToolStep: { toolId in callbacks.onToggleToolStep(item.id, toolId) },
                    onShowFullOutput: { toolId in callbacks.onShowFullToolOutput(item.id, toolId) },
                    onSelectMessageText: callbacks.onSelectMessageText
                )
            )
        }
    }

    private static func makeCopyBarRegistration(
        callbacks: ChatCollectionCellCallbacks
    ) -> UICollectionView.CellRegistration<ChatCopyBarCollectionViewCell, String> {
        UICollectionView.CellRegistration { cell, _, itemId in
            guard let item = callbacks.lookupItem(itemId),
                  case let .assistantCopyBar(messageId, copyableText, hapticsEnabled) = item.kind
            else {
                return
            }
            cell.configure(
                ChatCopyBarCollectionViewCell.Configuration(
                    messageId: messageId,
                    copyableText: copyableText,
                    hapticsEnabled: hapticsEnabled,
                    topPadding: item.spacingTier.topPadding,
                    onSelectMessageText: callbacks.onSelectMessageText
                )
            )
        }
    }

    private static func makeChromeRegistration(
        callbacks: ChatCollectionCellCallbacks
    ) -> UICollectionView.CellRegistration<ChatChromeCollectionViewCell, String> {
        UICollectionView.CellRegistration { cell, _, itemId in
            guard let item = callbacks.lookupItem(itemId) else {
                cell.configure(mode: .hidden, topPadding: 0, onLoadOlder: callbacks.onLoadOlder)
                return
            }
            let mode: ChatChromeCollectionViewCell.Mode
            switch item.kind {
            case let .historyHeader(hasMore, isLoading, error):
                mode = .historyHeader(hasMore: hasMore, isLoading: isLoading, error: error)
            case let .notice(text, icon, tone):
                mode = .notice(text: text, icon: icon, tone: tone)
            case let .emptyPlaceholder(isInitialSyncing):
                mode = .emptyPlaceholder(isInitialSyncing: isInitialSyncing)
            case let .systemError(_, text):
                mode = .systemError(text: text)
            case let .streamingFooter(statusText):
                mode = .streamingFooter(statusText: statusText)
            default:
                mode = .hidden
            }
            cell.configure(mode: mode, topPadding: item.spacingTier.topPadding, onLoadOlder: callbacks.onLoadOlder)
        }
    }

    func dequeueCell(
        in collectionView: UICollectionView,
        indexPath: IndexPath,
        itemId: String,
        item: ChatTranscriptItem?
    ) -> UICollectionViewCell {
        guard let item else {
            return collectionView.dequeueConfiguredReusableCell(
                using: chromeRegistration,
                for: indexPath,
                item: itemId
            )
        }
        switch item.kind {
        case .userBubble:
            return collectionView.dequeueConfiguredReusableCell(
                using: userBubbleRegistration,
                for: indexPath,
                item: itemId
            )
        case .assistantMarkdownProse, .assistantMarkdownFallback:
            return collectionView.dequeueConfiguredReusableCell(
                using: proseRegistration,
                for: indexPath,
                item: itemId
            )
        case let .assistantMarkdownBlock(_, _, block, _, _):
            return dequeueMarkdownBlockCell(
                block: block,
                in: collectionView,
                indexPath: indexPath,
                itemId: itemId
            )
        case .assistantThinking:
            return collectionView.dequeueConfiguredReusableCell(
                using: thinkingRegistration,
                for: indexPath,
                item: itemId
            )
        case .assistantToolRun:
            return collectionView.dequeueConfiguredReusableCell(
                using: toolRunRegistration,
                for: indexPath,
                item: itemId
            )
        case .assistantCopyBar:
            return collectionView.dequeueConfiguredReusableCell(
                using: copyBarRegistration,
                for: indexPath,
                item: itemId
            )
        case .historyHeader, .notice, .emptyPlaceholder, .systemError, .streamingFooter:
            return collectionView.dequeueConfiguredReusableCell(
                using: chromeRegistration,
                for: indexPath,
                item: itemId
            )
        }
    }

    private func dequeueMarkdownBlockCell(
        block: ChatMarkdownBlock,
        in collectionView: UICollectionView,
        indexPath: IndexPath,
        itemId: String
    ) -> UICollectionViewCell {
        switch block.kind {
        case .codeBlock:
            return collectionView.dequeueConfiguredReusableCell(
                using: codeBlockRegistration,
                for: indexPath,
                item: itemId
            )
        case .table:
            return collectionView.dequeueConfiguredReusableCell(
                using: tableRegistration,
                for: indexPath,
                item: itemId
            )
        default:
            return collectionView.dequeueConfiguredReusableCell(
                using: proseRegistration,
                for: indexPath,
                item: itemId
            )
        }
    }
}
