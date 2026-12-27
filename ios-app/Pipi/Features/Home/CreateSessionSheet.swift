import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 预设新建任务参数（用于从首页项目分组 header 的 `+` 一键创建同项目/随手聊会话）。
struct CreateSessionPreset: Identifiable, Equatable {
    let id = UUID()
    let hostId: String?
    let initialCwd: String?
    let isScratchpad: Bool

    init(hostId: String? = nil, initialCwd: String? = nil, isScratchpad: Bool = false) {
        self.hostId = hostId
        self.initialCwd = initialCwd
        self.isScratchpad = isScratchpad
    }
}

/// 新建托管任务 Sheet（支持多机动态切换在线主机、项目目录远程浏览与 Scratchpad 随手聊模式）。
struct CreateSessionSheet: View {
    @Environment(AppStore.self) private var appStore
    @Environment(\.dismiss) private var dismiss

    let preset: CreateSessionPreset?
    let onOpenHosts: () -> Void
    let onCreated: (SessionKey) -> Void

    @State private var selectedHostId = ""
    @State private var isScratchpad = false
    @State private var selectedPath = ""
    @State private var browsingPath: String?
    @State private var directoryListing: FsListDirResponse?
    @State private var isLoadingDir = false
    @State private var dirErrorMessage: String?
    @State private var browseRequestId = UUID()
    @State private var titleDraft = ""
    @State private var isPlanOnly = true
    @State private var isCreating = false
    @State private var errorMessage: String?

    init(
        preset: CreateSessionPreset? = nil,
        onOpenHosts: @escaping () -> Void,
        onCreated: @escaping (SessionKey) -> Void
    ) {
        self.preset = preset
        self.onOpenHosts = onOpenHosts
        self.onCreated = onCreated
    }

    var body: some View {
        NavigationStack {
            Group {
                if onlineHosts.isEmpty {
                    offlineUnavailableState
                } else {
                    formContent
                }
            }
            .navigationTitle("新建托管任务")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                    .disabled(isCreating)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            syncInitialSelection()
        }
        .onChange(of: selectedHostId) { _, _ in
            resetBrowserAndSyncRoot()
        }
    }

    private var onlineHosts: [PairedHostRecord] {
        appStore.onlineHosts
    }

    private var activeHost: PairedHostRecord? {
        onlineHosts.first { $0.hostId == selectedHostId } ?? onlineHosts.first
    }

    private var availableRoots: [String] {
        guard let host = activeHost else { return [] }
        return appStore.allowedRoots(for: host.hostId)
    }

    private var canCreate: Bool {
        if isCreating || activeHost == nil {
            return false
        }
        return isScratchpad || !selectedPath.isEmpty
    }

    private var offlineUnavailableState: some View {
        VStack(spacing: PipiSpacing.large) {
            ContentUnavailableView {
                Label("暂无在线主机", systemImage: "wifi.slash")
            } description: {
                Text("请确认电脑已开机且 pipid 正在运行，然后前往主机管理触发重连。")
            } actions: {
                Button("查看主机状态", action: onOpenHosts)
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
            }
        }
        .padding(PipiSpacing.large)
    }

    private var formContent: some View {
        Form {
            Section {
                Picker("会话类型", selection: $isScratchpad) {
                    Text("项目目录").tag(false)
                    Text("随手聊").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(isCreating)
            }

            if onlineHosts.count >= 2 {
                Section("目标在线主机") {
                    Picker("主机", selection: $selectedHostId) {
                        ForEach(onlineHosts) { host in
                            Text(host.hostName).tag(host.hostId)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            }

            if isScratchpad {
                scratchpadInfoSection
            } else {
                RemoteDirectoryBrowserSection(
                    availableRoots: availableRoots,
                    selectedPath: $selectedPath,
                    browsingPath: browsingPath,
                    listing: directoryListing,
                    isLoading: isLoadingDir,
                    errorMessage: dirErrorMessage,
                    isDisabled: isCreating,
                    onSelectRoot: { root in
                        selectedPath = root
                        errorMessage = nil
                    },
                    onBrowsePath: { path in
                        loadDirectory(path: path)
                    },
                    onGoUp: handleGoUp,
                    onRetry: {
                        if let browsingPath {
                            loadDirectory(path: browsingPath)
                        }
                    }
                )
            }

            Section("任务标题（可选）") {
                TextField(
                    isScratchpad ? "例如：对比 SQLite 与内存缓存方案" : "例如：梳理登录模块并发风险",
                    text: $titleDraft
                )
                .disabled(isCreating)
            }

            Section {
                Toggle(isOn: $isPlanOnly) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Plan-Only 安全模式")
                        Text("仅只读分析代码并输出计划，禁止改文件与执行命令")
                            .font(PipiTypography.caption)
                            .foregroundStyle(PipiColor.textSecondary)
                    }
                }
                .disabled(isCreating)
            } footer: {
                Text("默认值跟随「设置 → 审批与交互习惯」。")
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.semanticDanger)
                }
            }

            Section {
                Button {
                    submitCreate()
                } label: {
                    HStack {
                        Spacer()
                        if isCreating {
                            ProgressView()
                                .padding(.trailing, PipiSpacing.small)
                            Text("正在创建会话…")
                        } else if let host = activeHost {
                            Text(isScratchpad ? "在 \(host.hostName) 开启随手聊" : "在 \(host.hostName) 创建并进入对话")
                                .fontWeight(.semibold)
                        }
                        Spacer()
                    }
                }
                .disabled(!canCreate)
            }
        }
    }

    private var scratchpadInfoSection: some View {
        Section {
            HStack(alignment: .top, spacing: PipiSpacing.medium) {
                Image(systemName: "sparkles")
                    .font(.title3)
                    .foregroundStyle(PipiColor.accent)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 4) {
                    Text("无项目临时会话（Scratchpad）")
                        .font(PipiTypography.secondary.weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)
                    Text("宿主机将分配独立隔离的临时目录，不读取任何项目仓库上下文，适合头脑风暴、方案讨论与快速问答。")
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineSpacing(3)
                }
            }
            .padding(.vertical, PipiSpacing.xSmall)
        }
    }

    private func syncInitialSelection() {
        if let presetHostId = preset?.hostId,
           onlineHosts.contains(where: { $0.hostId == presetHostId }) {
            selectedHostId = presetHostId
        } else if let filterId = appStore.selectedHostFilterId,
                  onlineHosts.contains(where: { $0.hostId == filterId }) {
            selectedHostId = filterId
        } else if let first = onlineHosts.first {
            selectedHostId = first.hostId
        }

        isScratchpad = preset?.isScratchpad ?? false
        isPlanOnly = appStore.preferences.defaultPlanOnly

        if let initialCwd = preset?.initialCwd, !initialCwd.isEmpty {
            selectedPath = initialCwd
            if !availableRoots.contains(initialCwd) {
                browsingPath = initialCwd
                loadDirectory(path: initialCwd)
            }
        } else {
            selectedPath = availableRoots.first ?? ""
        }
    }

    private func resetBrowserAndSyncRoot() {
        browseRequestId = UUID()
        browsingPath = nil
        directoryListing = nil
        isLoadingDir = false
        dirErrorMessage = nil
        errorMessage = nil

        let roots = availableRoots
        if !WorkspaceSnapshot.isPath(selectedPath, withinAllowedRoots: roots) {
            selectedPath = roots.first ?? ""
        }
    }

    private func handleGoUp() {
        if let listing = directoryListing, listing.canGoUp, let parent = listing.parentPath {
            loadDirectory(path: parent)
        } else {
            browseRequestId = UUID()
            browsingPath = nil
            directoryListing = nil
            isLoadingDir = false
            dirErrorMessage = nil
            if let first = availableRoots.first,
               !WorkspaceSnapshot.isPath(selectedPath, withinAllowedRoots: availableRoots) {
                selectedPath = first
            }
        }
    }

    private func loadDirectory(path: String) {
        guard let host = activeHost else { return }
        let requestId = UUID()
        browseRequestId = requestId
        browsingPath = path
        selectedPath = path
        isLoadingDir = true
        dirErrorMessage = nil
        errorMessage = nil

        let hostId = host.hostId
        Task {
            do {
                let response = try await appStore.listDirectory(hostId: hostId, path: path)
                guard browseRequestId == requestId else { return }
                directoryListing = response
                browsingPath = response.path
                selectedPath = response.path
                isLoadingDir = false
            } catch {
                guard browseRequestId == requestId else { return }
                dirErrorMessage = error.localizedDescription
                isLoadingDir = false
            }
        }
    }

    private func submitCreate() {
        guard let host = activeHost else { return }
        guard isScratchpad || !selectedPath.isEmpty else { return }
        isCreating = true
        errorMessage = nil
        let targetHostId = host.hostId
        let targetCwd = isScratchpad ? "" : selectedPath
        let title = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let scratchpadFlag = isScratchpad

        Task {
            do {
                let key = try await appStore.createSession(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    title: title.isEmpty ? nil : title,
                    mode: isPlanOnly ? .planOnly : .normal,
                    scratchpad: scratchpadFlag
                )
                isCreating = false
                onCreated(key)
            } catch {
                isCreating = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

#Preview("新建任务 - 多机（浅色）") {
    CreateSessionSheet(onOpenHosts: {}, onCreated: { _ in })
        .environment(AppStore.preview(withSampleHosts: true))
}
