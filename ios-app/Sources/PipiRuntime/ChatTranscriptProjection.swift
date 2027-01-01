import Foundation
import PipiMarkdown
import PipiProtocol
import PipiStorage

/// 消息列表相邻 Cell 之间的垂直间距层级（在 `UIHostingConfiguration` 顶边距中精确还原）。
public enum ChatTranscriptSpacingTier: Sendable, Equatable {
    /// 列表首项（`0pt`）。
    case none
    /// 同一条 Assistant 消息内部相邻块间距（`12pt` / `PipiSpacing.medium`）。
    case intraAssistant
    /// 不同消息、头部/提示条或底部流式指示器之间的间距（`16pt` / `PipiSpacing.large`）。
    case interItem
}

/// 顶部轻提示条视觉语义色调。
public enum ChatTranscriptNoticeTone: Sendable, Equatable {
    case pending
    case accent
}

/// 供助手块长按上下文菜单按需查询的消息元数据（与静态内容解耦，避免流式期间触发前序冻结块重绘）。
public struct ChatTranscriptAssistantMeta: Sendable, Equatable {
    public let messageId: String
    public let timestampMs: Int64
    public let copyableResponseText: String

    public init(messageId: String, timestampMs: Int64, copyableResponseText: String) {
        self.messageId = messageId
        self.timestampMs = timestampMs
        self.copyableResponseText = copyableResponseText
    }
}

/// 影响消息 Cell 渲染样式的全局偏好快照。
public struct ChatTranscriptRenderConfig: Sendable, Equatable {
    public var wrapCodeLines: Bool
    public var toolCardDefaultState: ToolCardDefaultState
    public var hapticsEnabled: Bool

    public init(
        wrapCodeLines: Bool = false,
        toolCardDefaultState: ToolCardDefaultState = .collapsed,
        hapticsEnabled: Bool = true
    ) {
        self.wrapCodeLines = wrapCodeLines
        self.toolCardDefaultState = toolCardDefaultState
        self.hapticsEnabled = hapticsEnabled
    }
}

/// 投影单帧消息列表所需的完整只读上下文。
public struct ChatTranscriptProjectionContext: Sendable, Equatable {
    public let stream: SessionStreamState
    public let sessionState: SessionState
    public let config: ChatTranscriptRenderConfig
    public let expansion: ChatTranscriptExpansionState

    public init(
        stream: SessionStreamState,
        sessionState: SessionState,
        config: ChatTranscriptRenderConfig,
        expansion: ChatTranscriptExpansionState
    ) {
        self.stream = stream
        self.sessionState = sessionState
        self.config = config
        self.expansion = expansion
    }
}

/// 会话级外置折叠/展开态存储（确保 `UICollectionView` Cell 滑出复用及 Push 子页返回后不丢失展开态）。
public struct ChatTranscriptExpansionState: Sendable, Equatable {
    public var expandedThinkingIds: Set<String>
    /// 按工具条目稳定 ID（`tool_<firstId>`）记录用户手动覆写的展开态，未覆写时遵循全局默认偏好。
    public var toolEntryOverrides: [String: Bool]
    /// 多步工具组内部各独立子步骤的展开 ID 集合。
    public var expandedStepToolIds: Set<String>
    /// 已点击「显示全部」展开超过 8,000 字符完整输出的工具 ID 集合。
    public var fullOutputToolIds: Set<String>

    public init(
        expandedThinkingIds: Set<String> = [],
        toolEntryOverrides: [String: Bool] = [:],
        expandedStepToolIds: Set<String> = [],
        fullOutputToolIds: Set<String> = []
    ) {
        self.expandedThinkingIds = expandedThinkingIds
        self.toolEntryOverrides = toolEntryOverrides
        self.expandedStepToolIds = expandedStepToolIds
        self.fullOutputToolIds = fullOutputToolIds
    }

    public func isThinkingExpanded(_ entryId: String) -> Bool {
        expandedThinkingIds.contains(entryId)
    }

    public mutating func toggleThinking(_ entryId: String) {
        if expandedThinkingIds.contains(entryId) {
            expandedThinkingIds.remove(entryId)
        } else {
            expandedThinkingIds.insert(entryId)
        }
    }

    public func isToolEntryExpanded(_ entryId: String, defaultExpanded: Bool) -> Bool {
        toolEntryOverrides[entryId] ?? defaultExpanded
    }

    /// 切换工具条目展开态；当为单工具时同步更新其子步骤集合，确保 `1 -> 2` 步升级无缝延续展开态。
    public mutating func toggleToolEntry(
        _ entryId: String,
        singleToolId: String? = nil,
        defaultExpanded: Bool
    ) {
        let next = !isToolEntryExpanded(entryId, defaultExpanded: defaultExpanded)
        toolEntryOverrides[entryId] = next
        if let singleToolId {
            if next {
                expandedStepToolIds.insert(singleToolId)
            } else {
                expandedStepToolIds.remove(singleToolId)
            }
        }
    }

    public mutating func toggleToolStep(_ toolId: String) {
        if expandedStepToolIds.contains(toolId) {
            expandedStepToolIds.remove(toolId)
        } else {
            expandedStepToolIds.insert(toolId)
        }
    }

    public mutating func showFullOutput(for toolId: String) {
        fullOutputToolIds.insert(toolId)
    }
}

/// 面向 `UICollectionView` 的块级扁平列表项（每项对应一个独立可复用 Cell）。
public struct ChatTranscriptItem: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case historyHeader(hasMore: Bool, isLoading: Bool, error: String?)
        case notice(text: String, icon: String, tone: ChatTranscriptNoticeTone)
        case emptyPlaceholder(isInitialSyncing: Bool)
        case userBubble(messageId: String, text: String, delivery: ChatDeliveryMode, timestampMs: Int64)
        case systemError(messageId: String, text: String)
        case assistantThinking(messageId: String, entryId: String, text: String, isStreaming: Bool, isExpanded: Bool)
        /// 连续纯正文 Markdown 块合并组（标题/段落/列表/引用/分割线），由纯 UIKit TextKit 2 `UITextView` Cell 原生渲染与自由划选。
        case assistantMarkdownProse(
            messageId: String,
            entryId: String,
            blocks: [ChatMarkdownBlock]
        )
        /// 独立交互型 Markdown 容器块（代码块 / 表格），保留独立可复用 Cell。
        case assistantMarkdownBlock(
            messageId: String,
            entryId: String,
            block: ChatMarkdownBlock,
            wrapCodeLines: Bool,
            hapticsEnabled: Bool
        )
        case assistantMarkdownFallback(messageId: String, entryId: String, rawText: String)
        case assistantToolRun(
            messageId: String,
            entryId: String,
            tools: [ChatToolCall],
            isGroupExpanded: Bool,
            expandedStepIds: Set<String>,
            fullOutputIds: Set<String>,
            wrapCodeLines: Bool,
            hapticsEnabled: Bool
        )
        case assistantCopyBar(messageId: String, copyableText: String, hapticsEnabled: Bool)
        case streamingFooter(statusText: String)
    }

    public let id: String
    /// 逻辑锚点归属组 ID（消息或条目级），用于跨页同块合并时定位精确锚点；非内容辅助项为 `nil`。
    public let anchorGroupId: String?
    public let spacingTier: ChatTranscriptSpacingTier
    public let kind: Kind

    public init(
        id: String,
        anchorGroupId: String?,
        spacingTier: ChatTranscriptSpacingTier,
        kind: Kind
    ) {
        self.id = id
        self.anchorGroupId = anchorGroupId
        self.spacingTier = spacingTier
        self.kind = kind
    }
}

/// `UICollectionViewDiffableDataSource` 增量更新计划（以轻量 `String` ID 驱动按需 `reconfigureItems`）。
public struct ChatTranscriptUpdatePlan: Sendable, Equatable {
    public let orderedIds: [String]
    public let itemsById: [String: ChatTranscriptItem]
    public let reconfiguredIds: [String]
    public let isStructureUnchanged: Bool
    public let assistantMetaByMessageId: [String: ChatTranscriptAssistantMeta]

    public init(
        orderedIds: [String],
        itemsById: [String: ChatTranscriptItem],
        reconfiguredIds: [String],
        isStructureUnchanged: Bool,
        assistantMetaByMessageId: [String: ChatTranscriptAssistantMeta]
    ) {
        self.orderedIds = orderedIds
        self.itemsById = itemsById
        self.reconfiguredIds = reconfiguredIds
        self.isStructureUnchanged = isStructureUnchanged
        self.assistantMetaByMessageId = assistantMetaByMessageId
    }
}

/// 向上分页前采集的屏幕内可见 Cell 候选几何信息。
public struct ChatVisibleAnchorCandidate: Sendable, Equatable {
    public let itemId: String
    public let anchorGroupId: String?
    public let screenMinY: Double
    public let screenMaxY: Double

    public init(itemId: String, anchorGroupId: String?, screenMinY: Double, screenMaxY: Double) {
        self.itemId = itemId
        self.anchorGroupId = anchorGroupId
        self.screenMinY = screenMinY
        self.screenMaxY = screenMaxY
    }
}

/// 跨页历史合入后的亚像素滚动锚点补偿策略。
public enum ChatPaginationAnchor: Sendable, Equatable {
    case preserveMinY(itemId: String, targetScreenMinY: Double)
    case preserveMaxY(itemId: String, targetScreenMaxY: Double)

    public var itemId: String {
        switch self {
        case let .preserveMinY(itemId, _), let .preserveMaxY(itemId, _):
            return itemId
        }
    }
}

/// 纯函数滚动边界度量（对齐原有贴顶、吸底与顶部翻页阈值）。
public struct ChatScrollMetrics: Sendable, Equatable {
    public let visibleHeight: Double
    public let minOffsetY: Double
    public let maxOffsetY: Double
    public let isContentOverflowing: Bool
    public let isNearBottom: Bool
    public let isNearTop: Bool
    public let needsTopSnap: Bool

    public init(
        boundsHeight: Double,
        contentHeight: Double,
        contentOffsetY: Double,
        adjustedInsetTop: Double,
        adjustedInsetBottom: Double
    ) {
        let visible = max(1, boundsHeight - adjustedInsetTop - adjustedInsetBottom)
        let minOffset = -adjustedInsetTop
        let maxOffset = max(minOffset, contentHeight - boundsHeight + adjustedInsetBottom)
        let overflowing = contentHeight > visible + 4
        let scrolledFromTop = contentOffsetY - minOffset
        let distanceFromBottom = maxOffset - contentOffsetY
        let nearBottom = !overflowing || distanceFromBottom < 72
        let nearTop = overflowing && !nearBottom && scrolledFromTop < 80
        let topSnap = !overflowing && scrolledFromTop > 2

        visibleHeight = visible
        minOffsetY = minOffset
        maxOffsetY = maxOffset
        isContentOverflowing = overflowing
        isNearBottom = nearBottom
        isNearTop = nearTop
        needsTopSnap = topSnap
    }

    /// 当首屏回放结束后内容仍未填满一屏且服务端还有更早历史（例如旧版 `pipid` 按 200 条原始 token 截断单轮对话）时，
    /// 允许有界自动补拉更早历史，避免短会话被腰斩并迫使用户手动点击「加载更早消息」。
    public func shouldAutoBackfillUnderfilledViewport(
        stream: SessionStreamState,
        attempts: Int,
        lastAttemptEarliestSeq: UInt64?,
        maxAttempts: Int = 3
    ) -> Bool {
        guard !isContentOverflowing,
              !stream.messages.isEmpty,
              stream.hasCompletedInitialSync,
              !stream.isInitialSyncing,
              stream.hasMoreHistory,
              !stream.isLoadingHistory,
              stream.historyError == nil,
              stream.earliestLoadedSeq > 1,
              attempts < maxAttempts,
              lastAttemptEarliestSeq != stream.earliestLoadedSeq
        else {
            return false
        }
        return true
    }
}

extension ChatMarkdownBlock {
    var isMergeableProseBlock: Bool {
        switch kind {
        case .heading, .paragraph, .list, .blockquote, .thematicBreak:
            return true
        case .codeBlock, .table:
            return false
        }
    }

    var estimatedProseCharacterCount: Int {
        switch kind {
        case let .heading(_, text, _),
             let .paragraph(text, _),
             let .blockquote(text, _):
            return text.count
        case let .list(_, _, items):
            return Self.estimatedListCharacters(items)
        case .thematicBreak:
            return 1
        case let .codeBlock(_, code, _):
            return code.count
        case let .table(table):
            let headerChars = table.headers.reduce(0) { $0 + $1.text.count }
            let rowChars = table.rows.reduce(0) { acc, row in
                acc + row.reduce(0) { $0 + $1.text.count }
            }
            return headerChars + rowChars
        }
    }

    private static func estimatedListCharacters(_ items: [PlanListItem]) -> Int {
        items.reduce(0) { total, item in
            total + item.text.count + estimatedListCharacters(item.children)
        }
    }
}
