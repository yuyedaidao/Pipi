import Foundation
import Markdown

/// Plan Markdown 纯原生分块解析器（严格在 `PipiMarkdown` 模块内部封装 `swiftlang/swift-markdown`）。
public enum PlanMarkdownParser {
    /// 将 Plannotator 返回的 Markdown 原文解析为不可变 `PlanDocument`。
    /// 保证对空字符串、畸形围栏、未闭合 `:::question` 等异常输入零崩溃容错。
    public static func parse(_ markdown: String) -> PlanDocument {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return PlanDocument(blocks: [])
        }

        let segments = QuestionBlockExtractor.split(normalized)
        var idGenerator = StableBlockIDGenerator()
        var blocks: [PlanBlock] = []

        for segment in segments {
            switch segment {
            case let .markdown(chunk):
                let doc = Document(parsing: chunk)
                for child in doc.blockChildren {
                    blocks.append(contentsOf: convertBlockMarkup(child, idGenerator: &idGenerator))
                }

            case let .question(rawQuestion):
                let tempId = idGenerator.nextID(
                    kindTag: "q",
                    content: rawQuestion.bodyLines.joined(separator: "\n")
                )
                if let question = QuestionBlockExtractor.parseQuestion(rawQuestion, questionId: tempId) {
                    blocks.append(
                        PlanBlock(
                            id: question.id,
                            kind: .question(question),
                            plainText: question.prompt
                        )
                    )
                } else {
                    let fallbackText = rawQuestion.bodyLines
                        .joined(separator: "\n")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !fallbackText.isEmpty {
                        let blockId = idGenerator.nextID(kindTag: "p", content: fallbackText)
                        blocks.append(
                            PlanBlock(
                                id: blockId,
                                kind: .paragraph(text: fallbackText, markdown: fallbackText),
                                plainText: fallbackText
                            )
                        )
                    }
                }
            }
        }

        return PlanDocument(blocks: blocks)
    }

    // MARK: - swift-markdown AST 映射

    private static func convertBlockMarkup(
        _ markup: any BlockMarkup,
        idGenerator: inout StableBlockIDGenerator
    ) -> [PlanBlock] {
        switch markup {
        case let heading as Heading:
            return convertHeading(heading, idGenerator: &idGenerator)

        case let paragraph as Paragraph:
            return convertParagraph(paragraph, idGenerator: &idGenerator)

        case let codeBlock as CodeBlock:
            return convertCodeBlock(codeBlock, idGenerator: &idGenerator)

        case let unordered as UnorderedList:
            return convertList(ordered: false, startIndex: 1, listItems: Array(unordered.listItems), idGenerator: &idGenerator)

        case let ordered as OrderedList:
            return convertList(
                ordered: true,
                startIndex: Int(ordered.startIndex),
                listItems: Array(ordered.listItems),
                idGenerator: &idGenerator
            )

        case let quote as BlockQuote:
            return convertBlockQuote(quote, idGenerator: &idGenerator)

        case is ThematicBreak:
            let id = idGenerator.nextID(kindTag: "hr", content: "---")
            return [PlanBlock(id: id, kind: .thematicBreak, plainText: "")]

        default:
            return convertFallbackBlock(markup, idGenerator: &idGenerator)
        }
    }

    private static func convertHeading(
        _ heading: Heading,
        idGenerator: inout StableBlockIDGenerator
    ) -> [PlanBlock] {
        let plain = extractPlainText(from: heading)
        guard !plain.isEmpty else { return [] }
        let formatted = heading.format().trimmingCharacters(in: .whitespacesAndNewlines)
        let inlineMarkdown = stripLeadingHeadingHashes(formatted)
        let id = idGenerator.nextID(kindTag: "h\(heading.level)", content: plain)
        return [
            PlanBlock(
                id: id,
                kind: .heading(level: heading.level, text: plain, markdown: inlineMarkdown),
                plainText: plain
            ),
        ]
    }

    private static func convertParagraph(
        _ paragraph: Paragraph,
        idGenerator: inout StableBlockIDGenerator
    ) -> [PlanBlock] {
        let plain = extractPlainText(from: paragraph)
        guard !plain.isEmpty else { return [] }
        let rawMarkdown = paragraph.format().trimmingCharacters(in: .whitespacesAndNewlines)
        let id = idGenerator.nextID(kindTag: "p", content: plain)
        return [
            PlanBlock(
                id: id,
                kind: .paragraph(text: plain, markdown: rawMarkdown),
                plainText: plain
            ),
        ]
    }

    private static func convertCodeBlock(
        _ codeBlock: CodeBlock,
        idGenerator: inout StableBlockIDGenerator
    ) -> [PlanBlock] {
        let code = trimTrailingSingleNewline(codeBlock.code)
        let lang = codeBlock.language?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLang = (lang?.isEmpty == false) ? lang : nil
        let id = idGenerator.nextID(kindTag: "code", content: "\(cleanLang ?? "")\n\(code)")
        return [
            PlanBlock(
                id: id,
                kind: .codeBlock(language: cleanLang, code: code),
                plainText: code
            ),
        ]
    }

    private static func convertBlockQuote(
        _ quote: BlockQuote,
        idGenerator: inout StableBlockIDGenerator
    ) -> [PlanBlock] {
        let plain = extractPlainText(from: quote)
        guard !plain.isEmpty else { return [] }
        let rawMarkdown = quote.children
            .map { $0.format().trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let id = idGenerator.nextID(kindTag: "quote", content: plain)
        return [
            PlanBlock(
                id: id,
                kind: .blockquote(text: plain, markdown: rawMarkdown),
                plainText: plain
            ),
        ]
    }

    private static func convertFallbackBlock(
        _ markup: any BlockMarkup,
        idGenerator: inout StableBlockIDGenerator
    ) -> [PlanBlock] {
        let fallback = extractPlainText(from: markup)
        guard !fallback.isEmpty else { return [] }
        let rawMarkdown = markup.format().trimmingCharacters(in: .whitespacesAndNewlines)
        let id = idGenerator.nextID(kindTag: "blk", content: fallback)
        return [
            PlanBlock(
                id: id,
                kind: .paragraph(text: fallback, markdown: rawMarkdown),
                plainText: fallback
            ),
        ]
    }

    private static func convertList(
        ordered: Bool,
        startIndex: Int,
        listItems: [ListItem],
        idGenerator: inout StableBlockIDGenerator
    ) -> [PlanBlock] {
        let converted = listItems.enumerated().map { idx, item in
            convertListItem(item, prefix: "\(ordered ? "ol" : "ul")_\(idx)")
        }
        guard !converted.isEmpty else { return [] }
        let plain = flattenListPlainText(converted)
        let id = idGenerator.nextID(kindTag: ordered ? "ol" : "ul", content: plain)
        return [
            PlanBlock(
                id: id,
                kind: .list(ordered: ordered, startIndex: startIndex, items: converted),
                plainText: plain
            ),
        ]
    }

    private static func convertListItem(_ item: ListItem, prefix: String) -> PlanListItem {
        var textParts: [String] = []
        var markdownParts: [String] = []
        var nestedChildren: [PlanListItem] = []

        for child in item.blockChildren {
            if let nestedUnordered = child as? UnorderedList {
                for (subIdx, subItem) in nestedUnordered.listItems.enumerated() {
                    nestedChildren.append(convertListItem(subItem, prefix: "\(prefix)_u\(subIdx)"))
                }
            } else if let nestedOrdered = child as? OrderedList {
                for (subIdx, subItem) in nestedOrdered.listItems.enumerated() {
                    nestedChildren.append(convertListItem(subItem, prefix: "\(prefix)_o\(subIdx)"))
                }
            } else {
                let plain = extractPlainText(from: child)
                if !plain.isEmpty {
                    textParts.append(plain)
                }
                let markdownPart = child.format().trimmingCharacters(in: .whitespacesAndNewlines)
                if !markdownPart.isEmpty {
                    markdownParts.append(markdownPart)
                }
            }
        }

        let isChecked: Bool?
        switch item.checkbox {
        case .checked:
            isChecked = true
        case .unchecked:
            isChecked = false
        case nil:
            isChecked = nil
        }

        return PlanListItem(
            id: prefix,
            text: textParts.joined(separator: " "),
            markdown: markdownParts.joined(separator: "\n"),
            isChecked: isChecked,
            children: nestedChildren
        )
    }

    private static func flattenListPlainText(_ items: [PlanListItem]) -> String {
        var lines: [String] = []
        for item in items {
            if !item.text.isEmpty {
                lines.append(item.text)
            }
            if !item.children.isEmpty {
                lines.append(flattenListPlainText(item.children))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func extractPlainText(from markup: any Markup) -> String {
        var extractor = PlainTextExtractor()
        extractor.visit(markup)
        return extractor.result
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func stripLeadingHeadingHashes(_ text: String) -> String {
        var view = text[...]
        while view.first == "#" {
            view = view.dropFirst()
        }
        return view.trimmingCharacters(in: .whitespaces)
    }

    private static func trimTrailingSingleNewline(_ code: String) -> String {
        if code.hasSuffix("\n") {
            return String(code.dropLast())
        }
        return code
    }
}

private struct PlainTextExtractor: MarkupWalker {
    var parts: [String] = []

    var result: String {
        parts.joined()
    }

    mutating func visitText(_ text: Text) {
        parts.append(text.string)
    }

    mutating func visitInlineCode(_ inlineCode: InlineCode) {
        parts.append(inlineCode.code)
    }

    mutating func visitCodeBlock(_ codeBlock: CodeBlock) {
        parts.append(codeBlock.code)
    }

    mutating func visitSoftBreak(_ softBreak: SoftBreak) {
        parts.append(" ")
    }

    mutating func visitLineBreak(_ lineBreak: LineBreak) {
        parts.append(" ")
    }

    mutating func visitParagraph(_ paragraph: Paragraph) {
        if !parts.isEmpty { parts.append(" ") }
        descendInto(paragraph)
    }
}

/// 确定性 FNV-1a 64-bit `blockId` 生成器（跨进程/跨刷新 100% 稳定，重复内容自动追加序号后缀）。
private struct StableBlockIDGenerator {
    private var seenCounts: [String: Int] = [:]

    mutating func nextID(kindTag: String, content: String) -> String {
        let normalizedContent = content
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let digest = fnv1a64Hex("\(kindTag)|\(normalizedContent)")
        let base = "b_\(digest.prefix(8))"
        let count = seenCounts[base, default: 0] + 1
        seenCounts[base] = count
        return count == 1 ? base : "\(base)_\(count)"
    }

    private func fnv1a64Hex(_ input: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }
}
