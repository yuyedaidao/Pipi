import PipiRuntime
import SwiftUI
import UIKit

/// 单个工具调用行（被 `ToolCallCard` 与 `ToolGroupCard` 共同复用）。
struct ToolCallStepRow: View {
    let tool: ChatToolCall
    let isExpanded: Bool
    let wrapCodeLines: Bool
    let hapticsEnabled: Bool
    var externalShowFullOutput: Bool?
    let onToggle: () -> Void
    var onShowFullOutput: (() -> Void)?

    @State private var didCopy = false
    @State private var copyFeedbackTrigger = 0
    @State private var localShowFullOutput = false

    private static let maxInlineDisplayChars = 8_000

    private var showFullOutput: Bool {
        externalShowFullOutput ?? localShowFullOutput
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: PipiSpacing.small) {
                    statusIcon

                    Image(systemName: ToolSemanticIcon.symbolName(for: tool.name))
                        .font(.caption)
                        .foregroundStyle(tool.status == .failed ? PipiColor.semanticDanger : PipiColor.textSecondary)

                    Text(tool.name)
                        .font(PipiTypography.codeBlock.weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)
                        .fixedSize()

                    Text(tool.status == .failed ? "失败 · \(tool.summary)" : tool.summary)
                        .font(PipiTypography.codeBlock)
                        .foregroundStyle(tool.status == .failed ? PipiColor.semanticDanger : PipiColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    if let durationMs = tool.durationMs {
                        Text(ToolSemanticIcon.formatDuration(durationMs))
                            .font(.caption2.monospaced())
                            .foregroundStyle(PipiColor.textSecondary)
                            .fixedSize()
                    }

                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(PipiColor.textSecondary)
                }
                .padding(.horizontal, PipiSpacing.medium)
                .padding(.vertical, PipiSpacing.small + 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider()
                expandedOutputSection
            }
        }
        .sensoryFeedback(.selection, trigger: copyFeedbackTrigger)
    }

    private var expandedOutputSection: some View {
        let rawOutput = tool.displayOutput
        let isTruncated = rawOutput.count > Self.maxInlineDisplayChars && !showFullOutput
        let displayedText: String
        if rawOutput.isEmpty {
            displayedText = "（无输出内容）"
        } else if isTruncated {
            let head = rawOutput.prefix(6_000)
            let tail = rawOutput.suffix(1_500)
            displayedText = "\(head)\n…（已折叠中间内容，共 \(rawOutput.count) 字符）…\n\(tail)"
        } else {
            displayedText = rawOutput
        }
        return VStack(alignment: .leading, spacing: 0) {
            if !rawOutput.isEmpty {
                outputToolbar(rawOutput: rawOutput, isTruncated: isTruncated)
            }

            if wrapCodeLines {
                Text(displayedText)
                    .font(PipiTypography.codeBlock)
                    .foregroundStyle(PipiColor.textSecondary)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(PipiSpacing.medium)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(displayedText)
                        .font(PipiTypography.codeBlock)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .padding(PipiSpacing.medium)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(PipiColor.bgElevated.opacity(0.6))
    }

    private func outputToolbar(rawOutput: String, isTruncated: Bool) -> some View {
        HStack {
            Text("输出")
                .font(.caption2.weight(.medium))
                .foregroundStyle(PipiColor.textSecondary)
            Spacer()
            if isTruncated {
                Button("显示全部") {
                    if let onShowFullOutput {
                        onShowFullOutput()
                    } else {
                        localShowFullOutput = true
                    }
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(PipiColor.accent)
                .buttonStyle(.plain)
            }
            Button {
                UIPasteboard.general.string = rawOutput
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
        }
        .padding(.horizontal, PipiSpacing.medium)
        .padding(.top, PipiSpacing.small)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch tool.status {
        case .running:
            ProgressView()
                .controlSize(.mini)
        case .succeeded:
            Image(systemName: "checkmark")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(PipiColor.semanticSuccess)
        case .failed:
            PipiStatusDot(color: PipiColor.semanticDanger, size: 7)
        }
    }
}
