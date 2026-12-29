import Foundation
import Markdown

/// 对话正文完整 GFM Markdown 解析器（在 `PipiMarkdown` 内封装 `swiftlang/swift-markdown`）。
///
/// 职责边界：
/// - 完整支持标题、段落、有序/无序/任务嵌套列表、引用、分割线、GFM 表格与语法高亮代码块；
/// - 不解析 Plannotator 专属 `:::question` 指令，保持普通对话原文语义；
/// - 对未闭合流式围栏代码块、畸形表格、空输入零崩溃容错。
public enum ChatMarkdownParser {
    public static func parse(_ markdown: String, idPrefix: String) -> [ChatMarkdownBlock] {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }

        let doc = Document(parsing: normalized)
        var blocks: [ChatMarkdownBlock] = []
        var blockIndex = 0

        for child in doc.blockChildren {
            if let converted = convertBlock(child, idPrefix: idPrefix, index: blockIndex) {
                blocks.append(converted)
                blockIndex += 1
            }
        }
        return blocks
    }

    private static func convertBlock(
        _ markup: any BlockMarkup,
        idPrefix: String,
        index: Int
    ) -> ChatMarkdownBlock? {
        let blockId = "\(idPrefix)_md_\(index)"
        switch markup {
        case let heading as Heading:
            return convertHeading(heading, blockId: blockId)
        case let paragraph as Paragraph:
            return convertParagraph(paragraph, blockId: blockId)
        case let codeBlock as CodeBlock:
            return convertCodeBlock(codeBlock, blockId: blockId)
        case let unordered as UnorderedList:
            return convertUnorderedList(unordered, blockId: blockId)
        case let ordered as OrderedList:
            return convertOrderedList(ordered, blockId: blockId)
        case let quote as BlockQuote:
            return convertBlockQuote(quote, blockId: blockId)
        case let table as Table:
            return convertTable(table, blockId: blockId)
        case is ThematicBreak:
            return ChatMarkdownBlock(id: blockId, kind: .thematicBreak)
        default:
            return convertFallback(markup, blockId: blockId)
        }
    }

    private static func convertHeading(_ heading: Heading, blockId: String) -> ChatMarkdownBlock? {
        let plain = PlanMarkdownParser.extractPlainText(from: heading)
        guard !plain.isEmpty else { return nil }
        let formatted = heading.format().trimmingCharacters(in: .whitespacesAndNewlines)
        let inlineMarkdown = PlanMarkdownParser.stripLeadingHeadingHashes(formatted)
        return ChatMarkdownBlock(
            id: blockId,
            kind: .heading(level: heading.level, text: plain, markdown: inlineMarkdown)
        )
    }

    private static func convertParagraph(_ paragraph: Paragraph, blockId: String) -> ChatMarkdownBlock? {
        let plain = PlanMarkdownParser.extractPlainText(from: paragraph)
        guard !plain.isEmpty else { return nil }
        let rawMarkdown = paragraph.format().trimmingCharacters(in: .whitespacesAndNewlines)
        return ChatMarkdownBlock(
            id: blockId,
            kind: .paragraph(text: plain, markdown: rawMarkdown)
        )
    }

    private static func convertCodeBlock(_ codeBlock: CodeBlock, blockId: String) -> ChatMarkdownBlock {
        let code = PlanMarkdownParser.trimTrailingSingleNewline(codeBlock.code)
        let trimmedLang = codeBlock.language?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLang = (trimmedLang?.isEmpty == false) ? trimmedLang : nil
        let tokens = CodeSyntaxHighlighter.highlight(code, language: cleanLang)
        return ChatMarkdownBlock(
            id: blockId,
            kind: .codeBlock(language: cleanLang, code: code, tokens: tokens)
        )
    }

    private static func convertUnorderedList(_ unordered: UnorderedList, blockId: String) -> ChatMarkdownBlock? {
        let items = unordered.listItems.enumerated().map { idx, item in
            PlanMarkdownParser.convertListItem(item, prefix: "\(blockId)_ul_\(idx)")
        }
        guard !items.isEmpty else { return nil }
        return ChatMarkdownBlock(
            id: blockId,
            kind: .list(ordered: false, startIndex: 1, items: items)
        )
    }

    private static func convertOrderedList(_ ordered: OrderedList, blockId: String) -> ChatMarkdownBlock? {
        let items = ordered.listItems.enumerated().map { idx, item in
            PlanMarkdownParser.convertListItem(item, prefix: "\(blockId)_ol_\(idx)")
        }
        guard !items.isEmpty else { return nil }
        return ChatMarkdownBlock(
            id: blockId,
            kind: .list(ordered: true, startIndex: Int(ordered.startIndex), items: items)
        )
    }

    private static func convertBlockQuote(_ quote: BlockQuote, blockId: String) -> ChatMarkdownBlock? {
        let plain = PlanMarkdownParser.extractPlainText(from: quote)
        guard !plain.isEmpty else { return nil }
        let rawMarkdown = quote.children
            .map { $0.format().trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return ChatMarkdownBlock(
            id: blockId,
            kind: .blockquote(text: plain, markdown: rawMarkdown)
        )
    }

    private static func convertFallback(_ markup: any BlockMarkup, blockId: String) -> ChatMarkdownBlock? {
        let plain = PlanMarkdownParser.extractPlainText(from: markup)
        guard !plain.isEmpty else { return nil }
        let rawMarkdown = markup.format().trimmingCharacters(in: .whitespacesAndNewlines)
        return ChatMarkdownBlock(
            id: blockId,
            kind: .paragraph(text: plain, markdown: rawMarkdown)
        )
    }

    private static func convertTable(_ table: Table, blockId: String) -> ChatMarkdownBlock? {
        let headers: [MarkdownTableCell] = Array(table.head.cells.map { convertTableCell($0) })
        let alignments: [MarkdownTableAlignment] = table.columnAlignments.map { alignment in
            switch alignment {
            case .left: return .left
            case .center: return .center
            case .right: return .right
            case nil: return .none
            }
        }
        let rows: [[MarkdownTableCell]] = table.body.rows.map { row in
            Array(row.cells.map { convertTableCell($0) })
        }
        guard !headers.isEmpty || !rows.isEmpty else { return nil }
        return ChatMarkdownBlock(
            id: blockId,
            kind: .table(MarkdownTable(headers: headers, alignments: alignments, rows: rows))
        )
    }

    private static func convertTableCell(_ cell: Table.Cell) -> MarkdownTableCell {
        let plain = PlanMarkdownParser.extractPlainText(from: cell)
        let inlineMarkdown = cell.children
            .map { $0.format() }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return MarkdownTableCell(
            text: plain,
            markdown: inlineMarkdown.isEmpty ? plain : inlineMarkdown
        )
    }
}
