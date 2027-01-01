import Foundation

public struct ModelDescriptor: Sendable, Codable, Equatable, Identifiable, Hashable {
    public let provider: String
    public let id: String
    public let name: String
    public let reasoning: Bool
    public let contextWindow: Int
    public let availableThinkingLevels: [String]?

    public var key: String {
        "\(provider)::\(id)"
    }

    public init(
        provider: String,
        id: String,
        name: String,
        reasoning: Bool,
        contextWindow: Int,
        availableThinkingLevels: [String]? = nil
    ) {
        self.provider = provider
        self.id = id
        self.name = name
        self.reasoning = reasoning
        self.contextWindow = contextWindow
        self.availableThinkingLevels = availableThinkingLevels
    }
}

public struct SlashCommandDescriptor: Sendable, Codable, Equatable, Identifiable, Hashable {
    public let name: String
    public let description: String
    public let source: String

    public var id: String {
        name
    }

    public init(name: String, description: String, source: String) {
        self.name = name
        self.description = description
        self.source = source
    }
}

public struct SessionCapabilitiesResponse: Sendable, Codable, Equatable {
    public let currentProvider: String
    public let currentModelId: String
    public let currentModelName: String
    public let thinkingLevel: String
    public let availableThinkingLevels: [String]
    public let models: [ModelDescriptor]
    public let commands: [SlashCommandDescriptor]

    public init(
        currentProvider: String,
        currentModelId: String,
        currentModelName: String,
        thinkingLevel: String,
        availableThinkingLevels: [String],
        models: [ModelDescriptor],
        commands: [SlashCommandDescriptor]
    ) {
        self.currentProvider = currentProvider
        self.currentModelId = currentModelId
        self.currentModelName = currentModelName
        self.thinkingLevel = thinkingLevel
        self.availableThinkingLevels = availableThinkingLevels
        self.models = models
        self.commands = commands
    }

    public func updatingModel(_ result: SessionModelUpdateResult) -> SessionCapabilitiesResponse {
        SessionCapabilitiesResponse(
            currentProvider: result.currentProvider,
            currentModelId: result.currentModelId,
            currentModelName: result.currentModelName,
            thinkingLevel: result.thinkingLevel.isEmpty ? thinkingLevel : result.thinkingLevel,
            availableThinkingLevels: result.availableThinkingLevels.isEmpty
                ? availableThinkingLevels
                : result.availableThinkingLevels,
            models: models,
            commands: commands
        )
    }

    public func updatingThinkingLevel(_ newLevel: String) -> SessionCapabilitiesResponse {
        SessionCapabilitiesResponse(
            currentProvider: currentProvider,
            currentModelId: currentModelId,
            currentModelName: currentModelName,
            thinkingLevel: newLevel,
            availableThinkingLevels: availableThinkingLevels,
            models: models,
            commands: commands
        )
    }
}

public struct SessionSetModelPayload: Sendable, Codable, Equatable {
    public let provider: String
    public let modelId: String

    public init(provider: String, modelId: String) {
        self.provider = provider
        self.modelId = modelId
    }
}

public struct SessionModelUpdateResult: Sendable, Codable, Equatable {
    public let currentProvider: String
    public let currentModelId: String
    public let currentModelName: String
    public let thinkingLevel: String
    public let availableThinkingLevels: [String]

    public init(
        currentProvider: String,
        currentModelId: String,
        currentModelName: String,
        thinkingLevel: String = "",
        availableThinkingLevels: [String] = []
    ) {
        self.currentProvider = currentProvider
        self.currentModelId = currentModelId
        self.currentModelName = currentModelName
        self.thinkingLevel = thinkingLevel
        self.availableThinkingLevels = availableThinkingLevels
    }
}

public struct SessionSetThinkingLevelPayload: Sendable, Codable, Equatable {
    public let level: String

    public init(level: String) {
        self.level = level
    }
}

public struct SessionThinkingUpdateResult: Sendable, Codable, Equatable {
    public let thinkingLevel: String

    public init(thinkingLevel: String) {
        self.thinkingLevel = thinkingLevel
    }
}

public struct SessionCompactPayload: Sendable, Codable, Equatable {
    public let customInstructions: String?

    public init(customInstructions: String? = nil) {
        self.customInstructions = customInstructions
    }

    private enum CodingKeys: String, CodingKey {
        case customInstructions
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(customInstructions, forKey: .customInstructions)
    }
}

public struct SessionSearchFilesPayload: Sendable, Codable, Equatable {
    public let query: String
    public let limit: Int

    public init(query: String, limit: Int = 50) {
        self.query = query
        self.limit = limit
    }
}

public struct WorkspaceFileEntry: Sendable, Codable, Equatable, Identifiable, Hashable {
    public let path: String
    public let isDir: Bool

    public var id: String {
        path
    }

    public init(path: String, isDir: Bool = false) {
        self.path = path
        self.isDir = isDir
    }
}

public struct SessionSearchFilesResponse: Sendable, Codable, Equatable {
    public let query: String
    public let truncated: Bool
    public let files: [WorkspaceFileEntry]

    public init(query: String, truncated: Bool, files: [WorkspaceFileEntry]) {
        self.query = query
        self.truncated = truncated
        self.files = files
    }
}

extension SessionSummary {
    /// 返回更新模型、Provider 与思考档位后的会话摘要副本。
    public func withModel(
        _ newModel: String,
        provider newProvider: String?,
        thinkingLevel newThinkingLevel: String?
    ) -> SessionSummary {
        SessionSummary(
            sessionId: sessionId,
            provider: provider,
            source: source,
            mode: mode,
            cwd: cwd,
            worktreePath: worktreePath,
            projectName: projectName,
            title: title,
            state: state,
            model: newModel,
            modelProvider: newProvider ?? modelProvider,
            thinkingLevel: newThinkingLevel ?? thinkingLevel,
            usage: usage,
            latestSeq: latestSeq,
            pendingReviewId: pendingReviewId,
            pendingUIRequestId: pendingUIRequestId,
            gitStatus: gitStatus,
            isScratchpad: isScratchpad,
            resumable: resumable,
            updatedAt: updatedAt
        )
    }
}
