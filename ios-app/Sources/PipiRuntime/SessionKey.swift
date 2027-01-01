import Foundation
import PipiProtocol

/// 按 `(hostId, sessionId)` 严格隔离的跨主机唯一会话标识。
public struct SessionKey: Sendable, Hashable, Codable {
    public let hostId: String
    public let sessionId: String

    public init(hostId: String, sessionId: String) {
        self.hostId = hostId
        self.sessionId = sessionId
    }
}

/// 按 `(hostId, reviewId)` 严格隔离的跨主机唯一 Plannotator 审阅标识。
public struct ReviewKey: Sendable, Hashable, Codable {
    public let hostId: String
    public let reviewId: String

    public init(hostId: String, reviewId: String) {
        self.hostId = hostId
        self.reviewId = reviewId
    }
}

/// 最近一次收到 `plannotator.closed` 的事件记录（供 `PlanReviewView` 触发触觉反馈并自动返回）。
public struct ClosedReviewEvent: Sendable, Equatable {
    public let hostId: String
    public let reviewId: String
    public let closedAt: Int64

    public init(hostId: String, reviewId: String, closedAt: Int64) {
        self.hostId = hostId
        self.reviewId = reviewId
        self.closedAt = closedAt
    }
}

/// 宿主机握手成功后回报的能力与白名单目录快照（源自 `host.status`）。
public struct HostCapabilities: Sendable, Equatable {
    public let hostId: String
    public let hostName: String
    public let allowedRoots: [String]
    public let providers: [String]
    public let plannotatorAvailable: Bool
    public let sleepPrevented: Bool
    public let updatedAtMs: Int64

    public init(payload: HostStatusPayload, updatedAtMs: Int64) {
        hostId = payload.hostId
        hostName = payload.hostName
        allowedRoots = payload.allowedRoots
        providers = payload.providers
        plannotatorAvailable = payload.plannotatorAvailable
        sleepPrevented = payload.sleepPrevented
        self.updatedAtMs = updatedAtMs
    }
}

/// 跨主机聚合的待审 Plannotator 项（同时覆盖独立审批 `sessionId == nil` 与会话关联审批）。
public struct PendingReviewItem: Sendable, Equatable, Identifiable {
    public var id: String {
        "\(hostId)::\(review.reviewId)"
    }

    public let hostId: String
    public let hostName: String
    public let review: PlannotatorOpenedPayload

    public var isStandalone: Bool {
        review.isStandalone
    }

    public var linkedSessionKey: SessionKey? {
        guard let sessionId = review.sessionId else { return nil }
        return SessionKey(hostId: hostId, sessionId: sessionId)
    }

    public var projectDisplayName: String {
        let trimmedTarget = review.target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty else {
            return review.title
        }
        let url = URL(fileURLWithPath: trimmedTarget)
        let last = url.lastPathComponent
        if last.hasSuffix(".md") {
            let parent = url.deletingLastPathComponent().lastPathComponent
            if !parent.isEmpty, parent != "/" {
                return parent
            }
        }
        return last.isEmpty ? review.title : last
    }

    public init(hostId: String, hostName: String, review: PlannotatorOpenedPayload) {
        self.hostId = hostId
        self.hostName = hostName
        self.review = review
    }
}

/// 跨主机聚合的阻塞型 `session.ui_request` 交互项（严格绑定原始 `hostId`、`sessionId`、`requestId`）。
public struct PendingUIRequestItem: Sendable, Equatable, Identifiable {
    public var id: String {
        "\(hostId)::\(sessionId)::\(request.requestId)"
    }

    public var sessionKey: SessionKey {
        SessionKey(hostId: hostId, sessionId: sessionId)
    }

    public let hostId: String
    public let hostName: String
    public let sessionId: String
    public let projectName: String
    public let request: SessionUIRequestPayload
    public let receivedAtMs: Int64

    /// 绝对过期时间戳（毫秒）；若 `timeoutMs <= 0` 则视为无本地倒计时上限。
    public var expiresAtMs: Int64? {
        guard request.timeoutMs > 0 else { return nil }
        return receivedAtMs &+ request.timeoutMs
    }

    public func isExpired(at nowMs: Int64) -> Bool {
        guard let expiresAtMs else { return false }
        return nowMs >= expiresAtMs
    }

    public func remainingSeconds(at nowMs: Int64) -> Int? {
        guard let expiresAtMs else { return nil }
        let remainingMs = max(0, expiresAtMs - nowMs)
        return Int((remainingMs + 999) / 1000)
    }

    public init(
        hostId: String,
        hostName: String,
        sessionId: String,
        projectName: String,
        request: SessionUIRequestPayload,
        receivedAtMs: Int64
    ) {
        self.hostId = hostId
        self.hostName = hostName
        self.sessionId = sessionId
        self.projectName = projectName
        self.request = request
        self.receivedAtMs = receivedAtMs
    }
}

/// 工作台顶部「待审批与交互快捷栏」统一聚合条目（始终跨主机聚合，不受会话主机筛选芯片影响）。
public enum PendingActionItem: Sendable, Equatable, Identifiable {
    case review(PendingReviewItem)
    case uiRequest(PendingUIRequestItem)

    public var id: String {
        switch self {
        case let .review(item):
            return "review::\(item.id)"
        case let .uiRequest(item):
            return "ui::\(item.id)"
        }
    }

    public var sortPriority: Int {
        switch self {
        case let .review(item):
            return item.isStandalone ? 0 : 1
        case .uiRequest:
            return 2
        }
    }

    public var timestampMs: Int64 {
        switch self {
        case let .review(item):
            return item.review.openedAt
        case let .uiRequest(item):
            return item.receivedAtMs
        }
    }
}

/// 工作台首页展示的单条活跃会话摘要（带所属主机归属与最新文本预览）。
public struct WorkspaceSessionItem: Sendable, Equatable, Identifiable {
    public var id: String {
        "\(hostId)::\(summary.sessionId)"
    }

    public var key: SessionKey {
        SessionKey(hostId: hostId, sessionId: summary.sessionId)
    }

    public let hostId: String
    public let hostName: String
    public let summary: SessionSummary
    public let lastSnippet: String?
    public let firstUserPromptTitle: String?
    public let hasPendingReview: Bool
    public let hasPendingUIRequest: Bool

    public init(
        hostId: String,
        hostName: String,
        summary: SessionSummary,
        lastSnippet: String? = nil,
        firstUserPromptTitle: String? = nil,
        hasPendingReview: Bool = false,
        hasPendingUIRequest: Bool = false
    ) {
        self.hostId = hostId
        self.hostName = hostName
        self.summary = summary
        self.lastSnippet = lastSnippet
        self.firstUserPromptTitle = firstUserPromptTitle
        self.hasPendingReview = hasPendingReview
        self.hasPendingUIRequest = hasPendingUIRequest
    }

    /// 统一解析会话列表行标题：显式/派生标题 > 内存流首条用户提问（兼容旧版宿主机）> 空会话占位（绝不重复项目名）。
    public func displayTitle(isScratchpadGroup: Bool) -> String {
        let title = summary.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = summary.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDefaultTitle = title.isEmpty
            || (!project.isEmpty && title == project)
            || (isScratchpadGroup && (title == "Scratchpad" || title == "随手聊" || title == "随手聊会话"))
        if !isDefaultTitle {
            return title
        }
        if let firstPrompt = firstUserPromptTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !firstPrompt.isEmpty {
            return firstPrompt
        }
        return isScratchpadGroup ? "随手聊会话" : "新会话"
    }
}

/// `WorkspaceCoordinator` 对外发布的不可变工作台状态快照（供 `@Observable @MainActor AppStore` 消费）。
public struct WorkspaceSnapshot: Sendable, Equatable {
    public var capabilitiesByHostId: [String: HostCapabilities]
    public var sessionsByKey: [SessionKey: SessionSummary]
    public var hostNameById: [String: String]
    public var pendingReviews: [PendingReviewItem]
    public var pendingUIRequests: [PendingUIRequestItem]
    public var streamsByKey: [SessionKey: SessionStreamState]
    public var attachedSessionKey: SessionKey?
    public var lastClosedReview: ClosedReviewEvent?

    public static let empty = WorkspaceSnapshot(
        capabilitiesByHostId: [:],
        sessionsByKey: [:],
        hostNameById: [:],
        pendingReviews: [],
        pendingUIRequests: [],
        streamsByKey: [:],
        attachedSessionKey: nil,
        lastClosedReview: nil
    )

    public init(
        capabilitiesByHostId: [String: HostCapabilities],
        sessionsByKey: [SessionKey: SessionSummary],
        hostNameById: [String: String],
        pendingReviews: [PendingReviewItem],
        pendingUIRequests: [PendingUIRequestItem],
        streamsByKey: [SessionKey: SessionStreamState],
        attachedSessionKey: SessionKey?,
        lastClosedReview: ClosedReviewEvent? = nil
    ) {
        self.capabilitiesByHostId = capabilitiesByHostId
        self.sessionsByKey = sessionsByKey
        self.hostNameById = hostNameById
        self.pendingReviews = pendingReviews
        self.pendingUIRequests = pendingUIRequests
        self.streamsByKey = streamsByKey
        self.attachedSessionKey = attachedSessionKey
        self.lastClosedReview = lastClosedReview
    }

    /// 跨主机聚合的全部待审与阻塞交互项（独立审批优先，按时间倒序）。
    public var allPendingActions: [PendingActionItem] {
        let items: [PendingActionItem] = pendingReviews.map { .review($0) }
            + pendingUIRequests.map { .uiRequest($0) }
        return items.sorted { lhs, rhs in
            if lhs.sortPriority != rhs.sortPriority {
                return lhs.sortPriority < rhs.sortPriority
            }
            if lhs.timestampMs != rhs.timestampMs {
                return lhs.timestampMs > rhs.timestampMs
            }
            return lhs.id < rhs.id
        }
    }

    /// 返回按 `hostId` 筛选的待审与阻塞交互项。
    public func pendingActions(for hostId: String) -> [PendingActionItem] {
        allPendingActions.filter { action in
            switch action {
            case let .review(item):
                return item.hostId == hostId
            case let .uiRequest(item):
                return item.hostId == hostId
            }
        }
    }

    /// 返回按最近活跃时间倒排的会话列表；可按 `hostId` 筛选（`nil` 表示全部主机）。
    public func sortedSessions(
        filteredByHostId hostId: String? = nil,
        includeClosed: Bool = true
    ) -> [WorkspaceSessionItem] {
        let reviewSessionKeys = Set(pendingReviews.compactMap(\.linkedSessionKey))
        let uiSessionKeys = Set(pendingUIRequests.map(\.sessionKey))

        let items: [WorkspaceSessionItem] = sessionsByKey.compactMap { key, summary in
            if !includeClosed, summary.state == .closed {
                return nil
            }
            if let hostId, key.hostId != hostId {
                return nil
            }
            let hostName = hostNameById[key.hostId] ?? capabilitiesByHostId[key.hostId]?.hostName ?? key.hostId
            let stream = streamsByKey[key]
            let snippet = stream?.latestPreviewSnippet
            let firstPromptTitle = stream?.firstUserTitleSnippet
            return WorkspaceSessionItem(
                hostId: key.hostId,
                hostName: hostName,
                summary: summary,
                lastSnippet: snippet,
                firstUserPromptTitle: firstPromptTitle,
                hasPendingReview: summary.pendingReviewId != nil || reviewSessionKeys.contains(key),
                hasPendingUIRequest: summary.pendingUIRequestId != nil || uiSessionKeys.contains(key)
            )
        }

        return items.sorted { lhs, rhs in
            if lhs.summary.updatedAt != rhs.summary.updatedAt {
                return lhs.summary.updatedAt > rhs.summary.updatedAt
            }
            return lhs.id < rhs.id
        }
    }

    /// 查找指定会话关联的活跃 Plannotator 待审项。
    public func pendingReview(for key: SessionKey) -> PendingReviewItem? {
        pendingReviews.first { $0.linkedSessionKey == key }
    }

    /// 查找指定会话活跃的阻塞型 UI 请求。
    public func pendingUIRequest(for key: SessionKey) -> PendingUIRequestItem? {
        pendingUIRequests.first { $0.sessionKey == key }
    }
}
