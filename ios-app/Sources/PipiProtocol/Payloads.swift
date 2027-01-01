import Foundation

// MARK: - 全局与响应 Payload

public struct HostHelloPayload: Sendable, Codable, Equatable {
    public let deviceId: String
    public let appVersion: String
    public let platform: String

    public init(deviceId: String, appVersion: String, platform: String = "ios") {
        self.deviceId = deviceId
        self.appVersion = appVersion
        self.platform = platform
    }
}

public struct HostStatusPayload: Sendable, Codable, Equatable {
    public let hostId: String
    public let hostName: String
    public let allowedRoots: [String]
    public let providers: [String]
    public let plannotatorAvailable: Bool
    public let sleepPrevented: Bool

    public init(
        hostId: String,
        hostName: String,
        allowedRoots: [String],
        providers: [String],
        plannotatorAvailable: Bool,
        sleepPrevented: Bool
    ) {
        self.hostId = hostId
        self.hostName = hostName
        self.allowedRoots = allowedRoots
        self.providers = providers
        self.plannotatorAvailable = plannotatorAvailable
        self.sleepPrevented = sleepPrevented
    }
}

public struct AckPayload: Sendable, Codable, Equatable {
    public let replyTo: String
    public let data: JSONValue?

    public init(replyTo: String, data: JSONValue? = nil) {
        self.replyTo = replyTo
        self.data = data
    }
}

public struct ErrorPayload: Sendable, Codable, Equatable {
    public let replyTo: String?
    public let code: PipiErrorCode
    public let message: String
    public let details: [String: JSONValue]?

    public init(
        replyTo: String? = nil,
        code: PipiErrorCode,
        message: String,
        details: [String: JSONValue]? = nil
    ) {
        self.replyTo = replyTo
        self.code = code
        self.message = message
        self.details = details
    }
}

// MARK: - 会话控制与事件 Payload

public struct WorktreeSpec: Sendable, Codable, Equatable {
    public let enabled: Bool
    public let branch: String?

    public init(enabled: Bool = false, branch: String? = nil) {
        self.enabled = enabled
        self.branch = branch
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, branch
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(branch, forKey: .branch)
    }
}

public struct SessionCreatePayload: Sendable, Codable, Equatable {
    public let cwd: String
    public let title: String?
    public let mode: SessionMode?
    public let scratchpad: Bool
    public let worktree: WorktreeSpec?
    public let resumeSessionPath: String?
    public let forceConcurrent: Bool

    public init(
        cwd: String,
        title: String? = nil,
        mode: SessionMode? = .normal,
        scratchpad: Bool = false,
        worktree: WorktreeSpec? = nil,
        resumeSessionPath: String? = nil,
        forceConcurrent: Bool = false
    ) {
        self.cwd = cwd
        self.title = title
        self.mode = mode
        self.scratchpad = scratchpad
        self.worktree = worktree
        self.resumeSessionPath = resumeSessionPath
        self.forceConcurrent = forceConcurrent
    }

    private enum CodingKeys: String, CodingKey {
        case cwd, title, mode, scratchpad, worktree, resumeSessionPath, forceConcurrent
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cwd = try container.decode(String.self, forKey: .cwd)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        mode = try container.decodeIfPresent(SessionMode.self, forKey: .mode)
        scratchpad = try container.decodeIfPresent(Bool.self, forKey: .scratchpad) ?? false
        worktree = try container.decodeIfPresent(WorktreeSpec.self, forKey: .worktree)
        resumeSessionPath = try container.decodeIfPresent(String.self, forKey: .resumeSessionPath)
        forceConcurrent = try container.decode(Bool.self, forKey: .forceConcurrent)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(cwd, forKey: .cwd)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(mode, forKey: .mode)
        if scratchpad {
            try container.encode(scratchpad, forKey: .scratchpad)
        }
        try container.encodeIfPresent(worktree, forKey: .worktree)
        try container.encode(resumeSessionPath, forKey: .resumeSessionPath)
        try container.encode(forceConcurrent, forKey: .forceConcurrent)
    }
}

public struct SessionAttachPayload: Sendable, Codable, Equatable {
    public let lastSeq: UInt64

    public init(lastSeq: UInt64) {
        self.lastSeq = lastSeq
    }
}

public struct SessionGetEventsPayload: Sendable, Codable, Equatable {
    public let beforeSeq: UInt64
    public let limit: Int

    public init(beforeSeq: UInt64, limit: Int) {
        self.beforeSeq = beforeSeq
        self.limit = limit
    }
}

public struct AttachmentRef: Sendable, Codable, Equatable {
    public let id: String
    public let mimeType: String
    public let filename: String

    public init(id: String, mimeType: String, filename: String) {
        self.id = id
        self.mimeType = mimeType
        self.filename = filename
    }
}

public struct SessionPromptPayload: Sendable, Codable, Equatable {
    public let text: String
    public let attachments: [AttachmentRef]

    public init(text: String, attachments: [AttachmentRef] = []) {
        self.text = text
        self.attachments = attachments
    }
}

public struct SessionSteerPayload: Sendable, Codable, Equatable {
    public let text: String

    public init(text: String) {
        self.text = text
    }
}

public struct SessionFollowUpPayload: Sendable, Codable, Equatable {
    public let text: String

    public init(text: String) {
        self.text = text
    }
}

public struct SessionClosePayload: Sendable, Codable, Equatable {
    public let cleanupWorktree: Bool

    public init(cleanupWorktree: Bool = false) {
        self.cleanupWorktree = cleanupWorktree
    }
}

public struct UIOption: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let description: String?

    public init(id: String, label: String, description: String? = nil) {
        self.id = id
        self.label = label
        self.description = description
    }
}

public struct SessionUIRequestPayload: Sendable, Codable, Equatable {
    public let requestId: String
    public let kind: String
    public let title: String
    public let message: String
    public let options: [UIOption]
    public let defaultValue: JSONValue?
    public let timeoutMs: Int64

    public init(
        requestId: String,
        kind: String,
        title: String,
        message: String,
        options: [UIOption] = [],
        defaultValue: JSONValue? = nil,
        timeoutMs: Int64
    ) {
        self.requestId = requestId
        self.kind = kind
        self.title = title
        self.message = message
        self.options = options
        self.defaultValue = defaultValue
        self.timeoutMs = timeoutMs
    }

    private enum CodingKeys: String, CodingKey {
        case requestId, kind, title, message, options, defaultValue, timeoutMs
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(requestId, forKey: .requestId)
        try container.encode(kind, forKey: .kind)
        try container.encode(title, forKey: .title)
        try container.encode(message, forKey: .message)
        try container.encode(options, forKey: .options)
        try container.encode(defaultValue ?? .null, forKey: .defaultValue)
        try container.encode(timeoutMs, forKey: .timeoutMs)
    }
}

public struct SessionUIResponsePayload: Sendable, Codable, Equatable {
    public let requestId: String
    public let cancelled: Bool
    public let value: JSONValue

    public init(requestId: String, cancelled: Bool, value: JSONValue) {
        self.requestId = requestId
        self.cancelled = cancelled
        self.value = value
    }
}

public struct UsageSummary: Sendable, Codable, Equatable {
    public let contextTokens: Int
    public let contextWindow: Int
    public let percent: Double

    public init(contextTokens: Int, contextWindow: Int, percent: Double) {
        self.contextTokens = contextTokens
        self.contextWindow = contextWindow
        self.percent = percent
    }
}

public struct SessionSummary: Sendable, Codable, Equatable, Identifiable {
    public var id: String {
        sessionId
    }

    public let sessionId: String
    public let provider: String
    public let source: SessionSource
    public let mode: SessionMode
    public let cwd: String
    public let worktreePath: String?
    public let projectName: String
    public let title: String
    public let state: SessionState
    public let model: String?
    public let modelProvider: String?
    public let thinkingLevel: String?
    public let usage: UsageSummary?
    public let latestSeq: UInt64
    public let pendingReviewId: String?
    public let pendingUIRequestId: String?
    public let gitStatus: GitStatusSummary?
    public let isScratchpad: Bool
    public let resumable: Bool
    public let updatedAt: Int64

    public init(
        sessionId: String,
        provider: String,
        source: SessionSource,
        mode: SessionMode,
        cwd: String,
        worktreePath: String?,
        projectName: String,
        title: String,
        state: SessionState,
        model: String? = nil,
        modelProvider: String? = nil,
        thinkingLevel: String? = nil,
        usage: UsageSummary? = nil,
        latestSeq: UInt64,
        pendingReviewId: String?,
        pendingUIRequestId: String?,
        gitStatus: GitStatusSummary? = nil,
        isScratchpad: Bool = false,
        resumable: Bool = false,
        updatedAt: Int64
    ) {
        self.sessionId = sessionId
        self.provider = provider
        self.source = source
        self.mode = mode
        self.cwd = cwd
        self.worktreePath = worktreePath
        self.projectName = projectName
        self.title = title
        self.state = state
        self.model = model
        self.modelProvider = modelProvider
        self.thinkingLevel = thinkingLevel
        self.usage = usage
        self.latestSeq = latestSeq
        self.pendingReviewId = pendingReviewId
        self.pendingUIRequestId = pendingUIRequestId
        self.gitStatus = gitStatus
        self.isScratchpad = isScratchpad
        self.resumable = resumable
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, provider, source, mode, cwd, worktreePath, projectName
        case title, state, model, modelProvider, thinkingLevel, usage, latestSeq
        case pendingReviewId, pendingUIRequestId, gitStatus, isScratchpad, resumable, updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        provider = try container.decode(String.self, forKey: .provider)
        source = try container.decode(SessionSource.self, forKey: .source)
        mode = try container.decode(SessionMode.self, forKey: .mode)
        cwd = try container.decode(String.self, forKey: .cwd)
        worktreePath = try container.decodeIfPresent(String.self, forKey: .worktreePath)
        projectName = try container.decode(String.self, forKey: .projectName)
        title = try container.decode(String.self, forKey: .title)
        state = try container.decode(SessionState.self, forKey: .state)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        modelProvider = try container.decodeIfPresent(String.self, forKey: .modelProvider)
        thinkingLevel = try container.decodeIfPresent(String.self, forKey: .thinkingLevel)
        usage = try container.decodeIfPresent(UsageSummary.self, forKey: .usage)
        latestSeq = try container.decode(UInt64.self, forKey: .latestSeq)
        pendingReviewId = try container.decodeIfPresent(String.self, forKey: .pendingReviewId)
        pendingUIRequestId = try container.decodeIfPresent(String.self, forKey: .pendingUIRequestId)
        gitStatus = try container.decodeIfPresent(GitStatusSummary.self, forKey: .gitStatus)
        isScratchpad = try container.decodeIfPresent(Bool.self, forKey: .isScratchpad) ?? false
        resumable = try container.decodeIfPresent(Bool.self, forKey: .resumable) ?? false
        updatedAt = try container.decode(Int64.self, forKey: .updatedAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sessionId, forKey: .sessionId)
        try container.encode(provider, forKey: .provider)
        try container.encode(source, forKey: .source)
        try container.encode(mode, forKey: .mode)
        try container.encode(cwd, forKey: .cwd)
        try container.encode(worktreePath, forKey: .worktreePath)
        try container.encode(projectName, forKey: .projectName)
        try container.encode(title, forKey: .title)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encodeIfPresent(modelProvider, forKey: .modelProvider)
        try container.encodeIfPresent(thinkingLevel, forKey: .thinkingLevel)
        try container.encodeIfPresent(usage, forKey: .usage)
        try container.encode(latestSeq, forKey: .latestSeq)
        try container.encode(pendingReviewId, forKey: .pendingReviewId)
        try container.encode(pendingUIRequestId, forKey: .pendingUIRequestId)
        try container.encodeIfPresent(gitStatus, forKey: .gitStatus)
        if isScratchpad {
            try container.encode(isScratchpad, forKey: .isScratchpad)
        }
        if resumable {
            try container.encode(resumable, forKey: .resumable)
        }
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

public struct SessionSnapshotPayload: Sendable, Codable, Equatable {
    public let sessions: [SessionSummary]
    public let reviews: [PlannotatorOpenedPayload]

    public init(sessions: [SessionSummary], reviews: [PlannotatorOpenedPayload]) {
        self.sessions = sessions
        self.reviews = reviews
    }
}

public struct SessionEventPayload: Sendable, Codable, Equatable {
    public let seq: UInt64
    public let kind: String
    public let turnId: String?
    public let timestampMs: Int64?
    public let data: JSONValue

    public init(seq: UInt64, kind: String, turnId: String? = nil, timestampMs: Int64? = nil, data: JSONValue) {
        self.seq = seq
        self.kind = kind
        self.turnId = turnId
        self.timestampMs = timestampMs
        self.data = data
    }

    private enum CodingKeys: String, CodingKey {
        case seq
        case kind
        case turnId
        case timestampMs = "ts"
        case data
    }
}

/// `session.get_events` 返回的历史分页响应（按 `seq` 升序排列）。
public struct SessionEventsPagePayload: Sendable, Codable, Equatable {
    public let replyTo: String?
    public let events: [SessionEventPayload]
    public let hasMore: Bool
    public let earliestSeq: UInt64

    public init(
        replyTo: String? = nil,
        events: [SessionEventPayload],
        hasMore: Bool,
        earliestSeq: UInt64
    ) {
        self.replyTo = replyTo
        self.events = events
        self.hasMore = hasMore
        self.earliestSeq = earliestSeq
    }
}
