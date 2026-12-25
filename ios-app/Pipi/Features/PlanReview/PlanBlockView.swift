import PipiMarkdown
import PipiProtocol
import SwiftUI
import UIKit

/// 单个 Plan Markdown 内容块渲染视图（支持轻点批注、3pt 琥珀竖条与内联批注气泡）。
struct PlanBlockView: View {
    let block: PlanBlock
    let comment: String?
    let existingAnnotations: [ReviewAnnotation]
    let wrapCodeLines: Bool
    let hapticsEnabled: Bool
    let onTapComment: () -> Void
    let onDeleteComment: () -> Void

    @State private var copiedTrigger = 0

    var body: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.small) {
            blockBody

            if let comment, !comment.isEmpty {
                inlineCommentBubble(comment)
            }

            ForEach(existingAnnotations) { annotation in
                existingAnnotationCard(annotation)
            }
        }
        .sensoryFeedback(.selection, trigger: copiedTrigger)
    }

    @ViewBuilder
    private var blockBody: some View {
        switch block.kind {
        case let .heading(level, _, markdown):
            commentableContainer(showHint: false) {
                markdownText(markdown)
                    .font(headingFont(for: level))
                    .foregroundStyle(PipiColor.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, level == 1 ? PipiSpacing.xSmall : PipiSpacing.small)
            }

        case let .paragraph(_, markdown):
            commentableContainer(showHint: comment == nil) {
                markdownText(markdown)
                    .font(PipiTypography.body)
                    .foregroundStyle(PipiColor.textPrimary)
                    .lineSpacing(5)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

        case let .list(ordered, startIndex, items):
            commentableContainer(showHint: comment == nil) {
                VStack(alignment: .leading, spacing: PipiSpacing.small) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        PlanListItemView(item: item, ordered: ordered, index: startIndex + index)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

        case let .codeBlock(language, code):
            codeBlockCard(language: language, code: code)

        case let .blockquote(_, markdown):
            commentableContainer(showHint: false) {
                HStack(alignment: .top, spacing: PipiSpacing.medium) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(PipiColor.borderSubtle)
                        .frame(width: 3)
                    markdownText(markdown)
                        .font(PipiTypography.secondary)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

        case .thematicBreak:
            Divider()
                .padding(.vertical, PipiSpacing.xSmall)

        case .question:
            EmptyView()
        }
    }

    @ViewBuilder
    private func commentableContainer<Content: View>(
        showHint: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let hasComment = comment != nil && !(comment?.isEmpty ?? true)
        Button(action: onTapComment) {
            VStack(alignment: .leading, spacing: PipiSpacing.xSmall) {
                content()

                if showHint {
                    Label("轻点此段添加批注", systemImage: "text.bubble")
                        .font(.caption2)
                        .foregroundStyle(PipiColor.textSecondary.opacity(0.7))
                        .padding(.top, 2)
                }
            }
            .padding(.vertical, PipiSpacing.small)
            .padding(.leading, hasComment ? PipiSpacing.medium : PipiSpacing.xSmall)
            .padding(.trailing, hasComment ? PipiSpacing.medium : PipiSpacing.xSmall)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                hasComment ? PipiColor.semanticPending.opacity(0.11) : Color.clear,
                in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous)
            )
            .overlay(alignment: .leading) {
                if hasComment {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(PipiColor.semanticPending)
                        .frame(width: 3)
                        .padding(.vertical, 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func inlineCommentBubble(_ text: String) -> some View {
        HStack(alignment: .top, spacing: PipiSpacing.small) {
            VStack(alignment: .leading, spacing: 3) {
                Label("我的批注", systemImage: "text.bubble.fill")
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.semanticPending)
                Text(text)
                    .font(PipiTypography.secondary)
                    .foregroundStyle(PipiColor.textPrimary)
                    .lineSpacing(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: PipiSpacing.medium) {
                Button("编辑", action: onTapComment)
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.accent)
                Button("删", role: .destructive, action: onDeleteComment)
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.semanticDanger)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, PipiSpacing.medium)
        .padding(.vertical, PipiSpacing.small + 2)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                .strokeBorder(PipiColor.semanticPending.opacity(0.32), lineWidth: 1)
        )
        .padding(.leading, PipiSpacing.medium)
    }

    private func existingAnnotationCard(_ annotation: ReviewAnnotation) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label("已有批注", systemImage: "quote.bubble")
                .font(PipiTypography.caption.weight(.semibold))
                .foregroundStyle(PipiColor.textSecondary)
            Text(annotation.comment)
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textPrimary)
        }
        .padding(.horizontal, PipiSpacing.medium)
        .padding(.vertical, PipiSpacing.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
        )
        .padding(.leading, PipiSpacing.medium)
    }

    private func codeBlockCard(language: String?, code: String) -> some View {
        let hasComment = comment != nil && !(comment?.isEmpty ?? true)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: PipiSpacing.small) {
                Text("\(language ?? "code") · \(wrapCodeLines ? "自动换行" : "横滑")")
                    .font(.caption.monospaced())
                    .foregroundStyle(PipiColor.textSecondary)
                Spacer()
                Button {
                    onTapComment()
                } label: {
                    Label("批注", systemImage: "text.bubble")
                        .font(PipiTypography.caption)
                        .foregroundStyle(hasComment ? PipiColor.semanticPending : PipiColor.textSecondary)
                }
                .buttonStyle(.plain)

                Button {
                    UIPasteboard.general.string = code
                    if hapticsEnabled {
                        copiedTrigger += 1
                    }
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.vertical, PipiSpacing.small)
            .overlay(alignment: .bottom) {
                Divider()
            }

            if wrapCodeLines {
                Text(code)
                    .font(PipiTypography.codeBlock)
                    .foregroundStyle(PipiColor.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(PipiSpacing.medium)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(code)
                        .font(PipiTypography.codeBlock)
                        .foregroundStyle(PipiColor.textPrimary)
                        .textSelection(.enabled)
                        .padding(PipiSpacing.medium)
                }
            }
        }
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                .strokeBorder(
                    hasComment ? PipiColor.semanticPending.opacity(0.6) : PipiColor.borderSubtle,
                    lineWidth: hasComment ? 1.2 : 0.5
                )
        )
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: return PipiTypography.heading1
        case 2: return PipiTypography.heading2
        default: return PipiTypography.heading3
        }
    }

    private func markdownText(_ source: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: source,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(source)
    }
}

private struct PlanListItemView: View {
    let item: PlanListItem
    let ordered: Bool
    let index: Int

    var body: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.xSmall) {
            HStack(alignment: .firstTextBaseline, spacing: PipiSpacing.small) {
                bulletMarker
                renderedMarkdown(item.markdown.isEmpty ? item.text : item.markdown)
                    .font(PipiTypography.body)
                    .foregroundStyle(PipiColor.textPrimary)
                    .lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !item.children.isEmpty {
                VStack(alignment: .leading, spacing: PipiSpacing.xSmall) {
                    ForEach(Array(item.children.enumerated()), id: \.element.id) { subIndex, child in
                        PlanListItemView(item: child, ordered: false, index: subIndex + 1)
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

    private func renderedMarkdown(_ source: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: source,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(source)
    }
}
