import Foundation
import PipiMarkdown

/// 用户消息发送方式（空闲 `prompt` / 运行中 `steer` / M2 `follow_up`）。
public enum ChatDeliveryMode: String, Sendable, Equatable {
    case prompt
    case steer
    case followUp = "follow_up"

    public var badgeLabel: String? {
        switch self {
        case .prompt:
            return nil
        case .steer:
            return "插话"
        case .followUp:
            return "排队"
        }
    }
}

/// 工具调用执行状态。
public enum ToolCallStatus: Sendable, Equatable {
    case running
    case succeeded
    case failed
}

/// 对话流中的单条工具调用卡片模型（稳定 `id` 避免 SwiftUI 列表抖动）。
public struct ChatToolCall: Sendable, Equatable, Identifiable {
    public let id: String
    public var name: String
    public var summary: String
    public var output: String
    public var status: ToolCallStatus
    public var durationMs: Int?
    public var preview: String?

    public init(
        id: String,
        name: String,
        summary: String,
        output: String = "",
        status: ToolCallStatus = .running,
        durationMs: Int? = nil,
        preview: String? = nil
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.output = output
        self.status = status
        self.durationMs = durationMs
        self.preview = preview
    }

    /// 供展开态展示的输出正文（优先展示流式输出，其次展示完成摘要）。
    public var displayOutput: String {
        if !output.isEmpty {
            return output
        }
        return preview ?? ""
    }
}

/// 预解析的正文分块（兼容旧接口；新渲染路径优先使用 `ChatMarkdownBlock`）。
public enum ChatContentSegment: Sendable, Equatable, Identifiable {
    case prose(id: String, text: String)
    case code(id: String, language: String?, code: String)

    public var id: String {
        switch self {
        case let .prose(id, _):
            return id
        case let .code(id, _, _):
            return id
        }
    }
}

/// 助手消息内的有序交错内容块（严格保持事件真实发生顺序）。
public enum ChatMessageBlock: Sendable, Equatable, Identifiable {
    case thinking(id: String, text: String, isStreaming: Bool)
    case text(id: String, rawText: String, markdownBlocks: [ChatMarkdownBlock])
    case tool(ChatToolCall)

    public var id: String {
        switch self {
        case let .thinking(id, _, _):
            return id
        case let .text(id, _, _):
            return id
        case let .tool(call):
            return "tool_\(call.id)"
        }
    }
}

/// 面向 UI 渲染的预聚合条目（连续 2+ 个工具自动聚合成步骤组，避免在 SwiftUI `body` 聚合）。
public enum ChatRenderEntry: Sendable, Equatable, Identifiable {
    case thinking(id: String, text: String, isStreaming: Bool)
    case markdown(id: String, rawText: String, blocks: [ChatMarkdownBlock])
    case singleTool(ChatToolCall)
    case toolGroup(id: String, tools: [ChatToolCall])

    public var id: String {
        switch self {
        case let .thinking(id, _, _):
            return id
        case let .markdown(id, _, _):
            return id
        case let .singleTool(call):
            return "tool_\(call.id)"
        case let .toolGroup(id, _):
            return id
        }
    }
}

/// 对话流中的单条消息模型。
public struct ChatMessageItem: Sendable, Equatable, Identifiable {
    public enum Role: Sendable, Equatable {
        case user(delivery: ChatDeliveryMode)
        case assistant
        case systemError
    }

    public let id: String
    public let role: Role
    public let turnId: String?
    public var text: String
    public var thinking: String
    public var tools: [ChatToolCall]
    public var blocks: [ChatMessageBlock]
    public internal(set) var renderEntries: [ChatRenderEntry]
    public var timestampMs: Int64
    public var isStreaming: Bool
    var nextBlockCounter: Int = 0

    /// 供向上分页滚动锚点保位使用的精确首块 ID（跨页合并进首条消息时依然指向原首块）。
    public var firstAnchorId: String {
        renderEntries.first?.id ?? id
    }

    /// 供助手回复「复制全文」使用的纯正文 Markdown（不含思考过程与工具输出）。
    public var copyableResponseText: String {
        if role != .assistant {
            return text
        }
        let parts = blocks.compactMap { block -> String? in
            if case let .text(_, rawText, _) = block {
                let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }
        if !parts.isEmpty {
            return parts.joined(separator: "\n\n")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 兼容初始化器：按 `thinking` → `tools` → `text` 构建初始有序块。
    public init(
        id: String,
        role: Role,
        turnId: String? = nil,
        text: String = "",
        thinking: String = "",
        tools: [ChatToolCall] = [],
        timestampMs: Int64,
        isStreaming: Bool = false
    ) {
        self.id = id
        self.role = role
        self.turnId = turnId
        self.text = text
        self.thinking = thinking
        self.tools = tools
        self.timestampMs = timestampMs
        self.isStreaming = isStreaming

        var initialBlocks: [ChatMessageBlock] = []
        var counter = 0
        if role == .assistant {
            if !thinking.isEmpty {
                initialBlocks.append(.thinking(id: "\(id)_th_\(counter)", text: thinking, isStreaming: isStreaming))
                counter += 1
            }
            for tool in tools {
                initialBlocks.append(.tool(tool))
            }
            if !text.isEmpty {
                let blockId = "\(id)_tx_\(counter)"
                let parsed = ChatMarkdownParser.parse(text, idPrefix: blockId)
                initialBlocks.append(.text(id: blockId, rawText: text, markdownBlocks: parsed))
                counter += 1
            }
        }
        blocks = initialBlocks
        nextBlockCounter = counter
        renderEntries = Self.buildRenderEntries(from: initialBlocks)
    }

    /// 交错时间线初始化器（用于构造真实交错的测试或预览消息）。
    public init(
        id: String,
        role: Role = .assistant,
        turnId: String? = nil,
        blocks: [ChatMessageBlock],
        timestampMs: Int64,
        isStreaming: Bool = false
    ) {
        self.id = id
        self.role = role
        self.turnId = turnId
        self.blocks = blocks
        self.timestampMs = timestampMs
        self.isStreaming = isStreaming
        text = ""
        thinking = ""
        tools = []
        nextBlockCounter = blocks.count
        renderEntries = []
        rebuildDerivedState()
    }
}

/// 跨分页边界先于 `tool_start` 抵达的孤儿 `tool_output` / `tool_end` 缓存（供向上分页回填精确状态与耗时）。
public struct DeferredToolCompletion: Sendable, Equatable {
    public var output: String
    public var hasEnded: Bool
    public var succeeded: Bool
    public var durationMs: Int?
    public var preview: String?

    public init(
        output: String = "",
        hasEnded: Bool = false,
        succeeded: Bool = true,
        durationMs: Int? = nil,
        preview: String? = nil
    ) {
        self.output = output
        self.hasEnded = hasEnded
        self.succeeded = succeeded
        self.durationMs = durationMs
        self.preview = preview
    }
}

/// 单个 `(hostId, sessionId)` 的流式对话状态。
public struct SessionStreamState: Sendable, Equatable {
    public let key: SessionKey
    public var messages: [ChatMessageItem]
    /// Sequence of the last turn boundary, independent of streamed text deltas.
    public internal(set) var turnBoundary: UInt64 = 0
    public var lastAppliedSeq: UInt64
    public var earliestLoadedSeq: UInt64
    public var hasMoreHistory: Bool
    public var isLoadingHistory: Bool
    public var historyError: String?
    public var hasSeqGap: Bool
    public var snapshotNotice: String?
    public var isAttached: Bool
    /// 初次进入会话等待 `session.attach` 回放的同步态（防止闪现空会话占位）。
    public var isInitialSyncing: Bool
    /// 是否已完成至少一次有效同步或事件抵达。
    public var hasCompletedInitialSync: Bool
    /// 每次向上分页实际前置或合入历史内容时自增，用于稳定触发滚动锚点保位。
    public var prependGeneration: UInt64
    /// 跨分页边界先抵达的孤儿工具输出/结束记录，等待更早分页中的 `tool_start` 合并回填。
    var deferredToolsById: [String: DeferredToolCompletion] = [:]

    public init(
        key: SessionKey,
        messages: [ChatMessageItem] = [],
        lastAppliedSeq: UInt64 = 0,
        earliestLoadedSeq: UInt64 = 0,
        hasMoreHistory: Bool = false,
        isLoadingHistory: Bool = false,
        historyError: String? = nil,
        hasSeqGap: Bool = false,
        snapshotNotice: String? = nil,
        isAttached: Bool = false,
        isInitialSyncing: Bool = false,
        hasCompletedInitialSync: Bool = false,
        prependGeneration: UInt64 = 0
    ) {
        self.key = key
        self.messages = messages
        self.lastAppliedSeq = lastAppliedSeq
        self.earliestLoadedSeq = earliestLoadedSeq
        self.hasMoreHistory = hasMoreHistory
        self.isLoadingHistory = isLoadingHistory
        self.historyError = historyError
        self.hasSeqGap = hasSeqGap
        self.snapshotNotice = snapshotNotice
        self.isAttached = isAttached
        self.isInitialSyncing = isInitialSyncing
        self.hasCompletedInitialSync = hasCompletedInitialSync
        self.prependGeneration = prependGeneration
    }

    /// 提取用于 Home 会话卡片展示的最近一条摘要片段。
    public var latestPreviewSnippet: String? {
        for message in messages.reversed() {
            let trimmedText = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedText.isEmpty {
                return String(trimmedText.prefix(120))
            }
            if let lastTool = message.tools.last {
                return "\(lastTool.name): \(lastTool.summary)"
            }
            let trimmedThinking = message.thinking.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedThinking.isEmpty {
                return String(trimmedThinking.prefix(120))
            }
        }
        return nil
    }

    /// 提取首条有效用户提问的单行清洗标题（供未升级旧版宿主机时的客户端兜底标题展示）。
    public var firstUserTitleSnippet: String? {
        for message in messages {
            guard case .user = message.role else { continue }
            if let derived = Self.deriveTitleSnippet(from: message.text) {
                return derived
            }
        }
        return nil
    }

    private static func deriveTitleSnippet(from raw: String) -> String? {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: true) {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("```") || line.hasPrefix("~~~") {
                continue
            }
            while line.hasPrefix("#") || line.hasPrefix(">") || line.hasPrefix("- ") || line.hasPrefix("* ") {
                if line.hasPrefix("- ") || line.hasPrefix("* ") {
                    line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                } else {
                    line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
                }
            }
            if line.hasPrefix("/"), let spaceIdx = line.firstIndex(where: \.isWhitespace) {
                let rest = line[spaceIdx...].trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty {
                    line = rest
                }
            }
            let collapsed = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !collapsed.isEmpty else { continue }
            if collapsed.count <= 48 {
                return collapsed
            }
            return String(collapsed.prefix(48)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return nil
    }
}
