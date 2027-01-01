import Foundation
import Markdown

/// 对话正文完整 GFM Markdown 解析器（在 `PipiMarkdown` 内封装 `swiftlang/swift-markdown`）。
///
/// 职责边界：
/// - 完整支持标题、段落、有序/无序/任务嵌套列表、引用、分割线、GFM 表格与语法高亮代码块；
/// - 不解析 Plannotator 专属 `:::question` 指令，保持普通对话原文语义；
/// - 对未闭合流式围栏代码块、畸形表格、空输入零崩溃容错。
public enum ChatMarkdownParser {
    /// 在后台预解析行内 Markdown（用于 `heading`、`paragraph`、`blockquote`、`PlanListItem`、`MarkdownTableCell`）。
    public static func parseInlineAttributed(_ source: String) -> AttributedString {
        guard !source.isEmpty else { return AttributedString() }
        if let attributed = try? AttributedString(
            markdown: source,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return attributed
        }
        return AttributedString(source)
    }

    public static func parse(_ markdown: String, idPrefix: String) -> [ChatMarkdownBlock] {
        let normalized = normalizeLineEndings(markdown)
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        return parseNormalized(normalized, idPrefix: idPrefix, startIndex: 0)
    }

    /// 面向高频流式追加的增量分块解析：复用已闭合前序块（含已完成语法高亮 Token），
    /// 仅重解析最后一个安全顶层 `\n\n` 边界之后的活跃尾块。
    public static func parseIncremental(
        previousText: String,
        previousBlocks: [ChatMarkdownBlock],
        newText: String,
        idPrefix: String
    ) -> [ChatMarkdownBlock] {
        let normalizedNew = normalizeLineEndings(newText)
        guard !normalizedNew.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }

        let normalizedPrev = normalizeLineEndings(previousText)
        guard !normalizedPrev.isEmpty,
              normalizedNew.hasPrefix(normalizedPrev),
              previousBlocks.count >= 2,
              let splitRange = lastSafeTopLevelSplit(in: normalizedPrev)
        else {
            return parseNormalized(normalizedNew, idPrefix: idPrefix, startIndex: 0)
        }

        let stablePrefix = String(normalizedNew[..<splitRange.lowerBound])
        let previousTail = String(normalizedPrev[splitRange.upperBound...])
        let activeTail = String(normalizedNew[splitRange.upperBound...])
        guard !stablePrefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return parseNormalized(normalizedNew, idPrefix: idPrefix, startIndex: 0)
        }

        // 先对旧尾块（O(1) 体积）计算精确块数，确保即使尾块包含 `# Heading\nBody` 多块也绝不重复。
        let prevTailBlockCount = parseNormalized(previousTail, idPrefix: idPrefix, startIndex: 0).count
        guard prevTailBlockCount > 0, previousBlocks.count >= prevTailBlockCount else {
            return parseNormalized(normalizedNew, idPrefix: idPrefix, startIndex: 0)
        }

        let tailStartIndex = previousBlocks.count - prevTailBlockCount
        let frozenBlocks = Array(previousBlocks.prefix(tailStartIndex))
        let reparsedTail = parseNormalized(activeTail, idPrefix: idPrefix, startIndex: tailStartIndex)
        guard !reparsedTail.isEmpty else {
            return frozenBlocks
        }
        return frozenBlocks + reparsedTail
    }

    private static func normalizeLineEndings(_ markdown: String) -> String {
        markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func parseNormalized(
        _ normalized: String,
        idPrefix: String,
        startIndex: Int
    ) -> [ChatMarkdownBlock] {
        let doc = Document(parsing: normalized)
        var blocks: [ChatMarkdownBlock] = []
        var blockIndex = startIndex

        for child in doc.blockChildren {
            if let converted = convertBlock(child, idPrefix: idPrefix, index: blockIndex) {
                blocks.append(converted)
                blockIndex += 1
            }
        }
        return applyIncompleteFenceGuardIfNeeded(blocks: blocks, rawText: normalized, idPrefix: idPrefix)
    }

    /// 避免流式输出刚吐出半截围栏起始符（如 `` ```sw ``）时短暂渲染为普通段落造成闪烁。
    private static func applyIncompleteFenceGuardIfNeeded(
        blocks: [ChatMarkdownBlock],
        rawText: String,
        idPrefix: String
    ) -> [ChatMarkdownBlock] {
        guard let last = blocks.last,
              case let .paragraph(text, _) = last.kind
        else {
            return blocks
        }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") else {
            return blocks
        }
        // 仅拦截单行未闭合围栏起始符（不含内部换行）
        guard !rawText.hasSuffix("\n"), !trimmed.contains("\n") else {
            return blocks
        }
        let fenceChar: Character = trimmed.hasPrefix("`") ? "`" : "~"
        var fenceLen = 0
        for character in trimmed {
            if character == fenceChar { fenceLen += 1 } else { break }
        }
        guard fenceLen >= 3 else { return blocks }
        let langPart = String(trimmed.dropFirst(fenceLen)).trimmingCharacters(in: .whitespaces)
        let isValidLang = langPart.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "+" || $0 == "-" }
        guard isValidLang else { return blocks }
        var updated = blocks
        let idx = max(0, updated.count - 1)
        let lang = langPart.isEmpty ? nil : langPart
        updated[idx] = ChatMarkdownBlock(
            id: "\(idPrefix)_code_\(idx)",
            kind: .codeBlock(language: lang, code: "", tokens: [])
        )
        return updated
    }

    /// 在文本内查找最后一个不在围栏代码块内、且后接非缩进续行/非表格行的 `\n\n` 安全切分点。
    private static func lastSafeTopLevelSplit(in text: String) -> Range<String.Index>? {
        var inFence = false
        var fenceChar: Character = "`"
        var fenceCount = 0
        var lastSplit: Range<String.Index>?
        var lineStart = text.startIndex

        while lineStart < text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
            let line = text[lineStart ..< lineEnd]
            let trimmed = line.drop { $0 == " " || $0 == "\t" }

            if let opener = parseFenceMarker(trimmed) {
                if !inFence {
                    inFence = true
                    fenceChar = opener.char
                    fenceCount = opener.count
                } else if opener.char == fenceChar, opener.count >= fenceCount, opener.restIsWhitespace {
                    inFence = false
                }
            }

            if !inFence, lineEnd < text.endIndex {
                let nextStart = text.index(after: lineEnd)
                if nextStart < text.endIndex, text[nextStart] == "\n" {
                    let afterBlank = text.index(after: nextStart)
                    if afterBlank < text.endIndex, isSafeBlockStart(at: afterBlank, in: text) {
                        lastSplit = lineEnd ..< afterBlank
                    }
                }
            }
            if lineEnd == text.endIndex { break }
            lineStart = text.index(after: lineEnd)
        }
        return lastSplit
    }

    private static func isSafeBlockStart(at index: String.Index, in text: String) -> Bool {
        let nextLineEnd = text[index...].firstIndex(of: "\n") ?? text.endIndex
        let nextLine = text[index ..< nextLineEnd]
        if nextLine.isEmpty || nextLine.hasPrefix(" ") || nextLine.hasPrefix("\t") {
            return false
        }
        // 避免切分可能仍在续接的表格/引用/列表/Setext 标题边界
        let first = nextLine.first
        if first == "|" || first == ">" || first == "-" || first == "*" || first == "+" || first == "=" {
            return false
        }
        if let first, first.isNumber {
            return false
        }
        return true
    }

    private struct FenceMarker {
        let char: Character
        let count: Int
        let restIsWhitespace: Bool
    }

    private static func parseFenceMarker(_ line: Substring) -> FenceMarker? {
        guard let first = line.first, first == "`" || first == "~" else { return nil }
        var count = 0
        var idx = line.startIndex
        while idx < line.endIndex, line[idx] == first {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= 3 else { return nil }
        let rest = line[idx...]
        let restIsWS = rest.allSatisfy { $0 == " " || $0 == "\t" }
        return FenceMarker(char: first, count: count, restIsWhitespace: restIsWS)
    }

    private static func convertBlock(
        _ markup: any BlockMarkup,
        idPrefix: String,
        index: Int
    ) -> ChatMarkdownBlock? {
        switch markup {
        case let heading as Heading:
            return convertHeading(heading, blockId: "\(idPrefix)_h_\(index)")
        case let paragraph as Paragraph:
            return convertParagraph(paragraph, blockId: "\(idPrefix)_p_\(index)")
        case let codeBlock as CodeBlock:
            return convertCodeBlock(codeBlock, blockId: "\(idPrefix)_code_\(index)")
        case let unordered as UnorderedList:
            return convertUnorderedList(unordered, blockId: "\(idPrefix)_ul_\(index)")
        case let ordered as OrderedList:
            return convertOrderedList(ordered, blockId: "\(idPrefix)_ol_\(index)")
        case let quote as BlockQuote:
            return convertBlockQuote(quote, blockId: "\(idPrefix)_bq_\(index)")
        case let table as Table:
            return convertTable(table, blockId: "\(idPrefix)_tbl_\(index)")
        case is ThematicBreak:
            return ChatMarkdownBlock(id: "\(idPrefix)_hr_\(index)", kind: .thematicBreak)
        default:
            return convertFallback(markup, blockId: "\(idPrefix)_p_\(index)")
        }
    }

    private static func convertHeading(_ heading: Heading, blockId: String) -> ChatMarkdownBlock? {
        let plain = PlanMarkdownParser.extractPlainText(from: heading)
        guard !plain.isEmpty else { return nil }
        let formatted = heading.format().trimmingCharacters(in: .whitespacesAndNewlines)
        let inlineMarkdown = PlanMarkdownParser.stripLeadingHeadingHashes(formatted)
        return ChatMarkdownBlock(
            id: blockId,
            kind: .heading(level: heading.level, text: plain, markdown: inlineMarkdown),
            attributed: parseInlineAttributed(inlineMarkdown)
        )
    }

    private static func convertParagraph(_ paragraph: Paragraph, blockId: String) -> ChatMarkdownBlock? {
        let plain = PlanMarkdownParser.extractPlainText(from: paragraph)
        guard !plain.isEmpty else { return nil }
        let rawMarkdown = paragraph.format().trimmingCharacters(in: .whitespacesAndNewlines)
        return ChatMarkdownBlock(
            id: blockId,
            kind: .paragraph(text: plain, markdown: rawMarkdown),
            attributed: parseInlineAttributed(rawMarkdown)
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
            kind: .blockquote(text: plain, markdown: rawMarkdown),
            attributed: parseInlineAttributed(rawMarkdown)
        )
    }

    private static func convertFallback(_ markup: any BlockMarkup, blockId: String) -> ChatMarkdownBlock? {
        let plain = PlanMarkdownParser.extractPlainText(from: markup)
        guard !plain.isEmpty else { return nil }
        let rawMarkdown = markup.format().trimmingCharacters(in: .whitespacesAndNewlines)
        return ChatMarkdownBlock(
            id: blockId,
            kind: .paragraph(text: plain, markdown: rawMarkdown),
            attributed: parseInlineAttributed(rawMarkdown)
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
