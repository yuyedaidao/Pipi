import Foundation
import PipiMarkdown
import UIKit

extension ChatProseAttributedBuilder {
    // MARK: - 纯 UIKit 交互 Cell 富文本构建（代码块 / 表格 / 思考 / 工具输出）

    static func buildCodeBlockText(
        code: String,
        tokens: [CodeToken],
        traitCollection: UITraitCollection
    ) -> NSAttributedString {
        let codeFont = scaledMonospacedFont(for: .footnote, weight: .regular, traitCollection: traitCollection)
        let paragraph = makeParagraphStyle(lineSpacing: 4, spacingAfter: 0)
        if tokens.isEmpty {
            return NSAttributedString(
                string: code,
                attributes: [
                    .font: codeFont,
                    .foregroundColor: UIColor.label,
                    .paragraphStyle: paragraph,
                ]
            )
        }
        let output = NSMutableAttributedString()
        for token in tokens {
            output.append(
                NSAttributedString(
                    string: token.text,
                    attributes: [
                        .font: codeFont,
                        .foregroundColor: tokenColor(for: token.kind),
                        .paragraphStyle: paragraph,
                    ]
                )
            )
        }
        return output
    }

    static func buildTableCellText(
        cell: MarkdownTableCell,
        isHeader: Bool,
        alignment: MarkdownTableAlignment,
        traitCollection: UITraitCollection
    ) -> NSAttributedString {
        let baseFont: UIFont
        if isHeader {
            let caption = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
            baseFont = fontWithWeight(caption, weight: .semibold)
        } else {
            baseFont = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
        }
        let paragraph = makeParagraphStyle(lineSpacing: isHeader ? 2 : 3, spacingAfter: 0)
        switch alignment {
        case .center:
            paragraph.alignment = .center
        case .right:
            paragraph.alignment = .right
        case .left, .none:
            paragraph.alignment = .left
        }
        return convertInline(
            cell.attributed,
            baseFont: baseFont,
            textColor: .label,
            paragraphStyle: paragraph
        )
    }

    static func buildThinkingText(
        _ text: String,
        traitCollection: UITraitCollection
    ) -> NSAttributedString {
        let font = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
        let paragraph = makeParagraphStyle(lineSpacing: 4, spacingAfter: 0)
        return NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: UIColor.secondaryLabel,
                .paragraphStyle: paragraph,
            ]
        )
    }

    static func buildToolOutputText(
        _ text: String,
        traitCollection: UITraitCollection
    ) -> NSAttributedString {
        let font = scaledMonospacedFont(for: .footnote, weight: .regular, traitCollection: traitCollection)
        let paragraph = makeParagraphStyle(lineSpacing: 3, spacingAfter: 0)
        return NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: UIColor.secondaryLabel,
                .paragraphStyle: paragraph,
            ]
        )
    }

    // MARK: - Sheet 全文模式：代码块与表格可读文本

    static func buildReadableCodeBlock(
        language: String?,
        code: String,
        tokens: [CodeToken],
        spacingAfter: CGFloat,
        traitCollection: UITraitCollection
    ) -> NSAttributedString {
        let output = NSMutableAttributedString()
        if let language, !language.isEmpty {
            let headerFont = scaledMonospacedFont(for: .caption2, weight: .medium, traitCollection: traitCollection)
            let headerParagraph = makeParagraphStyle(lineSpacing: 2, spacingAfter: 4)
            output.append(
                NSAttributedString(
                    string: "\(language)\n",
                    attributes: [
                        .font: headerFont,
                        .foregroundColor: UIColor.secondaryLabel,
                        .paragraphStyle: headerParagraph,
                    ]
                )
            )
        }

        let codeFont = scaledMonospacedFont(for: .footnote, weight: .regular, traitCollection: traitCollection)
        let codeParagraph = makeParagraphStyle(lineSpacing: 4, spacingAfter: spacingAfter)
        codeParagraph.firstLineHeadIndent = PipiSpacing.small
        codeParagraph.headIndent = PipiSpacing.small

        if tokens.isEmpty {
            output.append(
                NSAttributedString(
                    string: code,
                    attributes: [
                        .font: codeFont,
                        .foregroundColor: UIColor.label,
                        .backgroundColor: UIColor.secondarySystemBackground,
                        .paragraphStyle: codeParagraph,
                    ]
                )
            )
        } else {
            for token in tokens {
                output.append(
                    NSAttributedString(
                        string: token.text,
                        attributes: [
                            .font: codeFont,
                            .foregroundColor: tokenColor(for: token.kind),
                            .backgroundColor: UIColor.secondarySystemBackground,
                            .paragraphStyle: codeParagraph,
                        ]
                    )
                )
            }
        }
        return output
    }

    static func buildReadableTable(
        _ table: MarkdownTable,
        spacingAfter: CGFloat,
        traitCollection: UITraitCollection
    ) -> NSAttributedString {
        let output = NSMutableAttributedString()
        let headerFont = fontWithWeight(
            UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection),
            weight: .semibold
        )
        let rowFont = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)

        if !table.headers.isEmpty {
            let headerLine = table.headers.map(\.text).joined(separator: " | ")
            let paragraph = makeParagraphStyle(lineSpacing: 3, spacingAfter: table.rows.isEmpty ? spacingAfter : 6)
            output.append(
                NSAttributedString(
                    string: headerLine,
                    attributes: [
                        .font: headerFont,
                        .foregroundColor: UIColor.label,
                        .paragraphStyle: paragraph,
                    ]
                )
            )
        }

        for (index, row) in table.rows.enumerated() {
            let isLastRow = index == table.rows.count - 1
            let rowLine = row.map(\.text).joined(separator: " | ")
            let paragraph = makeParagraphStyle(lineSpacing: 3, spacingAfter: isLastRow ? spacingAfter : 6)
            if output.length > 0 {
                output.append(NSAttributedString(string: "\n"))
            }
            output.append(
                NSAttributedString(
                    string: rowLine,
                    attributes: [
                        .font: rowFont,
                        .foregroundColor: UIColor.label,
                        .paragraphStyle: paragraph,
                    ]
                )
            )
        }
        return output
    }

    // MARK: - 行内 AttributedString Run 转换

    static func convertInline(
        _ source: AttributedString,
        baseFont: UIFont,
        textColor: UIColor,
        paragraphStyle: NSParagraphStyle
    ) -> NSMutableAttributedString {
        let output = NSMutableAttributedString()
        for run in source.runs {
            let substring = String(source[run.range].characters)
            guard !substring.isEmpty else { continue }

            let intent = run.inlinePresentationIntent ?? []
            var attributes: [NSAttributedString.Key: Any] = [
                .paragraphStyle: paragraphStyle,
                .foregroundColor: textColor,
            ]

            if intent.contains(.code) {
                let codeSize = max(11, baseFont.pointSize * 0.92)
                attributes[.font] = UIFont.monospacedSystemFont(ofSize: codeSize, weight: .regular)
                attributes[.backgroundColor] = UIColor.secondarySystemBackground
            } else {
                attributes[.font] = resolvedInlineFont(baseFont: baseFont, intent: intent)
            }

            if intent.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }

            if let url = run.link {
                attributes[.link] = url
                attributes[.foregroundColor] = UIColor.tintColor
            }

            output.append(NSAttributedString(string: substring, attributes: attributes))
        }
        return output
    }

    // MARK: - 字体与段落样式辅助

    static func headingFont(for level: Int, traitCollection: UITraitCollection) -> UIFont {
        switch level {
        case 1:
            let base = UIFont.preferredFont(forTextStyle: .title2, compatibleWith: traitCollection)
            return fontWithTraits(base, traits: .traitBold)
        case 2:
            let base = UIFont.preferredFont(forTextStyle: .title3, compatibleWith: traitCollection)
            return fontWithWeight(base, weight: .semibold)
        default:
            return UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traitCollection)
        }
    }

    static func fontWithWeight(_ font: UIFont, weight: UIFont.Weight) -> UIFont {
        let descriptor = font.fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: weight],
        ])
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }

    static func monospacedDigitFont(
        textStyle: UIFont.TextStyle,
        traitCollection: UITraitCollection
    ) -> UIFont {
        let base = UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: traitCollection)
        return UIFont.monospacedDigitSystemFont(ofSize: base.pointSize, weight: .regular)
    }

    static func scaledMonospacedFont(
        for textStyle: UIFont.TextStyle,
        weight: UIFont.Weight,
        traitCollection: UITraitCollection
    ) -> UIFont {
        let metrics = UIFontMetrics(forTextStyle: textStyle)
        let basePointSize = UIFontDescriptor.preferredFontDescriptor(
            withTextStyle: textStyle,
            compatibleWith: traitCollection
        ).pointSize
        let raw = UIFont.monospacedSystemFont(ofSize: basePointSize, weight: weight)
        return metrics.scaledFont(for: raw, compatibleWith: traitCollection)
    }

    static func makeParagraphStyle(
        lineSpacing: CGFloat,
        spacingBefore: CGFloat = 0,
        spacingAfter: CGFloat
    ) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.paragraphSpacingBefore = spacingBefore
        style.paragraphSpacing = spacingAfter
        style.lineBreakMode = .byWordWrapping
        return style
    }

    private static func resolvedInlineFont(
        baseFont: UIFont,
        intent: InlinePresentationIntent
    ) -> UIFont {
        var traits = baseFont.fontDescriptor.symbolicTraits
        if intent.contains(.stronglyEmphasized) {
            traits.insert(.traitBold)
        }
        if intent.contains(.emphasized) {
            traits.insert(.traitItalic)
        }
        guard traits != baseFont.fontDescriptor.symbolicTraits,
              let descriptor = baseFont.fontDescriptor.withSymbolicTraits(traits)
        else {
            return baseFont
        }
        return UIFont(descriptor: descriptor, size: baseFont.pointSize)
    }

    private static func fontWithTraits(_ font: UIFont, traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        var combined = font.fontDescriptor.symbolicTraits
        combined.insert(traits)
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(combined) else {
            return font
        }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }

    private static func tokenColor(for kind: CodeTokenKind) -> UIColor {
        switch kind {
        case .plain: return .label
        case .keyword: return .systemPurple
        case .string: return .systemPink
        case .comment: return .secondaryLabel
        case .number: return .systemBlue
        case .type: return .systemTeal
        case .attribute: return .systemOrange
        }
    }
}
