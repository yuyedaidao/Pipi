import Foundation

/// GFM 表格列对齐方式。
public enum MarkdownTableAlignment: Sendable, Equatable {
    case left
    case center
    case right
    case none
}

/// GFM 表格单元格（同时保留纯文本、行内 Markdown 与预解析 `AttributedString`）。
public struct MarkdownTableCell: Sendable, Equatable {
    public let text: String
    public let markdown: String
    public let attributed: AttributedString

    public init(text: String, markdown: String) {
        self.text = text
        self.markdown = markdown
        attributed = ChatMarkdownParser.parseInlineAttributed(markdown.isEmpty ? text : markdown)
    }
}

/// GFM 表格模型（表头、列对齐与行数据）。
public struct MarkdownTable: Sendable, Equatable {
    public let headers: [MarkdownTableCell]
    public let alignments: [MarkdownTableAlignment]
    public let rows: [[MarkdownTableCell]]

    public var columnCount: Int {
        max(headers.count, rows.map(\.count).max() ?? 0)
    }

    public init(
        headers: [MarkdownTableCell],
        alignments: [MarkdownTableAlignment],
        rows: [[MarkdownTableCell]]
    ) {
        self.headers = headers
        self.alignments = alignments
        self.rows = rows
    }
}

/// 零依赖语义代码语法高亮 Token 类型（由 UI 层映射到 Apple 系统动态语义色）。
public enum CodeTokenKind: Sendable, Equatable {
    case plain
    case keyword
    case string
    case comment
    case number
    case type
    case attribute
}

/// 单个语法高亮片段。
public struct CodeToken: Sendable, Equatable {
    public let text: String
    public let kind: CodeTokenKind

    public init(text: String, kind: CodeTokenKind) {
        self.text = text
        self.kind = kind
    }
}

/// 对话正文预解析 GFM 内容块（纯不可变 `Sendable`，供 `PipiRuntime` 缓存与 SwiftUI 零解析渲染）。
public struct ChatMarkdownBlock: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case heading(level: Int, text: String, markdown: String)
        case paragraph(text: String, markdown: String)
        case list(ordered: Bool, startIndex: Int, items: [PlanListItem])
        case codeBlock(language: String?, code: String, tokens: [CodeToken])
        case blockquote(text: String, markdown: String)
        case table(MarkdownTable)
        case thematicBreak
    }

    public let id: String
    public let kind: Kind
    /// 对行内 Markdown 块（heading / paragraph / blockquote）在后台预解析的 `AttributedString`。
    public let attributed: AttributedString?

    public init(id: String, kind: Kind, attributed: AttributedString? = nil) {
        self.id = id
        self.kind = kind
        self.attributed = attributed
    }
}
