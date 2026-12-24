import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

extension AppStore {
    var visibleSessions: [SessionStream] {
        workspaces.values.flatMap { $0.sessions.values }.filter {
            (filterHost == nil || $0.key.hostId == filterHost) && ($0.summary != nil || drafts[$0.key] != nil)
        }
            .sorted { ($0.summary?.updatedAt ?? 0) > ($1.summary?.updatedAt ?? 0) }
    }

    var selectedWorkspace: HostWorkspace? {
        if let filterHost, let workspace = workspaces[filterHost], workspace.ready { return workspace }
        return availableHosts.first.flatMap { workspaces[$0.hostId] }
    }

    func hostName(_ id: String) -> String {
        hosts.first { $0.hostId == id }?.hostName ?? "未知主机"
    }

    var availableHosts: [PairedHostRecord] {
        hosts.filter { workspaces[$0.hostId]?.ready == true }
    }
}

struct SessionsList: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        if store.hosts.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    chip("全部", id: nil)
                    ForEach(store.hosts) { host in chip(host.hostName, id: host.hostId) }
                }
            }
        }
        LazyVStack(alignment: .leading, spacing: 0) {
            Text("活跃会话").font(PipiTypography.heading2).padding(.bottom, 8)
            let sessions = store.visibleSessions
            if sessions.isEmpty {
                ContentUnavailableView("暂无活跃会话", systemImage: "bubble.left.and.bubble.right",
                                       description: Text("新建任务，选择电脑上的项目目录。"))
            }
            ForEach(sessions, id: \.key) { session in
                let summary = session.summary
                let hasDraft = store.drafts[session.key] != nil
                NavigationLink(value: AppRoute.chat(session.key)) {
                    HStack(spacing: 12) {
                        Image(systemName: "folder").foregroundStyle(PipiColor.accent)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(title(summary))
                                .font(.headline).lineLimit(1)
                            HStack(spacing: 5) {
                                if hasDraft { Text("草稿").foregroundStyle(PipiColor.semanticPending) }
                                if store.hosts.count > 1 { Text(store.hostName(session.key.hostId)) }
                                if let summary { Text(summary.cwd).truncationMode(.middle) }
                            }
                            .lineLimit(1).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 5) {
                            Text(summary.map { stateLabel($0.state) } ?? "仅本机")
                                .foregroundStyle(summary?.state == .running ? Color.green : Color.secondary)
                            if let summary {
                                Text(Date(timeIntervalSince1970: Double(summary.updatedAt) / 1000), style: .relative)
                                    .foregroundStyle(.secondary)
                            }
                        }.font(.caption)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 16)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                Divider()
            }
        }
    }

    private func chip(_ title: String, id: String?) -> some View {
        Button(title) { store.filterHost = id }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(store.filterHost == id ? PipiColor.accent : .secondary)
            .accessibilityAddTraits(store.filterHost == id ? .isSelected : [])
    }

    private func title(_ summary: SessionSummary?) -> String {
        guard let summary else { return "离线草稿" }
        return summary.title.isEmpty ? summary.projectName : summary.title
    }

    private func stateLabel(_ state: SessionState) -> String {
        switch state {
        case .idle: "空闲"
        case .running: "运行中"
        case .waitingReview: "待审批"
        case .waitingUI: "待回复"
        case .error: "出错"
        case .closed: "已关闭"
        }
    }
}

struct NewTaskSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var host: String?
    @State private var selected: String?
    @State private var submitting = false
    @State private var error: String?
    let created: (SessionKey) -> Void

    private var workspace: HostWorkspace? {
        if let host { return store.workspaces[host] }
        return store.selectedWorkspace
    }

    var body: some View {
        NavigationStack {
            Form {
                if store.hosts.count > 1, !store.availableHosts.isEmpty {
                    Picker("在线主机", selection: Binding(get: { workspace?.hostId ?? "" }, set: { host = $0 })) {
                        ForEach(store.availableHosts) { Text($0.hostName).tag($0.hostId) }
                    }
                }
                if let workspace, workspace.ready, !workspace.roots.isEmpty {
                    Section("项目目录") {
                        ForEach(workspace.roots, id: \.description) { root in
                            Button {
                                selected = root
                            } label: {
                                HStack {
                                    Label(root, systemImage: "folder").foregroundStyle(.primary)
                                    Spacer()
                                    if selected == root { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                } else {
                    Text(workspace?.ready != true ? "暂无在线主机，请检查电脑和 pipid 连接。" : "没有可选目录，请检查主机的 allowed_roots。")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .disabled(submitting)
            .onChange(of: workspace?.hostId, initial: true) { _, id in
                host = id
                selected = nil
                error = nil
            }
            .onChange(of: store.availableHosts) { _, online in
                if !online.contains(where: { $0.hostId == host }) {
                    selected = nil
                    host = online.first?.hostId
                }
            }
            .navigationTitle("新建任务")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(submitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(submitting ? "创建中" : "创建") {
                        guard let workspace, let selected else { return }
                        submitting = true
                        error = nil
                        Task {
                            defer { submitting = false }
                            do { created(try await workspace.create(cwd: selected).key) } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    }
                    .disabled(submitting || workspace?.roots.contains(selected ?? "") != true)
                }
            }
        }
        .interactiveDismissDisabled(submitting)
        .presentationDetents([.medium, .large])
    }
}
