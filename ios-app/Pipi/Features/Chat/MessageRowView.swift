import PipiRuntime
import PipiStorage
import SwiftUI
import UIKit

/// 用户消息右对齐极简气泡 Cell（支持文本选择与长按查看时间/发送方式/复制）。
struct ChatUserBubbleCellView: View {
    let text: String
    let delivery: ChatDeliveryMode
    let timestampMs: Int64

    var body: some View {
        VStack(alignment: .trailing, spacing: PipiSpacing.xSmall) {
            Text(text)
                .font(PipiTypography.body)
                .foregroundStyle(PipiColor.textPrimary)
                .lineSpacing(4)
                .textSelection(.enabled)
                .padding(.horizontal, PipiSpacing.large)
                .padding(.vertical, PipiSpacing.medium)
                .background(
                    PipiColor.bgSurface,
                    in: .rect(
                        topLeadingRadius: 20,
                        bottomLeadingRadius: 20,
                        bottomTrailingRadius: 6,
                        topTrailingRadius: 20,
                        style: .continuous
                    )
                )
                .frame(maxWidth: 320, alignment: .trailing)
                .contextMenu {
                    Text(HomeFormatters.shortTime(timestampMs: timestampMs))
                    if let label = delivery.badgeLabel {
                        Text("发送方式：\(label)")
                    }
                    Button("复制", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = text
                    }
                }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// 系统错误告警条 Cell。
struct ChatSystemErrorCellView: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: PipiSpacing.small) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(PipiColor.semanticDanger)
            Text(text)
                .font(PipiTypography.secondary)
                .foregroundStyle(PipiColor.semanticDanger)
                .textSelection(.enabled)
        }
        .padding(PipiSpacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            PipiColor.semanticDanger.opacity(0.11),
            in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                .strokeBorder(PipiColor.semanticDanger.opacity(0.28), lineWidth: 0.5)
        )
    }
}

/// 已完成助手回复底部的克制操作条 Cell（复制全文 + 进入单 `UITextView` 全文选择）。
struct AssistantCopyActionBar: View {
    let textToCopy: String
    let hapticsEnabled: Bool
    var onSelectText: (() -> Void)?

    @State private var didCopy = false
    @State private var copyFeedbackTrigger = 0

    var body: some View {
        HStack(spacing: PipiSpacing.large) {
            Button(action: copyResponse) {
                Label(didCopy ? "已复制" : "复制", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                    .font(PipiTypography.caption)
                    .foregroundStyle(didCopy ? PipiColor.semanticSuccess : PipiColor.textSecondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(didCopy ? "已复制回复" : "复制整段回复")

            if let onSelectText {
                Button(action: onSelectText) {
                    Label("选择文本", systemImage: "text.cursor")
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("选择回复中的任意文本")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 2)
        .sensoryFeedback(.selection, trigger: copyFeedbackTrigger)
    }

    private func copyResponse() {
        UIPasteboard.general.string = textToCopy
        didCopy = true
        if hapticsEnabled {
            copyFeedbackTrigger += 1
        }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopy = false
        }
    }
}

/// 助手块统一长按上下文菜单（按需查询最新时间与整段可复制正文，不污染静态 Cell 的 Equatable 标识）。
struct ChatAssistantContextMenuModifier: ViewModifier {
    let messageId: String
    let resolveMeta: (String) -> ChatTranscriptAssistantMeta?
    var onSelectText: ((String) -> Void)?

    func body(content: Content) -> some View {
        content.contextMenu {
            if let meta = resolveMeta(messageId) {
                Text(HomeFormatters.shortTime(timestampMs: meta.timestampMs))
                if !meta.copyableResponseText.isEmpty {
                    Button("复制回复", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = meta.copyableResponseText
                    }
                    if let onSelectText {
                        Button("选择全文", systemImage: "text.cursor") {
                            onSelectText(messageId)
                        }
                    }
                }
            }
        }
    }
}

extension View {
    func chatAssistantContextMenu(
        messageId: String,
        resolveMeta: @escaping (String) -> ChatTranscriptAssistantMeta?,
        onSelectText: ((String) -> Void)? = nil
    ) -> some View {
        modifier(
            ChatAssistantContextMenuModifier(
                messageId: messageId,
                resolveMeta: resolveMeta,
                onSelectText: onSelectText
            )
        )
    }
}

/// 单条完整对话消息组合视图（保留用于独立组件预览与组合复用）。
struct MessageRowView: View, Equatable {
    let message: ChatMessageItem
    let wrapCodeLines: Bool
    let toolCardDefaultState: ToolCardDefaultState
    let hapticsEnabled: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.message.id == rhs.message.id,
              lhs.wrapCodeLines == rhs.wrapCodeLines,
              lhs.toolCardDefaultState == rhs.toolCardDefaultState,
              lhs.hapticsEnabled == rhs.hapticsEnabled,
              lhs.message.isStreaming == rhs.message.isStreaming
        else {
            return false
        }
        if !lhs.message.isStreaming {
            return lhs.message.blocks.count == rhs.message.blocks.count
                && lhs.message.text.count == rhs.message.text.count
                && lhs.message.thinking.count == rhs.message.thinking.count
                && lhs.message.tools == rhs.message.tools
        }
        return lhs.message == rhs.message
    }

    var body: some View {
        switch message.role {
        case let .user(delivery):
            ChatUserBubbleCellView(
                text: message.text,
                delivery: delivery,
                timestampMs: message.timestampMs
            )
        case .assistant:
            assistantColumn
        case .systemError:
            ChatSystemErrorCellView(text: message.text)
        }
    }

    private var assistantColumn: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            ForEach(message.renderEntries) { entry in
                renderAssistantEntry(entry)
                    .id(entry.id)
            }

            if !message.isStreaming, !message.copyableResponseText.isEmpty {
                AssistantCopyActionBar(
                    textToCopy: message.copyableResponseText,
                    hapticsEnabled: hapticsEnabled
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .chatAssistantContextMenu(messageId: message.id) { _ in
            ChatTranscriptAssistantMeta(
                messageId: message.id,
                timestampMs: message.timestampMs,
                copyableResponseText: message.copyableResponseText
            )
        }
    }

    @ViewBuilder
    private func renderAssistantEntry(_ entry: ChatRenderEntry) -> some View {
        switch entry {
        case let .thinking(_, text, isStreaming):
            ThinkingBlockView(text: text, isStreaming: isStreaming)

        case let .markdown(_, rawText, blocks):
            ChatMarkdownView(
                blocks: blocks,
                fallbackRawText: rawText,
                wrapCodeLines: wrapCodeLines,
                hapticsEnabled: hapticsEnabled
            )

        case let .singleTool(tool):
            ToolRunCardView(
                tools: [tool],
                defaultExpanded: toolCardDefaultState == .expanded,
                wrapCodeLines: wrapCodeLines,
                hapticsEnabled: hapticsEnabled
            )

        case let .toolGroup(_, tools):
            ToolRunCardView(
                tools: tools,
                defaultExpanded: toolCardDefaultState == .expanded,
                wrapCodeLines: wrapCodeLines,
                hapticsEnabled: hapticsEnabled
            )
        }
    }
}
