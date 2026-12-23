import Foundation

// MARK: - 纯原生 Plannotator 审阅与批注 Payload（PROTOCOL.md §3.3 D & §4）

public struct PlannotatorOpenedPayload: Sendable, Codable, Equatable, Identifiable {
    public var id: String {
        reviewId
    }

    public let reviewId: String
    public let mode: ReviewMode
    public let title: String
    public let target: String
    public let sessionId: String?
    public let openedAt: Int64

    /// 是否为终端独立跨 Agent 审批（未绑定 pipid 托管会话）。
    public var isStandalone: Bool {
        sessionId == nil
    }

    public init(
        reviewId: String,
        mode: ReviewMode,
        title: String,
        target: String,
        sessionId: String?,
        openedAt: Int64
    ) {
        self.reviewId = reviewId
        self.mode = mode
        self.title = title
        self.target = target
        self.sessionId = sessionId
        self.openedAt = openedAt
    }

    private enum CodingKeys: String, CodingKey {
        case reviewId, mode, title, target, sessionId, openedAt
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(reviewId, forKey: .reviewId)
        try container.encode(mode, forKey: .mode)
        try container.encode(title, forKey: .title)
        try container.encode(target, forKey: .target)
        try container.encode(sessionId, forKey: .sessionId)
        try container.encode(openedAt, forKey: .openedAt)
    }
}

public struct PlannotatorClosedPayload: Sendable, Codable, Equatable {
    public let reviewId: String
    public let sessionId: String?
    public let closedAt: Int64

    public init(reviewId: String, sessionId: String?, closedAt: Int64) {
        self.reviewId = reviewId
        self.sessionId = sessionId
        self.closedAt = closedAt
    }
}

public struct ReviewAnnotation: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let quote: String
    public let comment: String

    public init(id: String, quote: String, comment: String) {
        self.id = id
        self.quote = quote
        self.comment = comment
    }
}

public struct ReviewComment: Sendable, Codable, Equatable {
    public let blockId: String
    public let quote: String
    public let comment: String

    public init(blockId: String, quote: String, comment: String) {
        self.blockId = blockId
        self.quote = quote
        self.comment = comment
    }
}

public struct ReviewAnswer: Sendable, Codable, Equatable {
    public let question: String
    public let selected: [String]
    public let note: String

    public init(question: String, selected: [String], note: String) {
        self.question = question
        self.selected = selected
        self.note = note
    }
}

public struct ReviewFetchPayload: Sendable, Codable, Equatable {
    public let reviewId: String

    public init(reviewId: String) {
        self.reviewId = reviewId
    }
}

public struct ReviewDetailPayload: Sendable, Codable, Equatable {
    public let replyTo: String
    public let reviewId: String
    public let mode: ReviewMode
    public let title: String
    public let target: String
    public let markdown: String
    public let canApprove: Bool
    public let existingAnnotations: [ReviewAnnotation]

    public init(
        replyTo: String,
        reviewId: String,
        mode: ReviewMode,
        title: String,
        target: String,
        markdown: String,
        canApprove: Bool,
        existingAnnotations: [ReviewAnnotation]
    ) {
        self.replyTo = replyTo
        self.reviewId = reviewId
        self.mode = mode
        self.title = title
        self.target = target
        self.markdown = markdown
        self.canApprove = canApprove
        self.existingAnnotations = existingAnnotations
    }
}

public struct ReviewApprovePayload: Sendable, Codable, Equatable {
    public let reviewId: String
    public let note: String?

    public init(reviewId: String, note: String? = nil) {
        self.reviewId = reviewId
        self.note = note
    }

    private enum CodingKeys: String, CodingKey {
        case reviewId, note
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(reviewId, forKey: .reviewId)
        try container.encode(note, forKey: .note)
    }
}

public struct ReviewDenyPayload: Sendable, Codable, Equatable {
    public let reviewId: String
    public let summary: String
    public let comments: [ReviewComment]
    public let answers: [ReviewAnswer]

    public init(
        reviewId: String,
        summary: String,
        comments: [ReviewComment] = [],
        answers: [ReviewAnswer] = []
    ) {
        self.reviewId = reviewId
        self.summary = summary
        self.comments = comments
        self.answers = answers
    }
}

// MARK: - 集中 APNs 推送 Payload（PROTOCOL.md §6）

public struct PushRegisterRequest: Sendable, Codable, Equatable {
    public let deviceId: String
    public let deviceToken: String
    public let bundleId: String
    public let apnsEnv: String

    public init(
        deviceId: String,
        deviceToken: String,
        bundleId: String = PipiProtocolConstants.bundleID,
        apnsEnv: String
    ) {
        self.deviceId = deviceId
        self.deviceToken = deviceToken
        self.bundleId = bundleId
        self.apnsEnv = apnsEnv
    }
}

public struct APNsAlert: Sendable, Codable, Equatable {
    public let title: String
    public let subtitle: String
    public let body: String

    public init(title: String, subtitle: String, body: String) {
        self.title = title
        self.subtitle = subtitle
        self.body = body
    }
}

public struct APNsAPS: Sendable, Codable, Equatable {
    public let alert: APNsAlert
    public let category: APNsCategory
    public let sound: String
    public let interruptionLevel: String
    public let threadId: String

    public init(
        alert: APNsAlert,
        category: APNsCategory,
        sound: String,
        interruptionLevel: String,
        threadId: String
    ) {
        self.alert = alert
        self.category = category
        self.sound = sound
        self.interruptionLevel = interruptionLevel
        self.threadId = threadId
    }

    private enum CodingKeys: String, CodingKey {
        case alert
        case category
        case sound
        case interruptionLevel = "interruption-level"
        case threadId = "thread-id"
    }
}

public struct APNsPipiData: Sendable, Codable, Equatable {
    public let version: Int
    public let event: String
    public let hostId: String
    public let sessionId: String?
    public let reviewId: String?
    public let deepLink: String

    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case event
        case hostId
        case sessionId
        case reviewId
        case deepLink
    }

    public init(
        version: Int = PipiProtocolConstants.protocolVersion,
        event: String,
        hostId: String,
        sessionId: String?,
        reviewId: String?,
        deepLink: String
    ) {
        self.version = version
        self.event = event
        self.hostId = hostId
        self.sessionId = sessionId
        self.reviewId = reviewId
        self.deepLink = deepLink
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(event, forKey: .event)
        try container.encode(hostId, forKey: .hostId)
        try container.encode(sessionId, forKey: .sessionId)
        try container.encode(reviewId, forKey: .reviewId)
        try container.encode(deepLink, forKey: .deepLink)
    }
}

public struct APNsPayload: Sendable, Codable, Equatable {
    public let aps: APNsAPS
    public let pipi: APNsPipiData

    public init(aps: APNsAPS, pipi: APNsPipiData) {
        self.aps = aps
        self.pipi = pipi
    }
}
