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

/// 统一工具运行卡片（1 步与连续 N 步共享同一视图类型与 Identity，1→2 步升级时不销毁展开态）。
struct ToolRunCardView: View {
    let tools: [ChatToolCall]
    let defaultExpanded: Bool
    let wrapCodeLines: Bool
    let hapticsEnabled: Bool
    var externalGroupExpanded: Bool?
    var externalExpandedToolIds: Set<String>?
    var externalFullOutputToolIds: Set<String>?
    var onToggleGroup: (() -> Void)?
    var onToggleToolStep: ((String) -> Void)?
    var onShowFullOutput: ((String) -> Void)?

    @State private var isGroupExpanded = false
    @State private var hasUserToggledGroup = false
    @State private var expandedToolIds: Set<String> = []

    var body: some View {
        if tools.count == 1, let only = tools.first {
            let expanded = externalGroupExpanded
                ?? (expandedToolIds.contains(only.id) || (!hasUserToggledGroup && defaultExpanded))
            ToolCallCard(
                tool: only,
                isExpanded: expanded,
                wrapCodeLines: wrapCodeLines,
                hapticsEnabled: hapticsEnabled,
                externalShowFullOutput: externalFullOutputToolIds?.contains(only.id),
                onToggle: {
                    if let onToggleGroup {
                        onToggleGroup()
                    } else {
                        hasUserToggledGroup = true
                        if expandedToolIds.contains(only.id) {
                            expandedToolIds.remove(only.id)
                        } else {
                            expandedToolIds.insert(only.id)
                        }
                    }
                },
                onShowFullOutput: onShowFullOutput.map { callback in { callback(only.id) } }
            )
        } else {
            ToolGroupCard(
                tools: tools,
                defaultExpanded: defaultExpanded,
                wrapCodeLines: wrapCodeLines,
                hapticsEnabled: hapticsEnabled,
                externalGroupExpanded: externalGroupExpanded,
                externalExpandedToolIds: externalExpandedToolIds,
                externalFullOutputToolIds: externalFullOutputToolIds,
                onToggleGroup: onToggleGroup,
                onToggleToolStep: onToggleToolStep,
                onShowFullOutput: onShowFullOutput,
                isGroupExpanded: $isGroupExpanded,
                hasUserToggledGroup: $hasUserToggledGroup,
                expandedToolIds: $expandedToolIds
            )
        }
    }
}

/// 单条工具调用轻卡片（`bgSurface` + `0.5pt` 轻描边，失败红框高亮，展开支持复制输出与自动换行偏好）。
struct ToolCallCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let tool: ChatToolCall
    var isExpanded: Bool?
    let defaultExpanded: Bool
    let wrapCodeLines: Bool
    let hapticsEnabled: Bool
    var externalShowFullOutput: Bool?
    var onToggle: (() -> Void)?
    var onShowFullOutput: (() -> Void)?

    @State private var localExpanded = false
    @State private var hasUserToggled = false

    init(
        tool: ChatToolCall,
        isExpanded: Bool? = nil,
        defaultExpanded: Bool = false,
        wrapCodeLines: Bool,
        hapticsEnabled: Bool,
        externalShowFullOutput: Bool? = nil,
        onToggle: (() -> Void)? = nil,
        onShowFullOutput: (() -> Void)? = nil
    ) {
        self.tool = tool
        self.isExpanded = isExpanded
        self.defaultExpanded = defaultExpanded
        self.wrapCodeLines = wrapCodeLines
        self.hapticsEnabled = hapticsEnabled
        self.externalShowFullOutput = externalShowFullOutput
        self.onToggle = onToggle
        self.onShowFullOutput = onShowFullOutput
    }

    var body: some View {
        let expanded = isExpanded ?? (hasUserToggled ? localExpanded : defaultExpanded)

        ToolCallStepRow(
            tool: tool,
            isExpanded: expanded,
            wrapCodeLines: wrapCodeLines,
            hapticsEnabled: hapticsEnabled,
            externalShowFullOutput: externalShowFullOutput,
            onToggle: {
                if let onToggle {
                    onToggle()
                } else {
                    withAnimation(PipiMotion.standard(reduceMotion: reduceMotion)) {
                        hasUserToggled = true
                        localExpanded = !expanded
                    }
                }
            },
            onShowFullOutput: onShowFullOutput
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
    var externalGroupExpanded: Bool?
    var externalExpandedToolIds: Set<String>?
    var externalFullOutputToolIds: Set<String>?
    var onToggleGroup: (() -> Void)?
    var onToggleToolStep: ((String) -> Void)?
    var onShowFullOutput: ((String) -> Void)?

    @Binding var isGroupExpanded: Bool
    @Binding var hasUserToggledGroup: Bool
    @Binding var expandedToolIds: Set<String>

    var body: some View {
        let expanded = externalGroupExpanded ?? (hasUserToggledGroup ? isGroupExpanded : defaultExpanded)

        VStack(alignment: .leading, spacing: 0) {
            Button {
                if let onToggleGroup {
                    onToggleGroup()
                } else {
                    withAnimation(PipiMotion.standard(reduceMotion: reduceMotion)) {
                        hasUserToggledGroup = true
                        isGroupExpanded = !expanded
                    }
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
                        let stepExpanded = externalExpandedToolIds?.contains(tool.id)
                            ?? expandedToolIds.contains(tool.id)
                        ToolCallStepRow(
                            tool: tool,
                            isExpanded: stepExpanded,
                            wrapCodeLines: wrapCodeLines,
                            hapticsEnabled: hapticsEnabled,
                            externalShowFullOutput: externalFullOutputToolIds?.contains(tool.id),
                            onToggle: {
                                if let onToggleToolStep {
                                    onToggleToolStep(tool.id)
                                } else {
                                    withAnimation(PipiMotion.standard(reduceMotion: reduceMotion)) {
                                        if stepExpanded {
                                            expandedToolIds.remove(tool.id)
                                        } else {
                                            expandedToolIds.insert(tool.id)
                                        }
                                    }
                                }
                            },
                            onShowFullOutput: onShowFullOutput.map { callback in { callback(tool.id) } }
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
