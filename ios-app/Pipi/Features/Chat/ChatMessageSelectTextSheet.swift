import PipiMarkdown
import PipiRuntime
import SwiftUI
import UIKit

/// 供全文「选择文本」Sheet 消费的不可变消息内容载荷。
struct ChatSelectableMessagePayload: Identifiable, Equatable, Sendable {
    let id: String
    let rawMarkdown: String
    let blocks: [ChatMarkdownBlock]

    var supportsFormattedToggle: Bool {
        !blocks.isEmpty
    }

    static func from(_ message: ChatMessageItem) -> Self? {
        let rawText = message.copyableResponseText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawText.isEmpty else { return nil }
        var markdownBlocks: [ChatMarkdownBlock] = []
        if message.role == .assistant {
            for block in message.blocks {
                if case let .text(_, _, parsed) = block {
                    markdownBlocks.append(contentsOf: parsed)
                }
            }
        }
        return Self(id: message.id, rawMarkdown: rawText, blocks: markdownBlocks)
    }
}

/// 整条消息自由划选原生 Sheet（单 `UITextView` 跨标题 / 段落 / 列表 / 表格 / 代码块连续选择，支持「排版 / 原文」切换）。
struct ChatMessageSelectTextSheet: View {
    enum DisplayMode: String, CaseIterable, Identifiable {
        case formatted
        case raw

        var id: String { rawValue }

        var label: String {
            switch self {
            case .formatted: return "排版"
            case .raw: return "原文"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss

    let payload: ChatSelectableMessagePayload
    let hapticsEnabled: Bool

    @State private var displayMode: DisplayMode = .formatted
    @State private var didCopyAll = false
    @State private var copyFeedbackTrigger = 0

    var body: some View {
        NavigationStack {
            SelectableFullMessageTextView(
                payload: payload,
                displayMode: payload.supportsFormattedToggle ? displayMode : .formatted
            )
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle("选择文本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if payload.supportsFormattedToggle {
                    ToolbarItem(placement: .principal) {
                        Picker("文本格式", selection: $displayMode) {
                            ForEach(DisplayMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 132)
                    }
                }

                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        copyAll()
                    } label: {
                        Label(
                            didCopyAll ? "已复制" : "复制全部",
                            systemImage: didCopyAll ? "checkmark" : "doc.on.doc"
                        )
                    }
                    .accessibilityLabel("复制整条消息")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .sensoryFeedback(.selection, trigger: copyFeedbackTrigger)
        }
    }

    private func copyAll() {
        UIPasteboard.general.string = payload.rawMarkdown
        didCopyAll = true
        if hapticsEnabled {
            copyFeedbackTrigger += 1
        }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopyAll = false
        }
    }
}

private struct SelectableFullMessageTextView: UIViewRepresentable {
    let payload: ChatSelectableMessagePayload
    let displayMode: ChatMessageSelectTextSheet.DisplayMode

    final class Coordinator: NSObject, UITextViewDelegate {
        var appliedPayloadId: String?
        var appliedMode: ChatMessageSelectTextSheet.DisplayMode?
        var appliedContentSizeCategory: UIContentSizeCategory?

        func textView(
            _ textView: UITextView,
            primaryActionFor textItem: UITextItem,
            defaultAction: UIAction
        ) -> UIAction? {
            if case let .link(url) = textItem.content {
                let scheme = url.scheme?.lowercased()
                if scheme == "http" || scheme == "https" || scheme == "mailto" {
                    return defaultAction
                }
                return nil
            }
            return defaultAction
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> ChatProseTextView {
        let textView = ChatProseTextView(scrollable: true)
        textView.alwaysBounceVertical = true
        textView.showsVerticalScrollIndicator = true
        textView.textContainerInset = UIEdgeInsets(
            top: PipiSpacing.large,
            left: PipiSpacing.large,
            bottom: PipiSpacing.xLarge,
            right: PipiSpacing.large
        )
        textView.delegate = context.coordinator
        applyContentIfNeeded(to: textView, coordinator: context.coordinator)
        return textView
    }

    func updateUIView(_ uiView: ChatProseTextView, context: Context) {
        applyContentIfNeeded(to: uiView, coordinator: context.coordinator)
    }

    private func applyContentIfNeeded(to textView: ChatProseTextView, coordinator: Coordinator) {
        let sizeCategory = textView.traitCollection.preferredContentSizeCategory
        guard coordinator.appliedPayloadId != payload.id
            || coordinator.appliedMode != displayMode
            || coordinator.appliedContentSizeCategory != sizeCategory
        else {
            return
        }
        coordinator.appliedPayloadId = payload.id
        coordinator.appliedMode = displayMode
        coordinator.appliedContentSizeCategory = sizeCategory

        switch displayMode {
        case .formatted:
            textView.attributedText = ChatProseAttributedBuilder.buildFullMessage(
                blocks: payload.blocks,
                fallbackRawText: payload.rawMarkdown,
                traitCollection: textView.traitCollection
            )
        case .raw:
            textView.attributedText = ChatProseAttributedBuilder.buildRawMarkdown(
                payload.rawMarkdown,
                traitCollection: textView.traitCollection
            )
        }
        textView.setContentOffset(.zero, animated: false)
        textView.updateDecorations()
    }
}

#Preview("全文选择 - 含表格与代码块（浅色）") {
    let sample = """
    ### 共 4 个 Host

    | Host | 实际连接 | 用户 |
    | :--- | :--- | :--- |
    | `174.136.205.131` | 同 IP，默认端口 22 | 未指定 |
    | `istore` | `192.168.100.1` | `root` |

    `~/.ssh` 目录已检查完毕。

    > 如需修改，请先备份 `~/.ssh/config`。

    1. 保持 `IdentityAgent` 与 `.pub` 搭配。
    2. 建议补充 `ServerAliveInterval 60`。

    ```bash
    ssh -T istore
    ```
    """
    ChatMessageSelectTextSheet(
        payload: ChatSelectableMessagePayload(
            id: "preview_msg",
            rawMarkdown: sample,
            blocks: ChatMarkdownParser.parse(sample, idPrefix: "preview_msg")
        ),
        hapticsEnabled: true
    )
}
