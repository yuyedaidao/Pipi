import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

struct InteractionSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let item: Interaction
    let workspace: HostWorkspace
    @State private var input = ""
    @State private var sending = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(item.payload.title).font(.headline)
                    if !item.payload.message.isEmpty { Text(item.payload.message) }
                    HStack {
                        Text("剩余时间")
                        Spacer()
                        Text(item.deadline, style: .timer).monospacedDigit()
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    switch item.payload.kind {
                    case "confirm":
                        Button("确认") { answer(.bool(true)) }
                        Button("拒绝", role: .destructive) { answer(.bool(false)) }
                    case "select":
                        ForEach(item.payload.options) { option in
                            Button {
                                answer(.string(option.id))
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(option.label)
                                    if let detail = option.description {
                                        Text(detail).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    default:
                        TextField("输入回复", text: $input, axis: .vertical)
                        Button("提交") { answer(.string(input)) }
                    }
                    Button("取消请求", role: .destructive) { answer(nil) }
                }
                .disabled(sending || !workspace.ready)
                if !workspace.ready { Text("主机离线，请重连后回复。") }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(store.hostName(workspace.hostId))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("稍后处理") { dismiss() }.disabled(sending)
            }
        }
        .onAppear { input = item.payload.defaultValue?.stringValue ?? "" }
        .onChange(of: workspace.interactions) { _, items in
            if !items.contains(item) { dismiss() }
        }
        .interactiveDismissDisabled(sending)
        .presentationDetents([.medium, .large])
    }

    private func answer(_ value: JSONValue?) {
        sending = true
        Task {
            defer { sending = false }
            do {
                try await workspace.answer(item, value: value)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
