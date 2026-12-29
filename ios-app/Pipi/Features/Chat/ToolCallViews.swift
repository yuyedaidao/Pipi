import PipiRuntime
import SwiftUI
import UIKit

/// 工具名称到语义 SF Symbol 的轻量映射。
enum ToolSemanticIcon {
    static func symbolName(for rawName: String) -> String {
        let lower = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("bash") || lower.contains("shell") || lower.contains("exec") || lower.contains("term") {
            return "terminal"
        }
        if lower.contains("read") || lower.contains("view") || lower.contains("cat") || lower.contains("file") {
            return "doc.text"
        }
        if lower.contains("edit") || lower.contains("write") || lower.contains("patch") || lower.contains("replace") {
            return "pencil.line"
        }
        if lower.contains("grep") || lower.contains("search") || lower.contains("glob") || lower.contains("find") {
            return "magnifyingglass"
        }
        if lower.contains("web") || lower.contains("fetch") || lower.contains("http") || lower.contains("url") {
            return "globe"
        }
        return "wrench.and.screwdriver"
    }

    static func formatDuration(_ durationMs: Int) -> String {
        if durationMs >= 1000 {
            let seconds = Double(durationMs) / 1000.0
            return String(format: "%.1fs", seconds)
        }
        return "\(durationMs)ms"
    }
}

/// 单条工具调用轻卡片（`bgSurface` + `0.5pt` 轻描边，失败红框高亮，展开支持复制输出与自动换行偏好）。
struct ToolCallCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let tool: ChatToolCall
    let defaultExpanded: Bool
    let wrapCodeLines: Bool
    let hapticsEnabled: Bool

    @State private var isExpanded = false
    @State private var hasUserToggled = false

    var body: some View {
        let expanded = hasUserToggled ? isExpanded : defaultExpanded

        ToolCallStepRow(
            tool: tool,
            isExpanded: expanded,
            wrapCodeLines: wrapCodeLines,
            hapticsEnabled: hapticsEnabled,
            onToggle: {
                withAnimation(PipiMotion.standard(reduceMotion: reduceMotion)) {
                    hasUserToggled = true
                    isExpanded = !expanded
                }
            }
        )
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .clipShape(.rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                .strokeBorder(borderColor, lineWidth: tool.status == .failed ? 0.8 : 0.5)
        )
    }

    private var borderColor: Color {
        tool.status == .failed ? PipiColor.semanticDanger.opacity(0.55) : PipiColor.borderSubtle
    }
}

/// 连续 2+ 个工具调用聚合卡片（收起态实时透出运行中工具或步骤计数，展开态内置逐项详情避免双层嵌套边框）。
struct ToolGroupCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let tools: [ChatToolCall]
    let defaultExpanded: Bool
    let wrapCodeLines: Bool
    let hapticsEnabled: Bool

    @State private var isGroupExpanded = false
    @State private var hasUserToggledGroup = false
    @State private var expandedToolIds: Set<String> = []

    var body: some View {
        let expanded = hasUserToggledGroup ? isGroupExpanded : defaultExpanded

        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(PipiMotion.standard(reduceMotion: reduceMotion)) {
                    hasUserToggledGroup = true
                    isGroupExpanded = !expanded
                }
            } label: {
                groupHeaderContent(expanded: expanded)
                    .padding(.horizontal, PipiSpacing.medium)
                    .padding(.vertical, PipiSpacing.small + 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Divider()
                VStack(spacing: 0) {
                    ForEach(Array(tools.enumerated()), id: \.element.id) { index, tool in
                        let stepExpanded = expandedToolIds.contains(tool.id)
                        ToolCallStepRow(
                            tool: tool,
                            isExpanded: stepExpanded,
                            wrapCodeLines: wrapCodeLines,
                            hapticsEnabled: hapticsEnabled,
                            onToggle: {
                                withAnimation(PipiMotion.standard(reduceMotion: reduceMotion)) {
                                    if stepExpanded {
                                        expandedToolIds.remove(tool.id)
                                    } else {
                                        expandedToolIds.insert(tool.id)
                                    }
                                }
                            }
                        )
                        if index < tools.count - 1 {
                            Divider()
                                .padding(.leading, PipiSpacing.medium)
                        }
                    }
                }
            }
        }
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .clipShape(.rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                .strokeBorder(groupBorderColor, lineWidth: failedCount > 0 ? 0.8 : 0.5)
        )
    }

    private func groupHeaderContent(expanded: Bool) -> some View {
        HStack(spacing: PipiSpacing.small) {
            groupStatusIcon

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(primaryTitle)
                        .font(PipiTypography.caption.weight(.semibold))
                        .foregroundStyle(failedCount > 0 ? PipiColor.semanticDanger : PipiColor.textPrimary)
                        .lineLimit(1)

                    if let secondaryMeta {
                        Text(secondaryMeta)
                            .font(.caption2.monospaced())
                            .foregroundStyle(PipiColor.textSecondary)
                            .lineLimit(1)
                    }
                }

                if let subtitle = collapsedSubtitle, !expanded {
                    Text(subtitle)
                        .font(PipiTypography.codeBlock)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: PipiSpacing.small)

            if !expanded, !distinctSymbols.isEmpty {
                HStack(spacing: 4) {
                    ForEach(distinctSymbols, id: \.self) { symbol in
                        Image(systemName: symbol)
                            .font(.caption2)
                            .foregroundStyle(PipiColor.textSecondary)
                    }
                }
            }

            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(PipiColor.textSecondary)
        }
    }

    @ViewBuilder
    private var groupStatusIcon: some View {
        if activeRunningTool != nil {
            ProgressView()
                .controlSize(.mini)
        } else if failedCount > 0 {
            PipiStatusDot(color: PipiColor.semanticDanger, size: 7)
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(PipiColor.semanticSuccess)
        }
    }

    private var activeRunningTool: (index: Int, tool: ChatToolCall)? {
        guard let idx = tools.lastIndex(where: { $0.status == .running }) else { return nil }
        return (idx + 1, tools[idx])
    }

    private var failedCount: Int {
        tools.filter { $0.status == .failed }.count
    }

    private var firstFailedTool: ChatToolCall? {
        tools.first { $0.status == .failed }
    }

    private var totalDurationMs: Int? {
        let durations = tools.compactMap(\.durationMs)
        guard !durations.isEmpty else { return nil }
        return durations.reduce(0, +)
    }

    private var primaryTitle: String {
        if let active = activeRunningTool {
            return "正在执行 · 第 \(active.index)/\(tools.count) 步"
        }
        if failedCount > 0 {
            return "已执行 \(tools.count) 步 · \(failedCount) 项失败"
        }
        return "已执行 \(tools.count) 步"
    }

    private var secondaryMeta: String? {
        guard activeRunningTool == nil, let totalDurationMs else { return nil }
        return ToolSemanticIcon.formatDuration(totalDurationMs)
    }

    private var collapsedSubtitle: String? {
        if let active = activeRunningTool {
            return "\(active.tool.name) · \(active.tool.summary)"
        }
        if let failed = firstFailedTool {
            return "失败 · \(failed.name): \(failed.summary)"
        }
        return nil
    }

    private var distinctSymbols: [String] {
        var result: [String] = []
        for tool in tools {
            let symbol = ToolSemanticIcon.symbolName(for: tool.name)
            if !result.contains(symbol) {
                result.append(symbol)
                if result.count == 3 { break }
            }
        }
        return result
    }

    private var groupBorderColor: Color {
        failedCount > 0 ? PipiColor.semanticDanger.opacity(0.55) : PipiColor.borderSubtle
    }
}

/// 单个工具调用行（被 `ToolCallCard` 与 `ToolGroupCard` 共同复用）。
private struct ToolCallStepRow: View {
    let tool: ChatToolCall
    let isExpanded: Bool
    let wrapCodeLines: Bool
    let hapticsEnabled: Bool
    let onToggle: () -> Void

    @State private var didCopy = false
    @State private var copyFeedbackTrigger = 0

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
        let outputText = tool.displayOutput.isEmpty ? "（无输出内容）" : tool.displayOutput
        return VStack(alignment: .leading, spacing: 0) {
            if !tool.displayOutput.isEmpty {
                HStack {
                    Text("输出")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(PipiColor.textSecondary)
                    Spacer()
                    Button {
                        UIPasteboard.general.string = tool.displayOutput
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

            if wrapCodeLines {
                Text(outputText)
                    .font(PipiTypography.codeBlock)
                    .foregroundStyle(PipiColor.textSecondary)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(PipiSpacing.medium)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(outputText)
                        .font(PipiTypography.codeBlock)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .padding(PipiSpacing.medium)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(PipiColor.bgElevated.opacity(0.6))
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
