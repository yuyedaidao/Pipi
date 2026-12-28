import Foundation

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

/// 预解析的正文分块（在 Reducer 层预计算，避免在 SwiftUI `body` 内执行正则/围栏拆分）。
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
    public var segments: [ChatContentSegment]
    public var thinking: String
    public var tools: [ChatToolCall]
    public var timestampMs: Int64
    public var isStreaming: Bool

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
        segments = Self.parseSegments(from: text, messageId: id)
        self.thinking = thinking
        self.tools = tools
        self.timestampMs = timestampMs
        self.isStreaming = isStreaming
    }

    /// 更新正文并同步刷新预解析分块缓存。
    public mutating func appendText(_ delta: String) {
        guard !delta.isEmpty else { return }
        text.append(delta)
        segments = Self.parseSegments(from: text, messageId: id)
    }

    /// 轻量围栏代码块拆分器（` ```lang ... ``` `），支持流式未闭合代码块。
    public static func parseSegments(from text: String, messageId: String) -> [ChatContentSegment] {
        guard !text.isEmpty else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var result: [ChatContentSegment] = []
        var proseLines: [Substring] = []
        var codeLines: [Substring] = []
        var inCodeFence = false
        var codeLanguage: String?
        var segmentIndex = 0

        func flushProse() {
            let joined = proseLines.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                result.append(.prose(id: "\(messageId)_p_\(segmentIndex)", text: joined))
                segmentIndex += 1
            }
            proseLines.removeAll(keepingCapacity: true)
        }

        func flushCode() {
            let joined = codeLines.joined(separator: "\n")
            result.append(.code(id: "\(messageId)_c_\(segmentIndex)", language: codeLanguage, code: joined))
            segmentIndex += 1
            codeLines.removeAll(keepingCapacity: true)
            codeLanguage = nil
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCodeFence {
                    flushCode()
                    inCodeFence = false
                } else {
                    flushProse()
                    let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    codeLanguage = lang.isEmpty ? nil : lang
                    inCodeFence = true
                }
            } else if inCodeFence {
                codeLines.append(line)
            } else {
                proseLines.append(line)
            }
        }

        if inCodeFence {
            flushCode()
        } else {
            flushProse()
        }
        return result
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
        isAttached: Bool = false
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
}
