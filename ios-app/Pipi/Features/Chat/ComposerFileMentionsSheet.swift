import PipiProtocol
import SwiftUI

/// 仿 Antigravity `Mentions` 风格的独立「引用文件」全高 Sheet，搜索框常驻底部拇指区。
struct ComposerFileMentionsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let searchFiles: (String) async throws -> SessionSearchFilesResponse
    let onSelectFile: (WorkspaceFileEntry) -> Void

    @State private var searchText = ""
    @State private var selectedFolder = "all"
    @State private var files: [WorkspaceFileEntry] = []
    @State private var isTruncated = false
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var hasLoadedOnce = false
    @State private var searchTask: Task<Void, Never>?
    @FocusState private var isSearchFocused: Bool

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var topLevelFolders: [String] {
        let unique = Set(files.compactMap { entry -> String? in
            let components = entry.path.split(separator: "/", omittingEmptySubsequences: true)
            guard components.count > 1 || entry.isDir, let first = components.first else {
                return nil
            }
            return String(first)
        })
        return Array(unique).sorted { $0.localizedStandardCompare($1) == .orderedAscending }.prefix(8).map { $0 }
    }

    private var folderFilterPills: [ComposerFilterPillItem] {
        [ComposerFilterPillItem(id: "all", title: "全部")]
            + topLevelFolders.map { ComposerFilterPillItem(id: $0, title: $0) }
    }

    private var visibleFiles: [WorkspaceFileEntry] {
        guard selectedFolder != "all" else { return files }
        return files.filter { entry in
            entry.path == selectedFolder || entry.path.hasPrefix("\(selectedFolder)/")
        }
    }

    var body: some View {
        NavigationStack {
            contentBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PipiColor.bgCanvas.ignoresSafeArea())
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    ComposerSheetSearchBar(
                        text: $searchText,
                        placeholder: "搜索文件或路径",
                        isFocused: $isSearchFocused
                    )
                }
                .navigationTitle("引用文件")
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
            await performSearch(query: "", immediate: true)
        }
        .onChange(of: searchText) { _, newValue in
            guard hasLoadedOnce else { return }
            scheduleSearch(query: newValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        .onDisappear {
            searchTask?.cancel()
            searchTask = nil
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        if isLoading && files.isEmpty {
            ProgressView("正在读取工作区文件…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage, files.isEmpty {
            ContentUnavailableView {
                Label("无法读取工作区文件", systemImage: "exclamationmark.triangle")
            } description: {
                Text(errorMessage)
            } actions: {
                Button("重试") {
                    scheduleSearch(query: trimmedQuery, immediate: true)
                }
                .buttonStyle(.borderedProminent)
            }
        } else if files.isEmpty {
            if trimmedQuery.isEmpty {
                ContentUnavailableView {
                    Label("当前目录暂无可引用文件", systemImage: "doc.text.magnifyingglass")
                } description: {
                    Text("确认当前会话工作目录包含可索引文件。")
                }
            } else {
                ContentUnavailableView.search(text: trimmedQuery)
            }
        } else {
            fileScrollList
        }
    }

    private var fileScrollList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if topLevelFolders.count >= 2 {
                    ComposerFilterPillRow(
                        items: folderFilterPills,
                        selectedId: $selectedFolder
                    )
                }

                if let errorMessage {
                    inlineErrorBanner(errorMessage)
                }

                if visibleFiles.isEmpty {
                    ContentUnavailableView.search(text: trimmedQuery.isEmpty ? selectedFolder : trimmedQuery)
                        .padding(.top, PipiSpacing.xLarge * 2)
                } else {
                    ForEach(visibleFiles) { entry in
                        fileRow(entry)
                    }

                    if isTruncated {
                        Text("仅展示前 \(files.count) 项，输入关键词精确筛选")
                            .font(PipiTypography.caption)
                            .foregroundStyle(PipiColor.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, PipiSpacing.medium)
                            .padding(.horizontal, PipiSpacing.large)
                    }
                }
            }
            .padding(.bottom, PipiSpacing.large)
            .frame(maxWidth: PipiSpacing.maxReadableWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func fileRow(_ entry: WorkspaceFileEntry) -> some View {
        let components = Self.splitRelativePath(entry.path)
        return Button {
            dismiss()
            onSelectFile(entry)
        } label: {
            HStack(spacing: PipiSpacing.medium) {
                Image(systemName: Self.iconName(for: entry))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(entry.isDir ? PipiColor.accent : PipiColor.textPrimary)
                    .frame(width: 36, height: 36)
                    .background(
                        entry.isDir ? PipiColor.accent.opacity(0.12) : PipiColor.bgSurface,
                        in: .rect(cornerRadius: 10, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(components.fileName)
                        .font(PipiTypography.body.weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)
                        .lineLimit(1)

                    Text(components.directory.isEmpty ? "根目录" : components.directory)
                        .font(PipiTypography.secondary)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.head)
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
                scheduleSearch(query: trimmedQuery, immediate: true)
            }
            .font(PipiTypography.caption.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, PipiSpacing.large)
        .padding(.vertical, PipiSpacing.small)
    }

    private func scheduleSearch(query: String, immediate: Bool = false) {
        searchTask?.cancel()
        searchTask = Task {
            await performSearch(query: query, immediate: immediate)
        }
    }

    private func performSearch(query: String, immediate: Bool) async {
        isLoading = true
        errorMessage = nil
        if !immediate {
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
        }
        guard !Task.isCancelled else { return }
        do {
            let response = try await searchFiles(query)
            guard !Task.isCancelled else { return }
            files = response.files
            isTruncated = response.truncated
            errorMessage = nil
            hasLoadedOnce = true
            if selectedFolder != "all" && !topLevelFolders.contains(selectedFolder) {
                selectedFolder = "all"
            }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
            hasLoadedOnce = true
        }
        isLoading = false
    }

    private static let extensionSymbols: [String: String] = [
        "swift": "chevron.left.forwardslash.chevron.right",
        "go": "chevron.left.forwardslash.chevron.right",
        "ts": "chevron.left.forwardslash.chevron.right",
        "tsx": "chevron.left.forwardslash.chevron.right",
        "js": "chevron.left.forwardslash.chevron.right",
        "jsx": "chevron.left.forwardslash.chevron.right",
        "py": "chevron.left.forwardslash.chevron.right",
        "rs": "chevron.left.forwardslash.chevron.right",
        "md": "doc.richtext",
        "txt": "doc.richtext",
        "json": "curlybraces",
        "toml": "curlybraces",
        "yaml": "curlybraces",
        "yml": "curlybraces",
    ]

    private static func iconName(for entry: WorkspaceFileEntry) -> String {
        if entry.isDir {
            return "folder"
        }
        let ext = (entry.path as NSString).pathExtension.lowercased()
        return extensionSymbols[ext] ?? "doc.text"
    }

    private static func splitRelativePath(_ path: String) -> (fileName: String, directory: String) {
        if let lastSlash = path.lastIndex(of: "/") {
            return (String(path[path.index(after: lastSlash)...]), String(path[..<lastSlash]))
        }
        return (path, "")
    }
}
