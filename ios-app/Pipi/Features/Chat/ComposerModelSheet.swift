import PipiProtocol
import PipiRuntime
import SwiftUI

/// 统一的「模型与思考深度」半屏选择面板（适配宿主机 123+ 模型与动态思考档位）。
struct ComposerModelSheet: View {
    @Environment(\.dismiss) private var dismiss

    let capabilities: SessionCapabilitiesResponse?
    let isLoading: Bool
    let errorMessage: String?
    let isUpdatingModel: Bool
    let isUpdatingThinking: Bool
    let recentModelKeys: [String]
    let onRetry: () -> Void
    let onSelectModel: (ModelDescriptor) -> Void
    let onSelectThinkingLevel: (String) -> Void

    @State private var searchText = ""

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var filteredModels: [ModelDescriptor] {
        guard let models = capabilities?.models else { return [] }
        guard !trimmedQuery.isEmpty else { return models }
        return models.filter { model in
            model.name.lowercased().contains(trimmedQuery)
                || model.id.lowercased().contains(trimmedQuery)
                || model.provider.lowercased().contains(trimmedQuery)
        }
    }

    private var recentModels: [ModelDescriptor] {
        guard trimmedQuery.isEmpty, let models = capabilities?.models else { return [] }
        let byKey = Dictionary(models.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        return recentModelKeys.compactMap { byKey[$0] }
    }

    private var groupedProviders: [(provider: String, models: [ModelDescriptor])] {
        let grouped = Dictionary(grouping: filteredModels) { model in
            model.provider.isEmpty ? "默认" : model.provider
        }
        let activeProvider = capabilities?.currentProvider
        return grouped
            .map { (provider: $0.key, models: $0.value.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) }
            .sorted { lhs, rhs in
                if lhs.provider == activeProvider { return true }
                if rhs.provider == activeProvider { return false }
                return lhs.provider.localizedStandardCompare(rhs.provider) == .orderedAscending
            }
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading && capabilities == nil {
                    ProgressView("正在读取可用模型…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage, capabilities == nil {
                    ContentUnavailableView {
                        Label("无法读取模型列表", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("重试", action: onRetry)
                            .buttonStyle(.borderedProminent)
                    }
                } else if let capabilities {
                    sheetList(capabilities)
                }
            }
            .navigationTitle("模型与思考")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func sheetList(_ capabilities: SessionCapabilitiesResponse) -> some View {
        List {
            thinkingSection(capabilities)

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.circle")
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.semanticDanger)
                }
            }

            if !recentModels.isEmpty {
                Section("最近使用") {
                    ForEach(recentModels) { model in
                        modelRow(model, capabilities: capabilities)
                    }
                }
            }

            ForEach(groupedProviders, id: \.provider) { group in
                Section(group.provider) {
                    ForEach(group.models) { model in
                        modelRow(model, capabilities: capabilities)
                    }
                }
            }

            if filteredModels.isEmpty && !trimmedQuery.isEmpty {
                ContentUnavailableView.search(text: searchText)
            }
        }
        .listStyle(.insetGrouped)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索模型名称或 Provider"
        )
    }

    private func thinkingSection(_ capabilities: SessionCapabilitiesResponse) -> some View {
        let levels = capabilities.availableThinkingLevels
        let supportsAdjust = levels.count > 1 || (levels.first?.lowercased() != "off" && !levels.isEmpty)
        return Section {
            VStack(alignment: .leading, spacing: PipiSpacing.small) {
                HStack(spacing: PipiSpacing.small) {
                    Text(ThinkingLevelDisplay.compactModelName(
                        name: capabilities.currentModelName,
                        modelId: capabilities.currentModelId,
                        provider: capabilities.currentProvider
                    ))
                    .font(PipiTypography.secondary.weight(.semibold))
                    .foregroundStyle(PipiColor.textPrimary)
                    .lineLimit(1)
                    if !capabilities.currentProvider.isEmpty {
                        Text(capabilities.currentProvider)
                            .font(PipiTypography.caption)
                            .foregroundStyle(PipiColor.textSecondary)
                    }
                    Spacer()
                    if isUpdatingModel || isUpdatingThinking {
                        ProgressView().controlSize(.small)
                    }
                }

                if supportsAdjust {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: PipiSpacing.small) {
                            ForEach(levels, id: \.self) { level in
                                thinkingLevelPill(level, current: capabilities.thinkingLevel)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } else {
                    Text("当前模型不支持调节思考深度")
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                }
            }
            .padding(.vertical, 2)
        } header: {
            Text("思考深度")
        }
    }

    private func thinkingLevelPill(_ level: String, current: String) -> some View {
        let isSelected = current.lowercased() == level.lowercased()
        return Button {
            if !isSelected {
                onSelectThinkingLevel(level)
            }
        } label: {
            Text(ThinkingLevelDisplay.label(for: level))
                .font(PipiTypography.caption.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? .white : PipiColor.textPrimary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(isSelected ? PipiColor.accent : PipiColor.bgSurface, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isUpdatingThinking || isUpdatingModel)
    }

    private func modelRow(_ model: ModelDescriptor, capabilities: SessionCapabilitiesResponse) -> some View {
        let isCurrent = model.provider == capabilities.currentProvider && model.id == capabilities.currentModelId
        return Button {
            if !isCurrent {
                onSelectModel(model)
            }
        } label: {
            HStack(spacing: PipiSpacing.small) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(ThinkingLevelDisplay.compactModelName(
                            name: model.name,
                            modelId: model.id,
                            provider: model.provider
                        ))
                        .font(PipiTypography.secondary.weight(isCurrent ? .semibold : .regular))
                        .foregroundStyle(PipiColor.textPrimary)
                        .lineLimit(1)
                        if model.reasoning {
                            Image(systemName: "sparkles")
                                .font(.caption2)
                                .foregroundStyle(PipiColor.accent)
                        }
                    }
                    HStack(spacing: PipiSpacing.small) {
                        if model.id != model.name {
                            Text(model.id)
                                .font(PipiTypography.caption)
                                .foregroundStyle(PipiColor.textSecondary)
                                .lineLimit(1)
                        }
                        if let badge = ThinkingLevelDisplay.contextWindowBadge(for: model.contextWindow) {
                            Text(badge)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(PipiColor.textSecondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(PipiColor.bgSurface, in: Capsule())
                        }
                    }
                }
                Spacer()
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PipiColor.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isUpdatingModel)
    }
}
