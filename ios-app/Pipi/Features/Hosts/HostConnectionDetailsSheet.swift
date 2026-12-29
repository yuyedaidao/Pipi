import PipiProtocol
import PipiStorage
import SwiftUI

/// 主机连接诊断详情 Sheet（从 `HostSessionsView` 右上角按钮打开）。
struct HostConnectionDetailsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let host: PairedHostRecord
    let runtime: HostRuntimeStatus

    var body: some View {
        NavigationStack {
            List {
                LabeledContent("连接状态", value: runtime.statusLabel)
                if !runtime.isOnline, let lastSeen = runtime.lastSeenAt ?? host.lastSeenAt {
                    LabeledContent("上次在线", value: HomeFormatters.relativeTime(timestampMs: lastSeen))
                }
                LabeledContent("发送 / 接收 epoch", value: "\(runtime.sendEpoch) / \(runtime.recvEpoch)")
                if let code = runtime.lastRejectedFrameCode {
                    LabeledContent("已拒绝的消息", value: "\(runtime.rejectedFrameCount)")
                    LabeledContent("最近错误代码", value: code.rawValue)
                }
                if let message = runtime.lastErrorMessage, !message.isEmpty {
                    Text(message)
                        .textSelection(.enabled)
                }
            }
            .navigationTitle(host.hostName)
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
    }
}
