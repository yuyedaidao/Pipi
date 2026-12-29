import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 极简通栏消息列表（纯净语义底色，严禁使用玻璃材质，向上阅读不抢滚动条，支持跨页精确锚点保位）。
struct MessageListView: View {
    let messages: [ChatMessageItem]
    let sessionState: SessionState
    let isInitialSyncing: Bool
    let prependGeneration: UInt64
    let hasMoreHistory: Bool
    let isLoadingHistory: Bool
    let historyError: String?
    let snapshotNotice: String?
    let hasSeqGap: Bool
    let wrapCodeLines: Bool
    let toolCardDefaultState: ToolCardDefaultState
    let hapticsEnabled: Bool
    @Binding var isNearBottom: Bool
    let scrollToBottomSignal: Int
    let onLoadOlder: () -> Void

    @State private var isNearTop = false
    @State private var pendingAnchorId: String?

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
                        noticeStrip(text: "正在同步消息…", icon: "arrow.clockwise", color: PipiColor.accent)
                    }

                    if messages.isEmpty {
                        emptyOrSyncingPlaceholder
                    } else {
                        ForEach(messages) { message in
                            MessageRowView(
                                message: message,
                                wrapCodeLines: wrapCodeLines,
                                toolCardDefaultState: toolCardDefaultState,
                                hapticsEnabled: hapticsEnabled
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
                .padding(.bottom, PipiSpacing.small)
                .frame(maxWidth: PipiSpacing.maxReadableWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .onScrollGeometryChange(for: ScrollEdgeState.self) { geometry in
                let distanceFromBottom = geometry.contentSize.height
                    - geometry.contentOffset.y
                    - geometry.containerSize.height + geometry.contentInsets.bottom
                let nearBottom = distanceFromBottom < 80
                let scrollable = geometry.contentSize.height + geometry.contentInsets.bottom > geometry.containerSize.height + 120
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
            .onChange(of: prependGeneration) { _, _ in
                guard let anchorId = pendingAnchorId else { return }
                pendingAnchorId = nil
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
        pendingAnchorId = messages.first?.firstAnchorId
        onLoadOlder()
    }

    private var tailAutoScrollToken: String {
        guard let last = messages.last else { return "empty" }
        let toolOutputs = last.tools.reduce(0) { $0 + $1.output.count }
        return "\(messages.count):\(last.id):\(last.blocks.count):\(last.text.count):\(last.thinking.count):\(last.tools.count):\(toolOutputs)"
    }

    @ViewBuilder
    private var emptyOrSyncingPlaceholder: some View {
        if isInitialSyncing {
            VStack(spacing: PipiSpacing.medium) {
                ProgressView()
                    .controlSize(.regular)
                Text("正在同步会话…")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, PipiSpacing.xLarge * 3)
        } else {
            ContentUnavailableView(
                "会话已就绪",
                systemImage: "bubble.left.and.text.bubble.right",
                description: Text("在下方输入指令开始对话")
            )
            .padding(.vertical, PipiSpacing.xLarge * 2)
        }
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
            return "等待审阅"
        case .waitingUI:
            return "等待确认"
        default:
            return "正在执行…"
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
