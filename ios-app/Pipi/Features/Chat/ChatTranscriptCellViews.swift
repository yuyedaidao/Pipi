import PipiMarkdown
import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI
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

/// 供 7 类专用 `CellRegistration` 回调到协调器的交互路由。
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

/// 按视图树拓扑划分的 7 类同构 Cell 复用池：
/// 高频纯文本（用户气泡与助手连续正文）采用纯 UIKit TextKit 2 `UITextView` Cell，
/// 复杂交互容器（代码块/表格/思考/工具/操作条/Chrome）保留轻量 `UIHostingConfiguration` Cell。
@MainActor
final class ChatCollectionCellPools {
    private let userBubbleRegistration: UICollectionView.CellRegistration<ChatUserBubbleCollectionViewCell, String>
    private let proseRegistration: UICollectionView.CellRegistration<ChatProseCollectionViewCell, String>
    private let markdownRegistration: UICollectionView.CellRegistration<ChatTranscriptCell, String>
    private let thinkingRegistration: UICollectionView.CellRegistration<ChatTranscriptCell, String>
    private let toolRunRegistration: UICollectionView.CellRegistration<ChatTranscriptCell, String>
    private let copyBarRegistration: UICollectionView.CellRegistration<ChatTranscriptCell, String>
    private let chromeRegistration: UICollectionView.CellRegistration<ChatTranscriptCell, String>

    init(callbacks: ChatCollectionCellCallbacks) {
        userBubbleRegistration = Self.makeUserBubbleRegistration(callbacks: callbacks)
        proseRegistration = Self.makeProseRegistration(callbacks: callbacks)
        markdownRegistration = Self.makeMarkdownRegistration(callbacks: callbacks)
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

    private static func makeMarkdownRegistration(
        callbacks: ChatCollectionCellCallbacks
    ) -> UICollectionView.CellRegistration<ChatTranscriptCell, String> {
        UICollectionView.CellRegistration { cell, _, itemId in
            guard let item = callbacks.lookupItem(itemId) else {
                cell.contentConfiguration = nil
                return
            }
            cell.contentConfiguration = UIHostingConfiguration {
                ChatMarkdownCellContainerView(
                    item: item,
                    resolveMeta: callbacks.lookupAssistantMeta,
                    onSelectMessageText: callbacks.onSelectMessageText
                )
                .padding(.top, item.spacingTier.topPadding)
                .ignoresSafeArea()
                .id(item.id)
            }
            .margins(.all, 0)
            .background(.clear)
        }
    }

    private static func makeThinkingRegistration(
        callbacks: ChatCollectionCellCallbacks
    ) -> UICollectionView.CellRegistration<ChatTranscriptCell, String> {
        UICollectionView.CellRegistration { cell, _, itemId in
            guard let item = callbacks.lookupItem(itemId),
                  case let .assistantThinking(messageId, entryId, text, isStreaming, isExpanded) = item.kind
            else {
                cell.contentConfiguration = nil
                return
            }
            cell.contentConfiguration = UIHostingConfiguration {
                ThinkingBlockView(
                    text: text,
                    isStreaming: isStreaming,
                    externalExpanded: isExpanded,
                    onToggle: { callbacks.onToggleThinking(item.id, entryId) }
                )
                .chatAssistantContextMenu(
                    messageId: messageId,
                    resolveMeta: callbacks.lookupAssistantMeta,
                    onSelectText: callbacks.onSelectMessageText
                )
                .padding(.top, item.spacingTier.topPadding)
                .ignoresSafeArea()
                .id(item.id)
            }
            .margins(.all, 0)
            .background(.clear)
        }
    }

    private static func makeToolRunRegistration(
        callbacks: ChatCollectionCellCallbacks
    ) -> UICollectionView.CellRegistration<ChatTranscriptCell, String> {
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
                cell.contentConfiguration = nil
                return
            }
            let singleToolId = tools.count == 1 ? tools.first?.id : nil
            cell.contentConfiguration = UIHostingConfiguration {
                ToolRunCardView(
                    tools: tools,
                    defaultExpanded: isGroupExpanded,
                    wrapCodeLines: wrapCodeLines,
                    hapticsEnabled: hapticsEnabled,
                    externalGroupExpanded: isGroupExpanded,
                    externalExpandedToolIds: expandedStepIds,
                    externalFullOutputToolIds: fullOutputIds,
                    onToggleGroup: { callbacks.onToggleToolEntry(item.id, entryId, singleToolId) },
                    onToggleToolStep: { toolId in callbacks.onToggleToolStep(item.id, toolId) },
                    onShowFullOutput: { toolId in callbacks.onShowFullToolOutput(item.id, toolId) }
                )
                .chatAssistantContextMenu(
                    messageId: messageId,
                    resolveMeta: callbacks.lookupAssistantMeta,
                    onSelectText: callbacks.onSelectMessageText
                )
                .padding(.top, item.spacingTier.topPadding)
                .ignoresSafeArea()
                .id(item.id)
            }
            .margins(.all, 0)
            .background(.clear)
        }
    }

    private static func makeCopyBarRegistration(
        callbacks: ChatCollectionCellCallbacks
    ) -> UICollectionView.CellRegistration<ChatTranscriptCell, String> {
        UICollectionView.CellRegistration { cell, _, itemId in
            guard let item = callbacks.lookupItem(itemId),
                  case let .assistantCopyBar(messageId, copyableText, hapticsEnabled) = item.kind
            else {
                cell.contentConfiguration = nil
                return
            }
            cell.contentConfiguration = UIHostingConfiguration {
                AssistantCopyActionBar(
                    textToCopy: copyableText,
                    hapticsEnabled: hapticsEnabled,
                    onSelectText: { callbacks.onSelectMessageText(messageId) }
                )
                .padding(.top, item.spacingTier.topPadding)
                .ignoresSafeArea()
                .id(item.id)
            }
            .margins(.all, 0)
            .background(.clear)
        }
    }

    private static func makeChromeRegistration(
        callbacks: ChatCollectionCellCallbacks
    ) -> UICollectionView.CellRegistration<ChatTranscriptCell, String> {
        UICollectionView.CellRegistration { cell, _, itemId in
            guard let item = callbacks.lookupItem(itemId) else {
                cell.contentConfiguration = nil
                return
            }
            cell.contentConfiguration = UIHostingConfiguration {
                ChatChromeCellView(item: item, onLoadOlder: callbacks.onLoadOlder)
                    .padding(.top, item.spacingTier.topPadding)
                    .ignoresSafeArea()
                    .id(item.id)
            }
            .margins(.all, 0)
            .background(.clear)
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
        case .assistantMarkdownBlock:
            return collectionView.dequeueConfiguredReusableCell(
                using: markdownRegistration,
                for: indexPath,
                item: itemId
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
}

private struct ChatMarkdownCellContainerView: View {
    let item: ChatTranscriptItem
    let resolveMeta: (String) -> ChatTranscriptAssistantMeta?
    let onSelectMessageText: (String) -> Void

    var body: some View {
        switch item.kind {
        case let .assistantMarkdownBlock(messageId, _, block, wrapCodeLines, hapticsEnabled):
            ChatMarkdownBlockView(
                block: block,
                wrapCodeLines: wrapCodeLines,
                hapticsEnabled: hapticsEnabled
            )
            .chatAssistantContextMenu(
                messageId: messageId,
                resolveMeta: resolveMeta,
                onSelectText: onSelectMessageText
            )

        case let .assistantMarkdownFallback(messageId, _, rawText):
            ChatMarkdownInlineFallbackView(rawText: rawText)
                .chatAssistantContextMenu(
                    messageId: messageId,
                    resolveMeta: resolveMeta,
                    onSelectText: onSelectMessageText
                )

        default:
            Color.clear.frame(height: 1)
        }
    }
}

private struct ChatChromeCellView: View {
    let item: ChatTranscriptItem
    let onLoadOlder: () -> Void

    var body: some View {
        switch item.kind {
        case let .historyHeader(hasMore, isLoading, error):
            ChatHistoryHeaderView(
                hasMoreHistory: hasMore,
                isLoadingHistory: isLoading,
                historyError: error,
                onLoadOlder: onLoadOlder
            )

        case let .notice(text, icon, tone):
            let color = tone == .pending ? PipiColor.semanticPending : PipiColor.accent
            HStack(spacing: PipiSpacing.small) {
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(color)
                Text(text)
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.vertical, PipiSpacing.small)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))

        case let .emptyPlaceholder(isInitialSyncing):
            if isInitialSyncing {
                VStack(spacing: PipiSpacing.medium) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("正在同步会话…")
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, PipiSpacing.xLarge * 3)
            } else {
                VStack(spacing: PipiSpacing.small) {
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.system(size: 36, weight: .regular))
                        .foregroundStyle(PipiColor.textSecondary.opacity(0.6))
                        .padding(.bottom, PipiSpacing.xSmall)
                    Text("会话已就绪")
                        .font(PipiTypography.heading3)
                        .foregroundStyle(PipiColor.textPrimary)
                    Text("在下方输入指令开始对话")
                        .font(PipiTypography.secondary)
                        .foregroundStyle(PipiColor.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, PipiSpacing.xLarge * 3)
            }

        case let .systemError(_, text):
            ChatSystemErrorCellView(text: text)

        case let .streamingFooter(statusText):
            HStack(spacing: PipiSpacing.small) {
                ProgressView()
                    .controlSize(.small)
                Text(statusText)
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, PipiSpacing.xSmall)

        default:
            Color.clear.frame(height: 1)
        }
    }
}
