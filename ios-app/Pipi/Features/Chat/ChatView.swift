import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

struct ChatView: View {
    @Environment(AppStore.self) private var store
    let workspace: HostWorkspace
    let session: SessionStream
    @State private var following = true
    @State private var presented: Interaction?
    private var interaction: Interaction? { workspace.interactions.first { $0.key == session.key } }
    private var text: String { store.drafts[session.key] ?? "" }
    @State private var sending = false
    @State private var problem: String?

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(session.messages) { message in
                        MessageRow(message: message, expanded: store.preferences.toolCardDefaultState == .expanded)
                            .equatable()
                    }
                    if session.running {
                        ProgressView("正在执行").font(.caption)
                    }
                }
                .padding()
                .frame(maxWidth: PipiSpacing.maxReadableWidth)
                Color.clear.frame(height: 1).id("bottom")
            }
            .scrollDismissesKeyboard(.interactively)
            .onScrollPhaseChange { _, phase, context in
                if phase == .interacting {
                    following = false
                } else if phase == .idle, !following {
                    let geometry = context.geometry
                    following = geometry.visibleRect.maxY >= geometry.contentSize.height - 4
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, _ in
                if following { reader.scrollTo("bottom", anchor: .bottom) }
            }
            // 浮钮不能改变输入区高度，否则拖动时会反复触发滚动布局。
            .overlay(alignment: .bottom) {
                if !following {
                    Button("回到底部", systemImage: "arrow.down") {
                        following = true
                        reader.scrollTo("bottom", anchor: .bottom)
                    }
                    .labelStyle(.iconOnly).buttonStyle(.glass).buttonBorderShape(.circle)
                    .padding(.bottom, 8)
                }
            }
        }
        .overlay {
            if session.messages.isEmpty, !session.running {
                if let summary = session.summary {
                    ContentUnavailableView("开始对话", systemImage: "bubble.left", description: Text(summary.cwd))
                } else {
                    ContentUnavailableView("本机草稿", systemImage: "square.and.pencil",
                                           description: Text("原会话不可用时，可以复制草稿到新会话。"))
                }
            }
        }
        .safeAreaInset(edge: .top) {
            if let interaction {
                Button("待回复 · \(interaction.payload.title)") { presented = interaction }
                    .buttonStyle(.glass)
            }
            if let plan = workspace.pendingReviews.first(where: { $0.sessionId == session.key.sessionId }) {
                Label("计划待审批 · \(plan.title)", systemImage: "doc.text")
                    .font(.subheadline).lineLimit(1).padding(10).pipiGlass(interactive: false)
            }
        }
        .onChange(of: interaction, initial: true) { _, item in presented = item }
        .sheet(item: $presented) { item in InteractionSheet(item: item, workspace: workspace) }
        .safeAreaInset(edge: .bottom) { composer }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 2) {
                    Text(session.summary?.projectName ?? "会话").font(.headline)
                    HStack(spacing: 5) {
                        Text(store.hostName(workspace.hostId))
                        if let usage = session.summary?.usage {
                            Text("上下文 \(usage.percent, specifier: "%.0f")%")
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                }.lineLimit(1)
            }
            if session.running {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("中止", systemImage: "stop.fill", role: .destructive) {
                        Task {
                            do { try await workspace.abort(session) } catch { problem = error.localizedDescription }
                        }
                    }
                    .tint(.red).disabled(!workspace.ready)
                }
            }
        }
        .task { await workspace.open(session) }
        .onDisappear {
            store.flushDrafts()
            Task { await workspace.close(session) }
        }
    }

    private var composer: some View {
        VStack(spacing: 8) {
            if !workspace.ready {
                HStack {
                    Text("离线 · 草稿保存在本机")
                    if let date = store.runtimeByHostId[workspace.hostId]?.lastSeenAt {
                        Text("上次在线 \(Date(timeIntervalSince1970: Double(date) / 1000), style: .relative)前")
                    }
                    Button("重试") { Task { await store.reconnectHost(hostId: workspace.hostId) } }
                }.font(.caption)
            } else if session.summary == nil {
                Text("会话暂不可用，草稿仅保留在本机").font(.caption)
            } else if let problem = problem ?? workspace.issue {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
            HStack(alignment: .bottom) {
                TextField(session.running ? "插话纠偏" : "发送指令", text: Binding(
                    get: { text }, set: { store.saveDraft($0, for: session.key) }
                ), axis: .vertical)
                    .lineLimit(1...6)
                    .padding(.leading, 14)
                    .padding(.vertical, 11)
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 34)).frame(width: 44, height: 44)
                }
                .accessibilityLabel(session.running ? "插话" : "发送")
                .disabled(sending || !workspace.ready || session.summary == nil ||
                          text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(4)
            .pipiGlass(in: .rect(cornerRadius: 26), interactive: false)
        }
        .frame(maxWidth: PipiSpacing.maxReadableWidth)
        .padding(.horizontal)
        .padding(.bottom, 6)
    }

    private func send() {
        let submitted = text
        sending = true
        problem = nil
        Task {
            defer { sending = false }
            do {
                try await workspace.send(submitted, to: session)
                if text == submitted { store.saveDraft("", for: session.key, immediately: true) }
            } catch {
                store.flushDrafts()
                problem = error.localizedDescription
            }
        }
    }
}

private struct MessageRow: View, Equatable {
    let message: ChatMessage
    let expanded: Bool
    @State private var override: Bool?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message && lhs.expanded == rhs.expanded
    }

    var body: some View {
        switch message.kind {
        case .user:
            Text(message.text)
                .textSelection(.enabled)
                .padding(12)
                .background(PipiColor.bgSurface, in: .rect(cornerRadius: 18))
                .padding(.leading, 38)
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .reply:
            ReplyText(source: message.text).textSelection(.enabled)
        case .notice:
            Text(message.text).font(.callout).foregroundStyle(.secondary)
        case .thinking, .tool:
            let tool = message.kind == .tool
            DisclosureGroup(isExpanded: Binding(get: { override ?? (tool && expanded) }, set: { override = $0 })) {
                Text(message.text).font(tool ? PipiTypography.codeBlock : .callout)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label(tool ? message.name : "思考过程", systemImage: tool ? "terminal" : "ellipsis.bubble")
                    .font(.subheadline)
                    .foregroundStyle(message.succeeded == false ? Color.red : Color.secondary)
            }
            .padding(10)
            .background(PipiColor.bgSurface, in: .rect(cornerRadius: 14))
        }
    }
}
