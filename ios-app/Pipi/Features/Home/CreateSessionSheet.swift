import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 新建托管任务 Sheet（支持多机动态切换在线主机与白名单目录 `allowed_roots` 选择）。
struct CreateSessionSheet: View {
    @Environment(AppStore.self) private var appStore
    @Environment(\.dismiss) private var dismiss

    let onOpenHosts: () -> Void
    let onCreated: (SessionKey) -> Void

    @State private var selectedHostId = ""
    @State private var selectedRoot = ""
    @State private var titleDraft = ""
    @State private var isPlanOnly = true
    @State private var isCreating = false
    @State private var errorMessage: String?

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
            syncRootSelectionForSelectedHost()
        }
    }

    private var onlineHosts: [PairedHostRecord] {
        appStore.onlineHosts
    }

    private var activeHost: PairedHostRecord? {
        onlineHosts.first { $0.hostId == selectedHostId } ?? onlineHosts.first
    }

    private struct AllowedRootOption: Identifiable {
        let id: String
        let path: String
    }

    private var availableRoots: [String] {
        guard let host = activeHost else { return [] }
        return appStore.allowedRoots(for: host.hostId)
    }

    private var availableRootOptions: [AllowedRootOption] {
        availableRoots.map { AllowedRootOption(id: $0, path: $0) }
    }

    private var canCreate: Bool {
        !isCreating && activeHost != nil && !selectedRoot.isEmpty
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

            Section {
                if availableRoots.isEmpty {
                    VStack(alignment: .leading, spacing: PipiSpacing.small) {
                        Text("尚未同步到可用的白名单目录")
                            .font(PipiTypography.secondary.weight(.semibold))
                            .foregroundStyle(PipiColor.textPrimary)
                        Text("请检查宿主机 ~/.config/pipi/config.toml 中的 allowed_roots 配置，或等待主机握手完成。")
                            .font(PipiTypography.caption)
                            .foregroundStyle(PipiColor.textSecondary)
                    }
                    .padding(.vertical, PipiSpacing.xSmall)
                } else {
                    ForEach(availableRootOptions) { option in
                        let root = option.path
                        Button {
                            selectedRoot = root
                            errorMessage = nil
                        } label: {
                            HStack(spacing: PipiSpacing.medium) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(URL(fileURLWithPath: root).lastPathComponent)
                                        .font(PipiTypography.secondary.weight(.semibold))
                                        .foregroundStyle(PipiColor.textPrimary)
                                    Text(HomeFormatters.compactPath(root))
                                        .font(PipiTypography.codeBlock)
                                        .foregroundStyle(PipiColor.textSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                if selectedRoot == root {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(PipiColor.accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                Text("白名单项目目录（allowed_roots）")
            }

            Section("任务标题（可选）") {
                TextField("例如：梳理登录模块并发风险", text: $titleDraft)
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
                            Text("在 \(host.hostName) 创建并进入对话")
                                .fontWeight(.semibold)
                        }
                        Spacer()
                    }
                }
                .disabled(!canCreate)
            }
        }
    }

    private func syncInitialSelection() {
        if let filterId = appStore.selectedHostFilterId,
           onlineHosts.contains(where: { $0.hostId == filterId }) {
            selectedHostId = filterId
        } else if let first = onlineHosts.first {
            selectedHostId = first.hostId
        }
        isPlanOnly = appStore.preferences.defaultPlanOnly
        syncRootSelectionForSelectedHost()
    }

    private func syncRootSelectionForSelectedHost() {
        let roots = availableRoots
        if !roots.contains(selectedRoot) {
            selectedRoot = roots.first ?? ""
        }
        errorMessage = nil
    }

    private func submitCreate() {
        guard let host = activeHost, !selectedRoot.isEmpty else { return }
        isCreating = true
        errorMessage = nil
        let targetHostId = host.hostId
        let targetRoot = selectedRoot
        let title = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)

        Task {
            do {
                let key = try await appStore.createSession(
                    hostId: targetHostId,
                    cwd: targetRoot,
                    title: title.isEmpty ? nil : title,
                    mode: isPlanOnly ? .planOnly : .normal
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
