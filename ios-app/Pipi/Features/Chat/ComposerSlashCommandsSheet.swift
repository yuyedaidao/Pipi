import PipiProtocol
import PipiRuntime
import SwiftUI

/// 仿 Antigravity `Actions` 风格的独立「斜杠命令」全高 Sheet，搜索框常驻底部拇指区。
struct ComposerSlashCommandsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let recentNames: [String]
    let loadCommands: () async throws -> [SlashCommandDescriptor]
    let onSelectCommand: (SlashCommandDescriptor) -> Void

    @State private var commands: [SlashCommandDescriptor]
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var searchText = ""
    @State private var selectedCategoryId = "all"
    @FocusState private var isSearchFocused: Bool

    init(
        initialCommands: [SlashCommandDescriptor],
        recentNames: [String],
        loadCommands: @escaping () async throws -> [SlashCommandDescriptor],
        onSelectCommand: @escaping (SlashCommandDescriptor) -> Void
    ) {
        self.recentNames = recentNames
        self.loadCommands = loadCommands
        self.onSelectCommand = onSelectCommand
        _commands = State(initialValue: initialCommands)
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var recentLookup: Set<String> {
        Set(recentNames.map { $0.lowercased() })
    }

    private var recentCommands: [SlashCommandDescriptor] {
        let byLower = Dictionary(
            commands.map { ($0.name.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return recentNames.compactMap { byLower[$0.lowercased()] }
    }

    private var actionCommands: [SlashCommandDescriptor] {
        commands.filter { isActionSource($0.source) }
    }

    private var promptCommands: [SlashCommandDescriptor] {
        commands.filter { $0.source.lowercased() == "prompt" }
    }

    private var skillCommands: [SlashCommandDescriptor] {
        commands.filter { $0.source.lowercased() == "skill" }
    }

    private var availableCategoryPills: [ComposerFilterPillItem] {
        var pills = [ComposerFilterPillItem(id: "all", title: "全部")]
        if !recentCommands.isEmpty {
            pills.append(ComposerFilterPillItem(id: "recent", title: "最近"))
        }
        if !actionCommands.isEmpty {
            pills.append(ComposerFilterPillItem(id: "actions", title: "内置与扩展"))
        }
        if !promptCommands.isEmpty {
            pills.append(ComposerFilterPillItem(id: "prompt", title: "模板"))
        }
        if !skillCommands.isEmpty {
            pills.append(ComposerFilterPillItem(id: "skill", title: "技能"))
        }
        return pills
    }

    private var scopedCommands: [SlashCommandDescriptor] {
        switch selectedCategoryId {
        case "recent":
            return recentCommands
        case "actions":
            return actionCommands
        case "prompt":
            return promptCommands
        case "skill":
            return skillCommands
        default:
            return commands
        }
    }

    private var filteredCommands: [SlashCommandDescriptor] {
        ComposerAutocompleteParser.filterCommands(
            scopedCommands,
            query: trimmedQuery,
            recentNames: recentNames
        )
    }

    private var showsGroupedSections: Bool {
        trimmedQuery.isEmpty && selectedCategoryId == "all"
    }

    var body: some View {
        NavigationStack {
            contentBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PipiColor.bgCanvas.ignoresSafeArea())
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    ComposerSheetSearchBar(
                        text: $searchText,
                        placeholder: "搜索斜杠命令",
                        isFocused: $isSearchFocused
                    )
                }
                .navigationTitle("斜杠命令")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.body.weight(.medium))
                        }
                        .accessibilityLabel("关闭")
                    }
                }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .task {
            if commands.isEmpty {
                await reloadCommands()
            }
        }
        .onChange(of: availableCategoryPills) { _, pills in
            if !pills.contains(where: { $0.id == selectedCategoryId }) {
                selectedCategoryId = "all"
            }
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        if isLoading && commands.isEmpty {
            ProgressView("正在读取可用命令…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage, commands.isEmpty {
            ContentUnavailableView {
                Label("无法读取斜杠命令", systemImage: "exclamationmark.triangle")
            } description: {
                Text(errorMessage)
            } actions: {
                Button("重试") {
                    Task { await reloadCommands() }
                }
                .buttonStyle(.borderedProminent)
            }
        } else if commands.isEmpty {
            ContentUnavailableView {
                Label("暂无可用斜杠命令", systemImage: "terminal")
            } description: {
                Text("当前会话尚未上报可用的内置命令、模板或技能。")
            }
        } else {
            commandScrollList
        }
    }

    private var commandScrollList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if availableCategoryPills.count > 2 {
                    ComposerFilterPillRow(
                        items: availableCategoryPills,
                        selectedId: $selectedCategoryId
                    )
                }

                if let errorMessage {
                    inlineErrorBanner(errorMessage)
                }

                if showsGroupedSections {
                    groupedSectionsContent
                } else if filteredCommands.isEmpty {
                    ContentUnavailableView.search(text: trimmedQuery)
                        .padding(.top, PipiSpacing.xLarge * 2)
                } else {
                    ForEach(filteredCommands) { command in
                        commandRow(command)
                    }
                }
            }
            .padding(.bottom, PipiSpacing.large)
            .frame(maxWidth: PipiSpacing.maxReadableWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder
    private var groupedSectionsContent: some View {
        if !recentCommands.isEmpty {
            sectionBlock(title: "最近使用", items: recentCommands)
        }
        let nonRecentActions = actionCommands.filter { !recentLookup.contains($0.name.lowercased()) }
        if !nonRecentActions.isEmpty {
            sectionBlock(title: "内置与扩展", items: sortCommandsByName(nonRecentActions))
        }
        let nonRecentPrompts = promptCommands.filter { !recentLookup.contains($0.name.lowercased()) }
        if !nonRecentPrompts.isEmpty {
            sectionBlock(title: "提示词模板", items: sortCommandsByName(nonRecentPrompts))
        }
        let nonRecentSkills = skillCommands.filter { !recentLookup.contains($0.name.lowercased()) }
        if !nonRecentSkills.isEmpty {
            sectionBlock(title: "技能", items: sortCommandsByName(nonRecentSkills))
        }
        let otherCommands = commands.filter { command in
            let source = command.source.lowercased()
            return !recentLookup.contains(command.name.lowercased())
                && !isActionSource(source)
                && source != "prompt"
                && source != "skill"
        }
        if !otherCommands.isEmpty {
            sectionBlock(title: "其他命令", items: sortCommandsByName(otherCommands))
        }
    }

    private func sectionBlock(title: String, items: [SlashCommandDescriptor]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(PipiTypography.secondary.weight(.semibold))
                .foregroundStyle(PipiColor.textSecondary)
                .padding(.horizontal, PipiSpacing.large)
                .padding(.top, PipiSpacing.medium)
                .padding(.bottom, PipiSpacing.xSmall)

            ForEach(items) { command in
                commandRow(command)
            }
        }
    }

    private func commandRow(_ command: SlashCommandDescriptor) -> some View {
        let style = Self.iconStyle(for: command)
        return Button {
            dismiss()
            onSelectCommand(command)
        } label: {
            HStack(spacing: PipiSpacing.medium) {
                Image(systemName: style.symbol)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(style.tint)
                    .frame(width: 36, height: 36)
                    .background(
                        style.background,
                        in: .rect(cornerRadius: 10, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text("/\(command.name)")
                        .font(PipiTypography.body.weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)
                        .lineLimit(1)

                    if !command.description.isEmpty {
                        Text(command.description)
                            .font(PipiTypography.secondary)
                            .foregroundStyle(PipiColor.textSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: PipiSpacing.small)
            }
            .padding(.horizontal, PipiSpacing.large)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func inlineErrorBanner(_ message: String) -> some View {
        HStack(spacing: PipiSpacing.small) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(PipiColor.semanticDanger)
            Text(message)
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
                .lineLimit(2)
            Spacer()
            Button("重试") {
                Task { await reloadCommands() }
            }
            .font(PipiTypography.caption.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, PipiSpacing.large)
        .padding(.vertical, PipiSpacing.small)
    }

    private func reloadCommands() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        do {
            let fetched = try await loadCommands()
            guard !Task.isCancelled else { return }
            commands = fetched
            errorMessage = nil
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func isActionSource(_ source: String) -> Bool {
        let lower = source.lowercased()
        return lower == "builtin" || lower == "extension"
    }

    private func sortCommandsByName(_ items: [SlashCommandDescriptor]) -> [SlashCommandDescriptor] {
        items.sorted { lhs, rhs in
            if lhs.name.lowercased() == "compact" { return true }
            if rhs.name.lowercased() == "compact" { return false }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private static let semanticSymbols: [String: String] = [
        "compact": "arrow.down.right.and.arrow.up.left",
        "plan": "list.bullet.clipboard",
        "usage": "gauge.medium",
        "websearch": "globe",
        "search": "globe",
        "browser": "globe",
        "review": "checkmark.bubble",
        "fast": "bolt",
        "goal": "stopwatch",
        "schedule": "clock",
        "automation": "clock",
    ]

    private struct CommandIconStyle {
        let symbol: String
        let tint: Color
        let background: Color
    }

    private static func iconStyle(for command: SlashCommandDescriptor) -> CommandIconStyle {
        let lowerName = command.name.lowercased()
        let lowerSource = command.source.lowercased()
        if lowerSource == "skill" {
            return CommandIconStyle(
                symbol: semanticSymbols[lowerName] ?? "sparkles",
                tint: PipiColor.textPrimary,
                background: PipiColor.bgSurface
            )
        }
        if lowerSource == "prompt" {
            return CommandIconStyle(
                symbol: semanticSymbols[lowerName] ?? "doc.text",
                tint: PipiColor.textPrimary,
                background: PipiColor.bgSurface
            )
        }
        if lowerSource == "builtin" || lowerSource == "extension" {
            return CommandIconStyle(
                symbol: semanticSymbols[lowerName] ?? "terminal",
                tint: PipiColor.accent,
                background: PipiColor.accent.opacity(0.12)
            )
        }
        return CommandIconStyle(
            symbol: semanticSymbols[lowerName] ?? "terminal",
            tint: PipiColor.textPrimary,
            background: PipiColor.bgSurface
        )
    }
}
