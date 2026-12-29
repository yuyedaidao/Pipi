import PipiRuntime
import PipiStorage
import SwiftUI
import UIKit

/// 单条对话消息渲染（用户右对齐极简气泡；助手左对齐交错时间线通栏排版 + 克制复制条）。
struct MessageRowView: View {
    let message: ChatMessageItem
    let wrapCodeLines: Bool
    let toolCardDefaultState: ToolCardDefaultState
    let hapticsEnabled: Bool

    @State private var didCopyAssistant = false
    @State private var copyFeedbackTrigger = 0

    var body: some View {
        switch message.role {
        case let .user(delivery):
            userBubble(delivery: delivery)
        case .assistant:
            assistantColumn
        case .systemError:
            errorCallout
        }
    }

    private func userBubble(delivery: ChatDeliveryMode) -> some View {
        VStack(alignment: .trailing, spacing: PipiSpacing.xSmall) {
            Text(message.text)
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
                    Text(HomeFormatters.shortTime(timestampMs: message.timestampMs))
                    if let label = delivery.badgeLabel {
                        Text("发送方式：\(label)")
                    }
                    Button("复制", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = message.text
                    }
                }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var assistantColumn: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            ForEach(message.renderEntries) { entry in
                renderAssistantEntry(entry)
                    .id(entry.id)
            }

            if !message.isStreaming, !message.copyableResponseText.isEmpty {
                assistantActionBar
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu {
            Text(HomeFormatters.shortTime(timestampMs: message.timestampMs))
            if !message.copyableResponseText.isEmpty {
                Button("复制回复", systemImage: "doc.on.doc") {
                    copyAssistantResponse()
                }
            }
        }
        .sensoryFeedback(.selection, trigger: copyFeedbackTrigger)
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
            ToolCallCard(
                tool: tool,
                defaultExpanded: toolCardDefaultState == .expanded,
                wrapCodeLines: wrapCodeLines,
                hapticsEnabled: hapticsEnabled
            )

        case let .toolGroup(_, tools):
            ToolGroupCard(
                tools: tools,
                defaultExpanded: toolCardDefaultState == .expanded,
                wrapCodeLines: wrapCodeLines,
                hapticsEnabled: hapticsEnabled
            )
        }
    }

    private var assistantActionBar: some View {
        HStack(spacing: PipiSpacing.medium) {
            Button(action: copyAssistantResponse) {
                Label(didCopyAssistant ? "已复制" : "复制", systemImage: didCopyAssistant ? "checkmark" : "doc.on.doc")
                    .font(PipiTypography.caption)
                    .foregroundStyle(didCopyAssistant ? PipiColor.semanticSuccess : PipiColor.textSecondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(didCopyAssistant ? "已复制回复" : "复制整段回复")
        }
        .padding(.top, 2)
    }

    private func copyAssistantResponse() {
        UIPasteboard.general.string = message.copyableResponseText
        didCopyAssistant = true
        if hapticsEnabled {
            copyFeedbackTrigger += 1
        }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopyAssistant = false
        }
    }

    private var errorCallout: some View {
        HStack(alignment: .top, spacing: PipiSpacing.small) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(PipiColor.semanticDanger)
            Text(message.text)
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
