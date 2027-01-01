import Foundation
import PipiMarkdown
import PipiProtocol
import PipiStorage

/// 将 `SessionStreamState` 确定性投影为 `UICollectionView` 块级扁平项、增量更新计划与跨页锚点。
public enum ChatTranscriptProjector {
    /// 生成全量扁平列表项（内置 ID 唯一性护栏，确保绝不触发 `NSDiffableDataSourceSnapshot` 重复 ID 异常）。
    public static func project(
        stream: SessionStreamState,
        sessionState: SessionState,
        config: ChatTranscriptRenderConfig,
        expansion: ChatTranscriptExpansionState
    ) -> [ChatTranscriptItem] {
        var builder = ProjectionBuilder(config: config, expansion: expansion)

        if stream.hasMoreHistory || stream.isLoadingHistory || stream.historyError != nil {
            builder.append(
                baseId: "chrome:history_header",
                anchorGroupId: nil,
                spacingTier: .interItem,
                kind: .historyHeader(
                    hasMore: stream.hasMoreHistory,
                    isLoading: stream.isLoadingHistory,
                    error: stream.historyError
                )
            )
        }

        if let snapshotNotice = stream.snapshotNotice {
            builder.append(
                baseId: "chrome:snapshot_notice",
                anchorGroupId: nil,
                spacingTier: .interItem,
                kind: .notice(
                    text: snapshotNotice,
                    icon: "arrow.triangle.2.circlepath",
                    tone: .pending
                )
            )
        }

        if stream.hasSeqGap {
            builder.append(
                baseId: "chrome:seq_gap",
                anchorGroupId: nil,
                spacingTier: .interItem,
                kind: .notice(
                    text: "正在同步消息…",
                    icon: "arrow.clockwise",
                    tone: .accent
                )
            )
        }

        if stream.messages.isEmpty {
            builder.append(
                baseId: "chrome:empty_state",
                anchorGroupId: nil,
                spacingTier: .interItem,
                kind: .emptyPlaceholder(isInitialSyncing: stream.isInitialSyncing)
            )
        } else {
            for message in stream.messages {
                builder.appendMessage(message)
            }
        }

        if let footerText = streamingFooterStatusText(for: sessionState, messages: stream.messages) {
            builder.append(
                baseId: "chrome:streaming_footer",
                anchorGroupId: nil,
                spacingTier: .interItem,
                kind: .streamingFooter(statusText: footerText)
            )
        }

        return builder.items
    }

    /// 对比前后快照生成增量更新计划（流式追加场景下仅尾部活跃块进入 `reconfiguredIds`）。
    public static func planUpdate(
        previousIds: [String],
        previousItemsById: [String: ChatTranscriptItem],
        context: ChatTranscriptProjectionContext
    ) -> ChatTranscriptUpdatePlan {
        let nextItems = project(
            stream: context.stream,
            sessionState: context.sessionState,
            config: context.config,
            expansion: context.expansion
        )

        var orderedIds: [String] = []
        orderedIds.reserveCapacity(nextItems.count)
        var itemsById: [String: ChatTranscriptItem] = [:]
        itemsById.reserveCapacity(nextItems.count)
        var reconfiguredIds: [String] = []

        for item in nextItems {
            orderedIds.append(item.id)
            itemsById[item.id] = item
            if let oldItem = previousItemsById[item.id], oldItem != item {
                reconfiguredIds.append(item.id)
            }
        }

        var assistantMeta: [String: ChatTranscriptAssistantMeta] = [:]
        for message in context.stream.messages where message.role == .assistant {
            assistantMeta[message.id] = ChatTranscriptAssistantMeta(
                messageId: message.id,
                timestampMs: message.timestampMs,
                copyableResponseText: message.copyableResponseText
            )
        }

        return ChatTranscriptUpdatePlan(
            orderedIds: orderedIds,
            itemsById: itemsById,
            reconfiguredIds: reconfiguredIds,
            isStructureUnchanged: previousIds == orderedIds,
            assistantMetaByMessageId: assistantMeta
        )
    }

    /// 解析向上分页合入后的最佳视觉锚点：
    /// 1. 优先锁定屏幕内首个内容未变化的真实 Item（间距不变保 `minY`，间距变保 `maxY`）；
    /// 2. 若整屏均为跨页合并的首条超长文本/思考块，则锚定该条目新末尾块的 `maxY`，实现 0.0pt 原位续接。
    public static func resolvePaginationAnchor(
        visibleCandidates: [ChatVisibleAnchorCandidate],
        oldItemsById: [String: ChatTranscriptItem],
        newItems: [ChatTranscriptItem],
        newItemsById: [String: ChatTranscriptItem]
    ) -> ChatPaginationAnchor? {
        for candidate in visibleCandidates {
            guard candidate.anchorGroupId != nil,
                  let oldItem = oldItemsById[candidate.itemId],
                  let newItem = newItemsById[candidate.itemId],
                  oldItem.kind == newItem.kind
            else {
                continue
            }
            if oldItem.spacingTier == newItem.spacingTier {
                return .preserveMinY(itemId: candidate.itemId, targetScreenMinY: candidate.screenMinY)
            }
            return .preserveMaxY(itemId: candidate.itemId, targetScreenMaxY: candidate.screenMaxY)
        }

        var lastItemIdByGroup: [String: String] = [:]
        for item in newItems {
            if let groupId = item.anchorGroupId {
                lastItemIdByGroup[groupId] = item.id
            }
        }

        for candidate in visibleCandidates.reversed() {
            guard let groupId = candidate.anchorGroupId,
                  let newTailId = lastItemIdByGroup[groupId]
            else {
                continue
            }
            return .preserveMaxY(itemId: newTailId, targetScreenMaxY: candidate.screenMaxY)
        }

        return nil
    }

    private static func streamingFooterStatusText(
        for sessionState: SessionState,
        messages: [ChatMessageItem]
    ) -> String? {
        switch sessionState {
        case .waitingReview:
            return "等待审阅"
        case .waitingUI:
            return "等待确认"
        case .running:
            return hasActiveInlineSpinner(messages: messages) ? nil : "正在执行…"
        default:
            return nil
        }
    }

    private static func hasActiveInlineSpinner(messages: [ChatMessageItem]) -> Bool {
        guard let last = messages.last,
              last.role == .assistant,
              last.isStreaming,
              let lastEntry = last.renderEntries.last
        else {
            return false
        }
        switch lastEntry {
        case let .thinking(_, _, isStreaming):
            return isStreaming
        case let .singleTool(tool):
            return tool.status == .running
        case let .toolGroup(_, tools):
            return tools.contains { $0.status == .running }
        case .markdown:
            return false
        }
    }
}

private struct ProjectionBuilder {
    /// 单个纯正文分组软上限（覆盖常规回复不切分，同时保护超长文章的虚拟化与 33ms 流式刷字性能）。
    private static let maxProseGroupCharacters = 4_000
    private static let maxProseGroupBlocks = 20

    let config: ChatTranscriptRenderConfig
    let expansion: ChatTranscriptExpansionState

    private(set) var items: [ChatTranscriptItem] = []
    private var seenIds: Set<String> = []

    mutating func append(
        baseId: String,
        anchorGroupId: String?,
        spacingTier: ChatTranscriptSpacingTier,
        kind: ChatTranscriptItem.Kind
    ) {
        let resolvedTier: ChatTranscriptSpacingTier = items.isEmpty ? .none : spacingTier
        let uniqueId = makeUniqueId(baseId)
        items.append(
            ChatTranscriptItem(
                id: uniqueId,
                anchorGroupId: anchorGroupId,
                spacingTier: resolvedTier,
                kind: kind
            )
        )
    }

    mutating func appendMessage(_ message: ChatMessageItem) {
        switch message.role {
        case let .user(delivery):
            append(
                baseId: "msg:user:\(message.id)",
                anchorGroupId: "msg:\(message.id)",
                spacingTier: .interItem,
                kind: .userBubble(
                    messageId: message.id,
                    text: message.text,
                    delivery: delivery,
                    timestampMs: message.timestampMs
                )
            )

        case .systemError:
            append(
                baseId: "msg:error:\(message.id)",
                anchorGroupId: "msg:\(message.id)",
                spacingTier: .interItem,
                kind: .systemError(messageId: message.id, text: message.text)
            )

        case .assistant:
            appendAssistantMessage(message)
        }
    }

    private mutating func appendAssistantMessage(_ message: ChatMessageItem) {
        var isFirstBlock = true
        for entry in message.renderEntries {
            appendAssistantEntry(entry, messageId: message.id, isFirstBlock: &isFirstBlock)
        }

        if !message.isStreaming, !message.copyableResponseText.isEmpty {
            let tier: ChatTranscriptSpacingTier = isFirstBlock ? .interItem : .intraAssistant
            append(
                baseId: "asst:\(message.id):copy_bar",
                anchorGroupId: "msg:\(message.id):copy_bar",
                spacingTier: tier,
                kind: .assistantCopyBar(
                    messageId: message.id,
                    copyableText: message.copyableResponseText,
                    hapticsEnabled: config.hapticsEnabled
                )
            )
        }
    }

    private mutating func appendAssistantEntry(
        _ entry: ChatRenderEntry,
        messageId: String,
        isFirstBlock: inout Bool
    ) {
        let groupId = "entry:\(messageId):\(entry.id)"
        switch entry {
        case let .thinking(entryId, text, isStreaming):
            let tier = consumeTier(&isFirstBlock)
            append(
                baseId: "asst:\(messageId):thinking:\(entryId)",
                anchorGroupId: groupId,
                spacingTier: tier,
                kind: .assistantThinking(
                    messageId: messageId,
                    entryId: entryId,
                    text: text,
                    isStreaming: isStreaming,
                    isExpanded: expansion.isThinkingExpanded(entryId)
                )
            )

        case let .markdown(entryId, rawText, blocks):
            appendMarkdownEntry(
                entryId: entryId,
                rawText: rawText,
                blocks: blocks,
                messageId: messageId,
                isFirstBlock: &isFirstBlock
            )

        case let .singleTool(tool):
            appendToolEntry(
                entryId: entry.id,
                tools: [tool],
                messageId: messageId,
                spacingTier: consumeTier(&isFirstBlock)
            )

        case let .toolGroup(entryId, tools):
            appendToolEntry(
                entryId: entryId,
                tools: tools,
                messageId: messageId,
                spacingTier: consumeTier(&isFirstBlock)
            )
        }
    }

    private mutating func appendMarkdownEntry(
        entryId: String,
        rawText: String,
        blocks: [ChatMarkdownBlock],
        messageId: String,
        isFirstBlock: inout Bool
    ) {
        let groupId = "entry:\(messageId):\(entryId)"
        if blocks.isEmpty {
            guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            append(
                baseId: "asst:\(messageId):mdraw:\(entryId)",
                anchorGroupId: groupId,
                spacingTier: consumeTier(&isFirstBlock),
                kind: .assistantMarkdownFallback(
                    messageId: messageId,
                    entryId: entryId,
                    rawText: rawText
                )
            )
            return
        }
        let entryContext = MarkdownEntryContext(
            entryId: entryId,
            messageId: messageId,
            groupId: groupId
        )
        var proseBuffer: [ChatMarkdownBlock] = []
        var proseCharCount = 0

        for block in blocks {
            if block.isMergeableProseBlock {
                let blockChars = block.estimatedProseCharacterCount
                let wouldExceedChars = proseCharCount + blockChars > Self.maxProseGroupCharacters
                let wouldExceedBlocks = proseBuffer.count >= Self.maxProseGroupBlocks
                if !proseBuffer.isEmpty && (wouldExceedChars || wouldExceedBlocks) {
                    flushProseBuffer(
                        &proseBuffer,
                        charCount: &proseCharCount,
                        context: entryContext,
                        isFirstBlock: &isFirstBlock
                    )
                }
                proseBuffer.append(block)
                proseCharCount += blockChars
            } else {
                flushProseBuffer(
                    &proseBuffer,
                    charCount: &proseCharCount,
                    context: entryContext,
                    isFirstBlock: &isFirstBlock
                )
                append(
                    baseId: "asst:\(messageId):md:\(entryId):\(block.id)",
                    anchorGroupId: groupId,
                    spacingTier: consumeTier(&isFirstBlock),
                    kind: .assistantMarkdownBlock(
                        messageId: messageId,
                        entryId: entryId,
                        block: block,
                        wrapCodeLines: config.wrapCodeLines,
                        hapticsEnabled: config.hapticsEnabled
                    )
                )
            }
        }
        flushProseBuffer(
            &proseBuffer,
            charCount: &proseCharCount,
            context: entryContext,
            isFirstBlock: &isFirstBlock
        )
    }

    private struct MarkdownEntryContext {
        let entryId: String
        let messageId: String
        let groupId: String
    }

    private mutating func flushProseBuffer(
        _ proseBuffer: inout [ChatMarkdownBlock],
        charCount: inout Int,
        context: MarkdownEntryContext,
        isFirstBlock: inout Bool
    ) {
        guard let firstBlock = proseBuffer.first else { return }
        append(
            baseId: "asst:\(context.messageId):prose:\(context.entryId):\(firstBlock.id)",
            anchorGroupId: context.groupId,
            spacingTier: consumeTier(&isFirstBlock),
            kind: .assistantMarkdownProse(
                messageId: context.messageId,
                entryId: context.entryId,
                blocks: proseBuffer
            )
        )
        proseBuffer.removeAll(keepingCapacity: true)
        charCount = 0
    }

    private mutating func appendToolEntry(
        entryId: String,
        tools: [ChatToolCall],
        messageId: String,
        spacingTier: ChatTranscriptSpacingTier
    ) {
        let defaultExpanded = config.toolCardDefaultState == .expanded
        let toolIds = Set(tools.map(\.id))
        append(
            baseId: "asst:\(messageId):tool:\(entryId)",
            anchorGroupId: "entry:\(messageId):\(entryId)",
            spacingTier: spacingTier,
            kind: .assistantToolRun(
                messageId: messageId,
                entryId: entryId,
                tools: tools,
                isGroupExpanded: expansion.isToolEntryExpanded(entryId, defaultExpanded: defaultExpanded),
                expandedStepIds: expansion.expandedStepToolIds.intersection(toolIds),
                fullOutputIds: expansion.fullOutputToolIds.intersection(toolIds),
                wrapCodeLines: config.wrapCodeLines,
                hapticsEnabled: config.hapticsEnabled
            )
        )
    }

    private func consumeTier(_ isFirstBlock: inout Bool) -> ChatTranscriptSpacingTier {
        defer { isFirstBlock = false }
        return isFirstBlock ? .interItem : .intraAssistant
    }

    private mutating func makeUniqueId(_ baseId: String) -> String {
        if seenIds.insert(baseId).inserted {
            return baseId
        }
        var suffix = 2
        while true {
            let candidate = "\(baseId)#\(suffix)"
            if seenIds.insert(candidate).inserted {
                return candidate
            }
            suffix += 1
        }
    }
}
