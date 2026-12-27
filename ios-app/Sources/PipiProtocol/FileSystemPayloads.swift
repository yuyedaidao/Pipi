import Foundation

// MARK: - 远程目录浏览 Payload（M3-02 `fs.list_dir` -> `ack.data`）

public struct FsListDirPayload: Sendable, Codable, Equatable {
    public let path: String

    public init(path: String) {
        self.path = path
    }
}

public struct DirEntry: Sendable, Codable, Equatable, Identifiable {
    public var id: String {
        path
    }

    public let name: String
    public let path: String
    public let isGitRepo: Bool

    public init(name: String, path: String, isGitRepo: Bool) {
        self.name = name
        self.path = path
        self.isGitRepo = isGitRepo
    }
}

public struct FsListDirResponse: Sendable, Codable, Equatable {
    public let path: String
    public let parentPath: String?
    public let canGoUp: Bool
    public let truncated: Bool
    public let entries: [DirEntry]

    public init(
        path: String,
        parentPath: String? = nil,
        canGoUp: Bool,
        truncated: Bool = false,
        entries: [DirEntry]
    ) {
        self.path = path
        self.parentPath = parentPath
        self.canGoUp = canGoUp
        self.truncated = truncated
        self.entries = entries
    }
}
