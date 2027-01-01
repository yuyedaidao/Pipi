import Foundation
import PipiMarkdown
import UIKit

extension NSAttributedString.Key {
    /// 连续引用块分组标识（由 `ChatProseTextView` 的 TextKit 2 装饰层绘制 3pt 圆角左竖条）。
    static let pipiBlockquoteGroup = NSAttributedString.Key("com.wyq.pipi.blockquoteGroup")
    /// 分割线占位行标识（由 `ChatProseTextView` 的 TextKit 2 装饰层绘制 0.5pt 全宽细线）。
    static let pipiThematicBreak = NSAttributedString.Key("com.wyq.pipi.thematicBreak")
}

/// 将预解析的 `[ChatMarkdownBlock]` 构建为纯 UIKit TextKit 2 `NSAttributedString`。
///
/// 严格使用 Apple 系统动态字体（Dynamic Type）与动态语义色（浅/深色自动适配），
/// 确保对话流正文与「选择文本」Sheet 的排版层级与原有 SwiftUI 渲染完全对齐，且复制输出纯净无乱码。
@MainActor
enum ChatProseAttributedBuilder {
    static func buildProse(
        blocks: [ChatMarkdownBlock],
        traitCollection: UITraitCollection
    ) -> NSAttributedString {
        buildBlocks(
            blocks,
            traitCollection: traitCollection,
            includeInteractiveContainers: false
        )
    }

    static func buildFallback(
        rawText: String,
        traitCollection: UITraitCollection
    ) -> NSAttributedString {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return NSAttributedString() }
        let inline = ChatMarkdownParser.parseInlineAttributed(rawText)
        let baseFont = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        let paragraph = makeParagraphStyle(lineSpacing: 5, spacingAfter: 0)
        return convertInline(
            inline,
            baseFont: baseFont,
            textColor: .label,
            paragraphStyle: paragraph
        )
    }

    /// 构建供「选择文本」Sheet 使用的整条消息可读富文本（无缝包含代码块与表格文本）。
    static func buildFullMessage(
        blocks: [ChatMarkdownBlock],
        fallbackRawText: String,
        traitCollection: UITraitCollection
    ) -> NSAttributedString {
        guard !blocks.isEmpty else {
            return buildFallback(rawText: fallbackRawText, traitCollection: traitCollection)
        }
        return buildBlocks(
            blocks,
            traitCollection: traitCollection,
            includeInteractiveContainers: true
        )
    }

    /// 构建供「选择文本」Sheet「原文」模式使用的等宽 Markdown 原文。
    static func buildRawMarkdown(
        _ rawText: String,
        traitCollection: UITraitCollection
    ) -> NSAttributedString {
        let font = scaledMonospacedFont(for: .callout, weight: .regular, traitCollection: traitCollection)
        let paragraph = makeParagraphStyle(lineSpacing: 4, spacingAfter: 0)
        return NSAttributedString(
            string: rawText,
            attributes: [
                .font: font,
                .foregroundColor: UIColor.label,
                .paragraphStyle: paragraph,
            ]
        )
    }

    /// 构建用户消息气泡正文（精确对齐 `.body` + `lineSpacing(4)` + `UIColor.label`）。
    static func buildUserBubbleText(
        _ text: String,
        traitCollection: UITraitCollection
    ) -> NSAttributedString {
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        let paragraph = makeParagraphStyle(lineSpacing: 4, spacingAfter: 0)
        return NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: UIColor.label,
                .paragraphStyle: paragraph,
            ]
        )
    }

    // MARK: - 块级构建

    private struct BlockContext {
        let isFirst: Bool
        let isLast: Bool
        let traitCollection: UITraitCollection
        let includeInteractiveContainers: Bool

        var spacingAfter: CGFloat {
            isLast ? 0 : PipiSpacing.medium
        }
    }

    private static func buildBlocks(
        _ blocks: [ChatMarkdownBlock],
        traitCollection: UITraitCollection,
        includeInteractiveContainers: Bool
    ) -> NSAttributedString {
        let output = NSMutableAttributedString()
        var blockquoteGroupCounter = 0

        for (index, block) in blocks.enumerated() {
            let context = BlockContext(
                isFirst: index == 0,
                isLast: index == blocks.count - 1,
                traitCollection: traitCollection,
                includeInteractiveContainers: includeInteractiveContainers
            )
            let fragment = buildBlock(
                block,
                context: context,
                blockquoteGroupCounter: &blockquoteGroupCounter
            )
            guard fragment.length > 0 else { continue }
            if output.length > 0 {
                output.append(NSAttributedString(string: "\n"))
            }
            output.append(fragment)
        }
        return output
    }

    private static func buildBlock(
        _ block: ChatMarkdownBlock,
        context: BlockContext,
        blockquoteGroupCounter: inout Int
    ) -> NSAttributedString {
        switch block.kind {
        case let .heading(level, text, _):
            return buildHeading(level: level, inline: block.attributed ?? AttributedString(text), context: context)
        case let .paragraph(text, _):
            return buildParagraph(inline: block.attributed ?? AttributedString(text), context: context)
        case let .list(ordered, startIndex, items):
            return buildList(ordered: ordered, startIndex: startIndex, items: items, context: context)
        case let .blockquote(text, _):
            blockquoteGroupCounter += 1
            return buildBlockquote(
                inline: block.attributed ?? AttributedString(text),
                groupId: blockquoteGroupCounter,
                context: context
            )
        case .thematicBreak:
            return buildThematicBreak(context: context)
        case let .codeBlock(language, code, tokens):
            guard context.includeInteractiveContainers else { return NSAttributedString() }
            return buildReadableCodeBlock(
                language: language,
                code: code,
                tokens: tokens,
                spacingAfter: context.spacingAfter,
                traitCollection: context.traitCollection
            )
        case let .table(table):
            guard context.includeInteractiveContainers else { return NSAttributedString() }
            return buildReadableTable(
                table,
                spacingAfter: context.spacingAfter,
                traitCollection: context.traitCollection
            )
        }
    }

    private static func buildHeading(
        level: Int,
        inline: AttributedString,
        context: BlockContext
    ) -> NSAttributedString {
        let font = headingFont(for: level, traitCollection: context.traitCollection)
        let spacingBefore: CGFloat = context.isFirst ? 0 : (level <= 2 ? PipiSpacing.xSmall : 2)
        let paragraph = makeParagraphStyle(
            lineSpacing: 3,
            spacingBefore: spacingBefore,
            spacingAfter: context.spacingAfter
        )
        return convertInline(inline, baseFont: font, textColor: .label, paragraphStyle: paragraph)
    }

    private static func buildParagraph(
        inline: AttributedString,
        context: BlockContext
    ) -> NSAttributedString {
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: context.traitCollection)
        let paragraph = makeParagraphStyle(lineSpacing: 5, spacingAfter: context.spacingAfter)
        return convertInline(inline, baseFont: font, textColor: .label, paragraphStyle: paragraph)
    }

    private static func buildBlockquote(
        inline: AttributedString,
        groupId: Int,
        context: BlockContext
    ) -> NSAttributedString {
        let font = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: context.traitCollection)
        let paragraph = makeParagraphStyle(lineSpacing: 4, spacingAfter: context.spacingAfter)
        paragraph.firstLineHeadIndent = PipiSpacing.medium + 3
        paragraph.headIndent = PipiSpacing.medium + 3
        let result = convertInline(inline, baseFont: font, textColor: .secondaryLabel, paragraphStyle: paragraph)
        result.addAttribute(.pipiBlockquoteGroup, value: groupId, range: NSRange(location: 0, length: result.length))
        return result
    }

    private static func buildThematicBreak(context: BlockContext) -> NSAttributedString {
        let paragraph = makeParagraphStyle(lineSpacing: 0, spacingAfter: context.spacingAfter)
        paragraph.minimumLineHeight = 16
        paragraph.maximumLineHeight = 16
        let font = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: context.traitCollection)
        return NSAttributedString(
            string: "\u{200B}",
            attributes: [
                .font: font,
                .foregroundColor: UIColor.clear,
                .paragraphStyle: paragraph,
                .pipiThematicBreak: true,
            ]
        )
    }

    // MARK: - 嵌套列表构建

    private struct FlattenedListEntry {
        let item: PlanListItem
        let ordered: Bool
        let index: Int
        let nestingLevel: Int
    }

    private static func buildList(
        ordered: Bool,
        startIndex: Int,
        items: [PlanListItem],
        context: BlockContext
    ) -> NSAttributedString {
        var flattened: [FlattenedListEntry] = []
        flattenListItems(items, ordered: ordered, startIndex: startIndex, level: 0, into: &flattened)
        guard !flattened.isEmpty else { return NSAttributedString() }

        let output = NSMutableAttributedString()
        let bodyFont = UIFont.preferredFont(forTextStyle: .body, compatibleWith: context.traitCollection)
        let markerNumberFont = monospacedDigitFont(
            textStyle: .subheadline,
            traitCollection: context.traitCollection
        )
        let bulletFont = fontWithWeight(bodyFont, weight: .semibold)
        let checkboxFont = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: context.traitCollection)

        for (flatIndex, entry) in flattened.enumerated() {
            let isLastItem = flatIndex == flattened.count - 1
            let spacingAfter: CGFloat = isLastItem ? context.spacingAfter : PipiSpacing.small

            let baseIndent = CGFloat(entry.nestingLevel) * PipiSpacing.large
            let marker: NSAttributedString
            let markerWidth: CGFloat

            if let isChecked = entry.item.isChecked {
                marker = NSAttributedString(
                    string: isChecked ? "☑\t" : "☐\t",
                    attributes: [
                        .font: checkboxFont,
                        .foregroundColor: isChecked ? UIColor.systemGreen : UIColor.secondaryLabel,
                    ]
                )
                markerWidth = 22
            } else if entry.ordered {
                let label = "\(entry.index)."
                marker = NSAttributedString(
                    string: "\(label)\t",
                    attributes: [
                        .font: markerNumberFont,
                        .foregroundColor: UIColor.secondaryLabel,
                    ]
                )
                markerWidth = max(24, CGFloat(label.count) * 9 + 10)
            } else {
                marker = NSAttributedString(
                    string: "•\t",
                    attributes: [
                        .font: bulletFont,
                        .foregroundColor: UIColor.secondaryLabel,
                    ]
                )
                markerWidth = 18
            }

            let paragraph = makeParagraphStyle(lineSpacing: 4, spacingAfter: spacingAfter)
            paragraph.firstLineHeadIndent = baseIndent
            paragraph.headIndent = baseIndent + markerWidth
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: baseIndent + markerWidth)]

            let line = NSMutableAttributedString(attributedString: marker)
            line.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: line.length))

            let bodyText = convertInline(
                entry.item.attributed,
                baseFont: bodyFont,
                textColor: .label,
                paragraphStyle: paragraph
            )
            line.append(bodyText)

            if output.length > 0 {
                output.append(NSAttributedString(string: "\n"))
            }
            output.append(line)
        }
        return output
    }

    private static func flattenListItems(
        _ items: [PlanListItem],
        ordered: Bool,
        startIndex: Int,
        level: Int,
        into result: inout [FlattenedListEntry]
    ) {
        for (offset, item) in items.enumerated() {
            result.append(
                FlattenedListEntry(
                    item: item,
                    ordered: ordered,
                    index: startIndex + offset,
                    nestingLevel: level
                )
            )
            if !item.children.isEmpty {
                flattenListItems(item.children, ordered: false, startIndex: 1, level: level + 1, into: &result)
            }
        }
    }
}
