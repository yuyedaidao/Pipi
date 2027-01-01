import PipiMarkdown
import SwiftUI
import UIKit

/// 对话正文完整 GFM Markdown 渲染器（消费 `PipiRuntime` 预解析的不可变 `[ChatMarkdownBlock]`）。
struct ChatMarkdownView: View {
    let blocks: [ChatMarkdownBlock]
    let fallbackRawText: String
    let wrapCodeLines: Bool
    let hapticsEnabled: Bool

    var body: some View {
        if blocks.isEmpty {
            ChatMarkdownInlineFallbackView(rawText: fallbackRawText)
        } else {
            VStack(alignment: .leading, spacing: PipiSpacing.medium) {
                ForEach(blocks) { block in
                    ChatMarkdownBlockView(
                        block: block,
                        wrapCodeLines: wrapCodeLines,
                        hapticsEnabled: hapticsEnabled
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// 单块 GFM Markdown 降级纯行内文本视图（供无分块缓存时复用）。
struct ChatMarkdownInlineFallbackView: View {
    let rawText: String

    var body: some View {
        if !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            inlineMarkdownText(rawText)
                .font(PipiTypography.body)
                .foregroundStyle(PipiColor.textPrimary)
                .lineSpacing(5)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Color.clear.frame(height: 1)
        }
    }
}

/// 单块预解析 GFM Markdown 原子渲染视图（直接作为 `UICollectionView` 块级复用 Cell 内容）。
struct ChatMarkdownBlockView: View {
    let block: ChatMarkdownBlock
    let wrapCodeLines: Bool
    let hapticsEnabled: Bool

    var body: some View {
        switch block.kind {
        case let .heading(level, text, _):
            Text(block.attributed ?? AttributedString(text))
                .font(headingFont(for: level))
                .foregroundStyle(PipiColor.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, level <= 2 ? PipiSpacing.xSmall : 2)

        case let .paragraph(text, _):
            Text(block.attributed ?? AttributedString(text))
                .font(PipiTypography.body)
                .foregroundStyle(PipiColor.textPrimary)
                .lineSpacing(5)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

        case let .list(ordered, startIndex, items):
            VStack(alignment: .leading, spacing: PipiSpacing.small) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    ChatMarkdownListItemView(item: item, ordered: ordered, index: startIndex + index)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case let .codeBlock(language, code, tokens):
            CodeBlockView(
                language: language,
                code: code,
                tokens: tokens,
                wrapLines: wrapCodeLines,
                hapticsEnabled: hapticsEnabled
            )

        case let .blockquote(text, _):
            Text(block.attributed ?? AttributedString(text))
                .font(PipiTypography.secondary)
                .foregroundStyle(PipiColor.textSecondary)
                .lineSpacing(4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, PipiSpacing.medium + 3)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(PipiColor.borderSubtle)
                        .frame(width: 3)
                }

        case let .table(table):
            MarkdownTableView(table: table)

        case .thematicBreak:
            Divider()
                .padding(.vertical, PipiSpacing.xSmall)
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: return PipiTypography.heading1
        case 2: return PipiTypography.heading2
        default: return PipiTypography.heading3
        }
    }
}

/// 有序 / 无序 / 任务复选框嵌套列表渲染。
private struct ChatMarkdownListItemView: View {
    let item: PlanListItem
    let ordered: Bool
    let index: Int

    var body: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.xSmall) {
            HStack(alignment: .firstTextBaseline, spacing: PipiSpacing.small) {
                bulletMarker
                Text(item.attributed)
                    .font(PipiTypography.body)
                    .foregroundStyle(PipiColor.textPrimary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !item.children.isEmpty {
                VStack(alignment: .leading, spacing: PipiSpacing.xSmall) {
                    ForEach(Array(item.children.enumerated()), id: \.element.id) { subIndex, child in
                        ChatMarkdownListItemView(item: child, ordered: false, index: subIndex + 1)
                    }
                }
                .padding(.leading, PipiSpacing.large)
            }
        }
    }

    @ViewBuilder
    private var bulletMarker: some View {
        if let isChecked = item.isChecked {
            Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                .font(.caption)
                .foregroundStyle(isChecked ? PipiColor.semanticSuccess : PipiColor.textSecondary)
        } else if ordered {
            Text("\(index).")
                .font(PipiTypography.secondary.monospacedDigit())
                .foregroundStyle(PipiColor.textSecondary)
        } else {
            Text("•")
                .font(PipiTypography.body.weight(.semibold))
                .foregroundStyle(PipiColor.textSecondary)
        }
    }
}

/// 原生横向可滑 GFM 表格视图（系统动态语义色 + 细描边）。
private struct MarkdownTableView: View {
    let table: MarkdownTable

    var body: some View {
        let colCount = table.columnCount
        if colCount > 0 {
            ScrollView(.horizontal, showsIndicators: true) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    if !table.headers.isEmpty {
                        GridRow {
                            ForEach(0 ..< colCount, id: \.self) { col in
                                let cell = col < table.headers.count
                                    ? table.headers[col]
                                    : MarkdownTableCell(text: "", markdown: "")
                                tableCell(cell: cell, column: col, isHeader: true)
                            }
                        }
                        .background(PipiColor.bgSurface)

                        Divider()
                    }

                    ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIdx, row in
                        GridRow {
                            ForEach(0 ..< colCount, id: \.self) { col in
                                let cell = col < row.count
                                    ? row[col]
                                    : MarkdownTableCell(text: "", markdown: "")
                                tableCell(cell: cell, column: col, isHeader: false)
                            }
                        }
                        if rowIdx < table.rows.count - 1 {
                            Divider()
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(PipiColor.bgCanvas, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
            .clipShape(.rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                    .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
            )
        } else {
            Color.clear.frame(height: 1)
        }
    }

    private func tableCell(cell: MarkdownTableCell, column: Int, isHeader: Bool) -> some View {
        let alignment = alignmentForColumn(column)
        return Text(cell.attributed)
            .font(isHeader ? PipiTypography.caption.weight(.semibold) : PipiTypography.secondary)
            .foregroundStyle(PipiColor.textPrimary)
            .multilineTextAlignment(textAlignmentForColumn(column))
            .textSelection(.enabled)
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.vertical, PipiSpacing.small)
            .frame(minWidth: 72, maxWidth: 260, alignment: alignment)
    }

    private func alignmentForColumn(_ col: Int) -> Alignment {
        guard col < table.alignments.count else { return .leading }
        switch table.alignments[col] {
        case .center: return .center
        case .right: return .trailing
        case .left, .none: return .leading
        }
    }

    private func textAlignmentForColumn(_ col: Int) -> TextAlignment {
        guard col < table.alignments.count else { return .leading }
        switch table.alignments[col] {
        case .center: return .center
        case .right: return .trailing
        case .left, .none: return .leading
        }
    }
}

/// 等宽代码块渲染视图（零依赖语义语法高亮 + 响应 Settings「代码块自动换行」偏好 + 一键复制）。
/// 复制按钮状态独立下沉至 `CodeBlockCopyButton`，确保代码块主体 100% 无 `@State`、点击复制零重算高亮。
struct CodeBlockView: View {
    let language: String?
    let code: String
    let tokens: [CodeToken]
    let wrapLines: Bool
    let hapticsEnabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(headerLabel)
                    .font(.caption2.monospaced())
                    .foregroundStyle(PipiColor.textSecondary)
                Spacer()
                CodeBlockCopyButton(code: code, hapticsEnabled: hapticsEnabled)
            }
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.vertical, 6)
            .overlay(alignment: .bottom) {
                Divider()
            }

            if wrapLines {
                highlightedCodeText
                    .font(PipiTypography.codeBlock)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .padding(PipiSpacing.medium)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    highlightedCodeText
                        .font(PipiTypography.codeBlock)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .padding(PipiSpacing.medium)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .clipShape(.rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
        )
    }

    private var highlightedCodeText: Text {
        guard !tokens.isEmpty else {
            return Text(code).foregroundStyle(PipiColor.textPrimary)
        }
        return Text(Self.buildAttributed(tokens: tokens))
    }

    private static func buildAttributed(tokens: [CodeToken]) -> AttributedString {
        var attributed = AttributedString()
        for token in tokens {
            var segment = AttributedString(token.text)
            segment.foregroundColor = color(for: token.kind)
            attributed.append(segment)
        }
        return attributed
    }

    private static func color(for kind: CodeTokenKind) -> Color {
        switch kind {
        case .plain: return PipiColor.textPrimary
        case .keyword: return PipiColor.syntaxKeyword
        case .string: return PipiColor.syntaxString
        case .comment: return PipiColor.syntaxComment
        case .number: return PipiColor.syntaxNumber
        case .type: return PipiColor.syntaxType
        case .attribute: return PipiColor.syntaxAttribute
        }
    }

    private var headerLabel: String {
        let base = language ?? "code"
        return wrapLines ? "\(base) · 自动换行" : base
    }
}

private struct CodeBlockCopyButton: View {
    let code: String
    let hapticsEnabled: Bool

    @State private var didCopy = false
    @State private var copyFeedbackTrigger = 0

    var body: some View {
        Button {
            UIPasteboard.general.string = code
            didCopy = true
            if hapticsEnabled {
                copyFeedbackTrigger += 1
            }
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                didCopy = false
            }
        } label: {
            Label(didCopy ? "已复制" : "复制", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                .font(.caption2.weight(.medium))
                .foregroundStyle(didCopy ? PipiColor.semanticSuccess : PipiColor.textSecondary)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: copyFeedbackTrigger)
    }
}

private func inlineMarkdownText(_ source: String) -> Text {
    if let attributed = try? AttributedString(
        markdown: source,
        options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    ) {
        return Text(attributed)
    }
    return Text(source)
}
