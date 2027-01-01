import Foundation

/// 纯原生 Plan Markdown 解析结果（所有类型均为不可变 `Sendable` 值类型，彻底隔离底层解析库）。
public struct PlanDocument: Sendable, Equatable {
    public let blocks: [PlanBlock]

    public var isEmpty: Bool {
        blocks.isEmpty
    }

    public var questions: [PlanQuestion] {
        blocks.compactMap { block in
            if case let .question(question) = block.kind {
                return question
            }
            return nil
        }
    }

    public init(blocks: [PlanBlock]) {
        self.blocks = blocks
    }
}

/// 单个可独立渲染与批注的 Plan 内容块。
public struct PlanBlock: Sendable, Equatable, Identifiable {
    /// 稳定确定性块标识（如 `b_a1b2c3d4`，用于段落 Comment 与 `REVIEW_STALE` 刷新后保留批注）。
    public let id: String
    public let kind: PlanBlockKind
    /// 去除 Markdown 语法后的纯文本摘要（用于 `ReviewComment.quote` 与已有批注匹配）。
    public let plainText: String

    public var isCommentable: Bool {
        switch kind {
        case .paragraph, .list, .blockquote, .heading, .codeBlock:
            return !plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .thematicBreak, .question:
            return false
        }
    }

    /// 检查给定引用文本是否命中当前块（用于高亮 `review.detail.existingAnnotations`）。
    public func matchesQuote(_ quote: String) -> Bool {
        let normalizedQuote = Self.normalizeForMatching(quote)
        guard !normalizedQuote.isEmpty else { return false }
        let normalizedBlock = Self.normalizeForMatching(plainText)
        guard !normalizedBlock.isEmpty else { return false }
        return normalizedBlock == normalizedQuote
            || normalizedBlock.contains(normalizedQuote)
            || normalizedQuote.contains(normalizedBlock)
    }

    public init(id: String, kind: PlanBlockKind, plainText: String) {
        self.id = id
        self.kind = kind
        self.plainText = plainText
    }

    private static func normalizeForMatching(_ text: String) -> String {
        text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }
}

/// Plan 分块语义类型。
public enum PlanBlockKind: Sendable, Equatable {
    case heading(level: Int, text: String, markdown: String)
    case paragraph(text: String, markdown: String)
    case list(ordered: Bool, startIndex: Int, items: [PlanListItem])
    case codeBlock(language: String?, code: String)
    case blockquote(text: String, markdown: String)
    case thematicBreak
    case question(PlanQuestion)
}

/// 有序/无序/任务列表的单条列表项（支持嵌套子列表）。
public struct PlanListItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let text: String
    public let markdown: String
    public let attributed: AttributedString
    public let isChecked: Bool?
    public let children: [PlanListItem]

    public init(
        id: String,
        text: String,
        markdown: String,
        isChecked: Bool? = nil,
        children: [PlanListItem] = []
    ) {
        self.id = id
        self.text = text
        self.markdown = markdown
        attributed = ChatMarkdownParser.parseInlineAttributed(markdown.isEmpty ? text : markdown)
        self.isChecked = isChecked
        self.children = children
    }
}

/// `:::question` 交互卡片的选择模式。
public enum PlanQuestionSelectionMode: String, Sendable, Equatable, Codable {
    case single
    case multiple
}

/// `:::question` 交互卡片的单个选项。
public struct PlanQuestionOption: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let detail: String?
    public let isRecommended: Bool
    public let isDefaultSelected: Bool

    public init(
        id: String,
        title: String,
        detail: String? = nil,
        isRecommended: Bool = false,
        isDefaultSelected: Bool = false
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.isRecommended = isRecommended
        self.isDefaultSelected = isDefaultSelected
    }
}

/// `:::question` 结构化问答卡片模型。
public struct PlanQuestion: Sendable, Equatable, Identifiable {
    public let id: String
    public let prompt: String
    public let selectionMode: PlanQuestionSelectionMode
    public let options: [PlanQuestionOption]

    public init(
        id: String,
        prompt: String,
        selectionMode: PlanQuestionSelectionMode,
        options: [PlanQuestionOption]
    ) {
        self.id = id
        self.prompt = prompt
        self.selectionMode = selectionMode
        self.options = options
    }
}
