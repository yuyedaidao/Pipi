import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 这里始终遍历所有配对主机，列表筛选不应隐藏待办。
struct PendingBar: View {
    @Environment(AppStore.self) private var store
    @State private var selected: Interaction?

    var body: some View {
        ForEach(store.hosts) { host in
            if let workspace = store.workspaces[host.hostId] {
                if let issue = workspace.issue {
                    Button {
                        workspace.issue = nil
                        Task { await store.reconnectHost(hostId: host.hostId) }
                    } label: {
                        Label("\(host.hostName) · \(issue) · 重试", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                }
                ForEach(workspace.interactions) { item in
                    Button { selected = item } label: {
                        banner("待回复", item.payload.title, host.hostName, symbol: "bubble.left.fill")
                    }
                    .sheet(item: selection(for: item)) { interaction in
                        InteractionSheet(item: interaction, workspace: workspace)
                    }
                }
                ForEach(workspace.pendingReviews) { review in
                    if let id = review.sessionId, let stream = workspace.sessions[id] {
                        NavigationLink(value: AppRoute.chat(stream.key)) {
                            banner("计划待审批", review.title, host.hostName)
                        }
                    } else {
                        banner(review.isStandalone ? "独立审批" : "计划待审批", review.title, host.hostName)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func selection(for item: Interaction) -> Binding<Interaction?> {
        Binding(get: { selected == item ? item : nil }, set: { selected = $0 })
    }

    private func banner(_ label: String, _ title: String, _ host: String, symbol: String = "doc.text.fill") -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(PipiColor.semanticPending)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(label) · \(host)").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Text(title).font(.headline).lineLimit(2)
            }
            Spacer()
        }
        .padding(14)
        .background(PipiColor.semanticPending.opacity(0.12), in: .rect(cornerRadius: 16))
    }
}

extension HostWorkspace {
    var pendingReviews: [PlannotatorOpenedPayload] {
        reviews.values.sorted { $0.openedAt > $1.openedAt }
    }
}
