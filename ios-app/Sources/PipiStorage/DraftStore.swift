import Foundation

public struct SessionKey: Sendable, Hashable, Codable {
    public let hostId: String
    public let sessionId: String

    public init(hostId: String, sessionId: String) {
        self.hostId = hostId
        self.sessionId = sessionId
    }
}

/// 草稿正文只保存在本机。用结构化键编码整张小表，远端 ID 不参与路径拼接。
public actor DraftStore {
    private let directory: URL
    private var file: URL { directory.appending(path: "drafts.json") }
    private var saved: [SessionKey: String] = [:]
    private var pending: [SessionKey: String] = [:]
    private var loaded = false

    public init(directory: URL = URL.applicationSupportDirectory.appending(path: "Pipi/drafts", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    public func load() throws -> [SessionKey: String] {
        if !loaded {
            var folder = directory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            if FileManager.default.fileExists(atPath: file.path) {
                saved = try JSONDecoder().decode([SessionKey: String].self, from: Data(contentsOf: file))
            }
            loaded = true
        }
        return saved
    }

    public func edit(_ text: String, for key: SessionKey, immediately: Bool = false) async throws {
        try Task.checkCancellation()
        pending[key] = text
        if !immediately { try await Task.sleep(for: .milliseconds(300)) }
        try Task.checkCancellation()
        guard pending[key] == text else { return }
        try flush()
    }

    public func flush() throws {
        guard !pending.isEmpty else { return }
        var snapshot = try load()
        for (key, text) in pending { snapshot[key] = text.isEmpty ? nil : text }
        try persist(snapshot)
    }

    public func clear() throws {
        try persist([:])
        loaded = true
    }

    private func persist(_ snapshot: [SessionKey: String]) throws {
        if snapshot.isEmpty {
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
        } else {
            let data = try JSONEncoder().encode(snapshot)
            #if os(iOS)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: file, options: .atomic)
            #endif
        }
        pending.removeAll()
        saved = snapshot
    }
}
