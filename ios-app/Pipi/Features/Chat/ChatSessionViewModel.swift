import Foundation
import PipiProtocol
import PipiRuntime

/// 会话级细粒度 `@Observable` 切片视图模型（隔绝其他主机与后台会话的高频刷新扇出）。
@Observable
@MainActor
final class ChatSessionViewModel {
    let sessionKey: SessionKey

    private(set) var summary: SessionSummary?
    private(set) var streamState: SessionStreamState
    private(set) var pendingReview: PendingReviewItem?
    private(set) var pendingUIRequest: PendingUIRequestItem?
    private(set) var isHostOnline = false
    private(set) var hostName = ""
    /// 外置会话消息折叠/展开态（跨 `UICollectionView` Cell 复用与子页 Push/Pop 持久保留）。
    var transcriptExpansion = ChatTranscriptExpansionState()

    init(sessionKey: SessionKey) {
        self.sessionKey = sessionKey
        streamState = SessionStreamState(key: sessionKey)
    }

    func toggleThinking(_ entryId: String) {
        transcriptExpansion.toggleThinking(entryId)
    }

    func toggleToolEntry(_ entryId: String, singleToolId: String?, defaultExpanded: Bool) {
        transcriptExpansion.toggleToolEntry(
            entryId,
            singleToolId: singleToolId,
            defaultExpanded: defaultExpanded
        )
    }

    func toggleToolStep(_ toolId: String) {
        transcriptExpansion.toggleToolStep(toolId)
    }

    func showFullToolOutput(for toolId: String) {
        transcriptExpansion.showFullOutput(for: toolId)
    }

    func sync(from appStore: AppStore) {
        let nextSummary = appStore.workspace.sessionsByKey[sessionKey]
        if summary != nextSummary {
            summary = nextSummary
        }

        let nextStream = appStore.workspace.streamsByKey[sessionKey] ?? SessionStreamState(key: sessionKey)
        if streamState != nextStream {
            streamState = nextStream
        }

        let nextReview = appStore.workspace.pendingReview(for: sessionKey)
        if pendingReview != nextReview {
            pendingReview = nextReview
        }

        let nextUIRequest = appStore.workspace.pendingUIRequest(for: sessionKey)
        if pendingUIRequest != nextUIRequest {
            pendingUIRequest = nextUIRequest
        }

        let nextOnline = appStore.runtimeByHostId[sessionKey.hostId]?.isOnline ?? false
        if isHostOnline != nextOnline {
            isHostOnline = nextOnline
        }

        let nextHostName = appStore.hostName(for: sessionKey.hostId)
        if hostName != nextHostName {
            hostName = nextHostName
        }
    }
}

@MainActor
final class WeakChatViewModelBox {
    weak var value: ChatSessionViewModel?

    init(_ value: ChatSessionViewModel) {
        self.value = value
    }
}
