import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI
import UIKit

/// 极简通栏消息列表（纯净语义底色，严禁使用玻璃材质，向上阅读不抢滚动条）。
struct MessageListView: View {
    let messages: [ChatMessageItem]
    let sessionState: SessionState
    let runningSendMode: RunningSendMode
    let hasMoreHistory: Bool
    let isLoadingHistory: Bool
    let historyError: String?
    let snapshotNotice: String?
    let hasSeqGap: Bool
    let wrapCodeLines: Bool
    let toolCardDefaultState: ToolCardDefaultState
    @Binding var isNearBottom: Bool
    let scrollToBottomSignal: Int
    let onLoadOlder: () -> Void

    @State private var isNearTop = false
    @State private var pendingAnchorMessageId: String?

    private static let bottomAnchorId = "pipi_chat_bottom_anchor"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: PipiSpacing.large) {
                    ChatHistoryHeaderView(
                        hasMoreHistory: hasMoreHistory,
                        isLoadingHistory: isLoadingHistory,
                        historyError: historyError,
                        onLoadOlder: triggerLoadOlder
                    )

                    if let snapshotNotice {
                        noticeStrip(text: snapshotNotice, icon: "arrow.triangle.2.circlepath", color: PipiColor.semanticPending)
                    }

                    if hasSeqGap {
                        noticeStrip(text: "正在按序号补齐断线期间的消息…", icon: "arrow.clockwise", color: PipiColor.accent)
                    }

                    if messages.isEmpty {
                        emptyConversationPrompt
                    } else {
                        ForEach(messages) { message in
                            MessageRowView(
                                message: message,
                                wrapCodeLines: wrapCodeLines,
                                toolCardDefaultState: toolCardDefaultState
                            )
                        }
                    }

                    if sessionState == .running || sessionState == .waitingReview || sessionState == .waitingUI {
                        streamingFooterIndicator
                    }

                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomAnchorId)
                }
                .padding(.horizontal, PipiSpacing.large)
                .padding(.top, PipiSpacing.large)
                .padding(.bottom, 128)
                .frame(maxWidth: PipiSpacing.maxReadableWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .onScrollGeometryChange(for: ScrollEdgeState.self) { geometry in
                let distanceFromBottom = geometry.contentSize.height
                    - geometry.contentOffset.y
                    - geometry.containerSize.height
                let nearBottom = distanceFromBottom < 80
                let scrollable = geometry.contentSize.height > geometry.containerSize.height + 120
                let nearTop = !nearBottom && scrollable && geometry.contentOffset.y < 80
                return ScrollEdgeState(nearBottom: nearBottom, nearTop: nearTop)
            } action: { _, edge in
                if isNearBottom != edge.nearBottom {
                    isNearBottom = edge.nearBottom
                }
                let enteredTop = !isNearTop && edge.nearTop
                isNearTop = edge.nearTop
                if enteredTop, hasMoreHistory, !isLoadingHistory, historyError == nil {
                    triggerLoadOlder()
                }
            }
            .onChange(of: messages.first?.id) { _, _ in
                guard let anchorId = pendingAnchorMessageId else { return }
                pendingAnchorMessageId = nil
                proxy.scrollTo(anchorId, anchor: .top)
            }
            .onChange(of: tailAutoScrollToken) { _, _ in
                guard isNearBottom else { return }
                proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
            }
            .onChange(of: scrollToBottomSignal) { _, _ in
                isNearBottom = true
                withAnimation(.easeOut(duration: 0.22)) {
                    proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                }
            }
        }
    }

    private struct ScrollEdgeState: Equatable {
        let nearBottom: Bool
        let nearTop: Bool
    }

    private func triggerLoadOlder() {
        guard hasMoreHistory || historyError != nil, !isLoadingHistory else { return }
        pendingAnchorMessageId = messages.first?.id
        onLoadOlder()
    }

    private var tailAutoScrollToken: String {
        guard let last = messages.last else { return "empty" }
        return "\(messages.count):\(last.id):\(last.text.count):\(last.thinking.count):\(last.tools.count)"
    }

    private var emptyConversationPrompt: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.small) {
            Text("会话已就绪")
                .font(PipiTypography.heading3)
                .foregroundStyle(PipiColor.textPrimary)
            Text("在下方输入框发送需求，Pi 将在宿主机工作目录中实时输出分析、工具调用与计划。")
                .font(PipiTypography.secondary)
                .foregroundStyle(PipiColor.textSecondary)
                .lineSpacing(4)
        }
        .padding(PipiSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
    }

    private var streamingFooterIndicator: some View {
        HStack(spacing: PipiSpacing.small) {
            ProgressView()
                .controlSize(.small)
            Text(footerStatusText)
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
        }
        .padding(.top, PipiSpacing.xSmall)
    }

    private var footerStatusText: String {
        switch sessionState {
        case .waitingReview:
            return "等待 Plannotator 计划审批，期间支持\(runningSendMode.displayName)…"
        case .waitingUI:
            return "等待回复阻塞确认弹窗…"
        default:
            return "Pi 正在执行，期间支持\(runningSendMode.displayName)…"
        }
    }

    private func noticeStrip(text: String, icon: String, color: Color) -> some View {
        HStack(spacing: PipiSpacing.small) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
            Text(text)
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
        }
        .padding(.horizontal, PipiSpacing.medium)
        .padding(.vertical, PipiSpacing.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
    }
}

/// 单条对话消息渲染（用户右对齐气泡；Agent 左对齐无气泡通栏排版）。
struct MessageRowView: View {
    let message: ChatMessageItem
    let wrapCodeLines: Bool
    let toolCardDefaultState: ToolCardDefaultState

    @State private var isThinkingExpanded = false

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
            if let badge = delivery.badgeLabel {
                let badgeColor = delivery == .followUp ? PipiColor.accent : PipiColor.semanticPending
                Text(badge)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badgeColor.opacity(0.14), in: Capsule())
            }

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

            Text(HomeFormatters.shortTime(timestampMs: message.timestampMs))
                .font(.caption2)
                .foregroundStyle(PipiColor.textSecondary)
                .padding(.horizontal, PipiSpacing.xSmall)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var assistantColumn: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            if !message.thinking.isEmpty {
                thinkingSection
            }

            if !message.tools.isEmpty {
                VStack(spacing: PipiSpacing.small) {
                    ForEach(message.tools) { tool in
                        ToolCallCard(
                            tool: tool,
                            defaultExpanded: toolCardDefaultState == .expanded
                        )
                    }
                }
            }

            if !message.segments.isEmpty {
                VStack(alignment: .leading, spacing: PipiSpacing.medium) {
                    ForEach(message.segments) { segment in
                        switch segment {
                        case let .prose(_, text):
                            Text(text)
                                .font(PipiTypography.body)
                                .foregroundStyle(PipiColor.textPrimary)
                                .lineSpacing(5)
                                .textSelection(.enabled)
                        case let .code(_, language, code):
                            CodeBlockView(
                                language: language,
                                code: code,
                                wrapLines: wrapCodeLines
                            )
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var thinkingSection: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.small) {
            Button {
                isThinkingExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.caption)
                        .foregroundStyle(PipiColor.accent)
                    Text(isThinkingExpanded ? "收起思考过程" : message.thinking)
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineLimit(1)
                    Image(systemName: isThinkingExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(PipiColor.textSecondary)
                }
                .padding(.horizontal, PipiSpacing.medium)
                .padding(.vertical, 6)
                .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.badge, style: .continuous))
            }
            .buttonStyle(.plain)

            if isThinkingExpanded {
                Text(message.thinking)
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .padding(PipiSpacing.medium)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
            }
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
    }
}

/// 可折叠工具调用微胶囊（`bgElevated` + 细描边，支持展开查看流式输出）。
struct ToolCallCard: View {
    let tool: ChatToolCall
    let defaultExpanded: Bool

    @State private var isExpanded = false
    @State private var hasUserToggled = false

    var body: some View {
        let expanded = hasUserToggled ? isExpanded : defaultExpanded

        VStack(alignment: .leading, spacing: 0) {
            Button {
                hasUserToggled = true
                isExpanded = !expanded
            } label: {
                HStack(spacing: PipiSpacing.small) {
                    statusIcon

                    Text(tool.name)
                        .font(PipiTypography.codeBlock.weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)

                    Text(tool.summary)
                        .font(PipiTypography.codeBlock)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer()

                    if let durationMs = tool.durationMs {
                        Text("\(durationMs)ms")
                            .font(.caption2.monospaced())
                            .foregroundStyle(PipiColor.textSecondary)
                    }

                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(PipiColor.textSecondary)
                }
                .padding(.horizontal, PipiSpacing.medium)
                .padding(.vertical, PipiSpacing.small + 1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Divider()
                let outputText = tool.displayOutput.isEmpty ? "（无输出内容）" : tool.displayOutput
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(outputText)
                        .font(PipiTypography.codeBlock)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .padding(PipiSpacing.medium)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(PipiColor.bgSurface)
            }
        }
        .background(PipiColor.bgElevated, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .clipShape(.rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch tool.status {
        case .running:
            ProgressView()
                .controlSize(.mini)
        case .succeeded:
            PipiStatusDot(color: PipiColor.semanticSuccess, size: 7)
        case .failed:
            PipiStatusDot(color: PipiColor.semanticDanger, size: 7)
        }
    }
}

/// 等宽代码块渲染视图（实时响应 Settings「代码块自动换行」偏好与一键复制）。
struct CodeBlockView: View {
    let language: String?
    let code: String
    let wrapLines: Bool

    @State private var didCopy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(headerLabel)
                    .font(.caption2.monospaced())
                    .foregroundStyle(PipiColor.textSecondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    didCopy = true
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
            }
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.vertical, 6)
            .overlay(alignment: .bottom) {
                Divider()
            }

            if wrapLines {
                Text(code)
                    .font(PipiTypography.codeBlock)
                    .foregroundStyle(PipiColor.textPrimary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .padding(PipiSpacing.medium)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(code)
                        .font(PipiTypography.codeBlock)
                        .foregroundStyle(PipiColor.textPrimary)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .padding(PipiSpacing.medium)
                }
            }
        }
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .clipShape(.rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
        )
    }

    private var headerLabel: String {
        let base = language ?? "code"
        return wrapLines ? "\(base) · 自动换行" : base
    }
}
