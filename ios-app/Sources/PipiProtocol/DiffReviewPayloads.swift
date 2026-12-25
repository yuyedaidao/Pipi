import Foundation

// MARK: - 轻量 Git 状态摘要与原生 Diff Review Payload（PROTOCOL.md §3.3 A & §4.4）

/// 工作区轻量 Git 状态摘要（向后兼容挂在 `SessionSummary.gitStatus`）。
public struct GitStatusSummary: Sendable, Codable, Equatable, Hashable {
    public let isGitRepo: Bool
    public let branch: String?
    public let changedFiles: Int
    public let stagedFiles: Int
    public let unstagedFiles: Int
    public let untrackedFiles: Int
    public let additions: Int
    public let deletions: Int
    public let updatedAt: Int64

    public var hasChanges: Bool {
        changedFiles > 0 || additions > 0 || deletions > 0
    }

    public init(
        isGitRepo: Bool,
        branch: String? = nil,
        changedFiles: Int = 0,
        stagedFiles: Int = 0,
        unstagedFiles: Int = 0,
        untrackedFiles: Int = 0,
        additions: Int = 0,
        deletions: Int = 0,
        updatedAt: Int64 = 0
    ) {
        self.isGitRepo = isGitRepo
        self.branch = branch
        self.changedFiles = changedFiles
        self.stagedFiles = stagedFiles
        self.unstagedFiles = unstagedFiles
        self.untrackedFiles = untrackedFiles
        self.additions = additions
        self.deletions = deletions
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case isGitRepo, branch, changedFiles, stagedFiles, unstagedFiles
        case untrackedFiles, additions, deletions, updatedAt
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isGitRepo, forKey: .isGitRepo)
        try container.encodeIfPresent(branch, forKey: .branch)
        try container.encode(changedFiles, forKey: .changedFiles)
        try container.encode(stagedFiles, forKey: .stagedFiles)
        try container.encode(unstagedFiles, forKey: .unstagedFiles)
        try container.encode(untrackedFiles, forKey: .untrackedFiles)
        try container.encode(additions, forKey: .additions)
        try container.encode(deletions, forKey: .deletions)
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

/// Diff Review 目标范围（对齐 `session.open_diff_review.target`）。
public enum DiffReviewTarget: String, Sendable, Codable, CaseIterable, Hashable {
    case workingTree = "working_tree"
    case staged
    case unstaged

    public var displayName: String {
        switch self {
        case .workingTree:
            return "工作区全部"
        case .staged:
            return "已暂存"
        case .unstaged:
            return "未暂存"
        }
    }
}

/// `session.open_diff_review` 请求负载。
public struct SessionOpenDiffReviewPayload: Sendable, Codable, Equatable {
    public let target: DiffReviewTarget

    public init(target: DiffReviewTarget = .workingTree) {
        self.target = target
    }
}

/// 单个文件在 Git Diff 中的变更类型。
public enum DiffFileStatus: String, Sendable, Codable, Equatable {
    case modified
    case added
    case deleted
    case renamed
    case untracked

    public var shortBadge: String {
        switch self {
        case .modified:
            return "M"
        case .added:
            return "A"
        case .deleted:
            return "D"
        case .renamed:
            return "R"
        case .untracked:
            return "?"
        }
    }

    public var displayName: String {
        switch self {
        case .modified:
            return "已修改"
        case .added:
            return "新增"
        case .deleted:
            return "已删除"
        case .renamed:
            return "重命名"
        case .untracked:
            return "未跟踪"
        }
    }
}

/// Unified Diff 单行变更类型。
public enum DiffLineKind: String, Sendable, Codable, Equatable {
    case context
    case add
    case del
}

/// Unified Diff 单行数据（`oldLine` 仅在 context/del 出现，`newLine` 仅在 context/add 出现）。
public struct DiffLine: Sendable, Codable, Equatable {
    public let kind: DiffLineKind
    public let oldLine: Int?
    public let newLine: Int?
    public let content: String

    public init(kind: DiffLineKind, oldLine: Int? = nil, newLine: Int? = nil, content: String) {
        self.kind = kind
        self.oldLine = oldLine
        self.newLine = newLine
        self.content = content
    }

    private enum CodingKeys: String, CodingKey {
        case kind, oldLine, newLine, content
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(oldLine, forKey: .oldLine)
        try container.encodeIfPresent(newLine, forKey: .newLine)
        try container.encode(content, forKey: .content)
    }
}

/// Unified Diff 单个 hunk。
public struct DiffHunk: Sendable, Codable, Equatable {
    public let header: String
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let lines: [DiffLine]

    public init(
        header: String,
        oldStart: Int,
        oldCount: Int,
        newStart: Int,
        newCount: Int,
        lines: [DiffLine]
    ) {
        self.header = header
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.lines = lines
    }
}

/// 单个文件的结构化 Diff 数据。
public struct DiffFile: Sendable, Codable, Equatable, Identifiable {
    public var id: String {
        if let oldPath, !oldPath.isEmpty {
            return "\(oldPath)->\(path)"
        }
        return path
    }

    public let path: String
    public let oldPath: String?
    public let status: DiffFileStatus
    public let additions: Int
    public let deletions: Int
    public let isBinary: Bool
    public let truncated: Bool
    public let hunks: [DiffHunk]

    public init(
        path: String,
        oldPath: String? = nil,
        status: DiffFileStatus,
        additions: Int,
        deletions: Int,
        isBinary: Bool = false,
        truncated: Bool = false,
        hunks: [DiffHunk]
    ) {
        self.path = path
        self.oldPath = oldPath
        self.status = status
        self.additions = additions
        self.deletions = deletions
        self.isBinary = isBinary
        self.truncated = truncated
        self.hunks = hunks
    }

    private enum CodingKeys: String, CodingKey {
        case path, oldPath, status, additions, deletions, isBinary, truncated, hunks
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(path, forKey: .path)
        try container.encodeIfPresent(oldPath, forKey: .oldPath)
        try container.encode(status, forKey: .status)
        try container.encode(additions, forKey: .additions)
        try container.encode(deletions, forKey: .deletions)
        try container.encode(isBinary, forKey: .isBinary)
        try container.encode(truncated, forKey: .truncated)
        try container.encode(hunks, forKey: .hunks)
    }
}

/// `session.open_diff_review` 经 `ack.data` 返回的完整 Diff 快照。
public struct DiffReviewSnapshot: Sendable, Codable, Equatable {
    public let target: DiffReviewTarget
    public let summary: GitStatusSummary
    public let truncated: Bool
    public let files: [DiffFile]

    public init(
        target: DiffReviewTarget,
        summary: GitStatusSummary,
        truncated: Bool = false,
        files: [DiffFile]
    ) {
        self.target = target
        self.summary = summary
        self.truncated = truncated
        self.files = files
    }
}
