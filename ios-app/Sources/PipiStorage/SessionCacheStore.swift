import Foundation
import OSLog
import PipiProtocol

/// 按 `hostId` 持久化最近同步的会话摘要（不含消息正文），供主机离线时展示上次同步列表。
public protocol SessionCachePersistence: Sendable {
    func loadAll() async -> [String: [SessionSummary]]
    func saveAll(_ cache: [String: [SessionSummary]]) async throws
}

/// 基于本地文件系统的会话摘要缓存实现（自动设置 `isExcludedFromBackup = true`）。
public actor FileSessionCachePersistence: SessionCachePersistence {
    private static let logger = Logger(subsystem: PipiProtocolConstants.bundleID, category: "SessionCacheStore")

    private let directoryURL: URL
    private let fileURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(directoryURL: URL? = nil) {
        let baseDir: URL
        if let directoryURL {
            baseDir = directoryURL
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            baseDir = appSupport.appending(path: "Pipi", directoryHint: .isDirectory)
        }
        self.directoryURL = baseDir
        fileURL = baseDir.appending(path: "session_cache_v1.json", directoryHint: .notDirectory)
    }

    public func loadAll() -> [String: [SessionSummary]] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return [:]
        }
        do {
            let data = try Data(contentsOf: fileURL)
            return try decoder.decode([String: [SessionSummary]].self, from: data)
        } catch {
            Self.logger.warning(
                "failed to decode persisted session cache: \(error.localizedDescription, privacy: .public)"
            )
            return [:]
        }
    }

    public func saveAll(_ cache: [String: [SessionSummary]]) throws {
        try ensureDirectoryExcludedFromBackup()
        if cache.isEmpty {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        let data = try encoder.encode(cache)
        try data.write(to: fileURL, options: [.atomic])
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = fileURL.resolvingSymlinksInPath()
        try? mutableURL.setResourceValues(resourceValues)
    }

    private func ensureDirectoryExcludedFromBackup() throws {
        if !FileManager.default.fileExists(atPath: directoryURL.path) {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
        }
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableDir = directoryURL.resolvingSymlinksInPath()
        try? mutableDir.setResourceValues(resourceValues)
    }
}

/// 内存版会话摘要缓存（用于单元测试与 SwiftUI `#Preview`）。
public actor InMemorySessionCachePersistence: SessionCachePersistence {
    private var cache: [String: [SessionSummary]]

    public init(initial: [String: [SessionSummary]] = [:]) {
        cache = initial
    }

    public func loadAll() -> [String: [SessionSummary]] {
        cache
    }

    public func saveAll(_ cache: [String: [SessionSummary]]) {
        self.cache = cache
    }
}

/// 会话摘要本地离线缓存（Swift 6 `actor`）。
///
/// 每台主机保留全部活跃会话 + 最近 100 条历史（`.closed`）会话，解绑主机时自动清除。
public actor SessionCacheStore {
    public static let maxCachedHistoryPerHost = 100

    private static let logger = Logger(subsystem: PipiProtocolConstants.bundleID, category: "SessionCacheStore")

    private let persistence: any SessionCachePersistence
    private var cache: [String: [SessionSummary]] = [:]
    private var hasLoaded = false

    public init(persistence: any SessionCachePersistence = FileSessionCachePersistence()) {
        self.persistence = persistence
    }

    public static func inMemory(initial: [String: [SessionSummary]] = [:]) -> SessionCacheStore {
        SessionCacheStore(persistence: InMemorySessionCachePersistence(initial: initial))
    }

    public func loadAll() async -> [String: [SessionSummary]] {
        await ensureLoaded()
        return cache
    }

    public func saveSessions(_ sessions: [SessionSummary], for hostId: String) async {
        await ensureLoaded()
        let trimmed = Self.trimSessions(sessions)
        if trimmed.isEmpty {
            cache.removeValue(forKey: hostId)
        } else {
            cache[hostId] = trimmed
        }
        await persist()
    }

    public func upsertSession(_ summary: SessionSummary, for hostId: String) async {
        await ensureLoaded()
        var list = cache[hostId] ?? []
        if let idx = list.firstIndex(where: { $0.sessionId == summary.sessionId }) {
            list[idx] = summary
        } else {
            list.append(summary)
        }
        cache[hostId] = Self.trimSessions(list)
        await persist()
    }

    public func removeSession(sessionId: String, for hostId: String) async {
        await ensureLoaded()
        guard var list = cache[hostId] else { return }
        list.removeAll { $0.sessionId == sessionId }
        if list.isEmpty {
            cache.removeValue(forKey: hostId)
        } else {
            cache[hostId] = list
        }
        await persist()
    }

    public func removeHost(_ hostId: String) async {
        await ensureLoaded()
        guard cache.removeValue(forKey: hostId) != nil else { return }
        await persist()
    }

    private func ensureLoaded() async {
        guard !hasLoaded else { return }
        cache = await persistence.loadAll()
        hasLoaded = true
    }

    private func persist() async {
        do {
            try await persistence.saveAll(cache)
        } catch {
            Self.logger.warning(
                "failed to persist session cache: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// 保留全部活跃会话 + 最近 `maxCachedHistoryPerHost` 条历史会话，按 `updatedAt DESC, sessionId ASC` 排序。
    static func trimSessions(_ sessions: [SessionSummary]) -> [SessionSummary] {
        var uniqueById: [String: SessionSummary] = [:]
        for item in sessions {
            if let existing = uniqueById[item.sessionId], existing.updatedAt > item.updatedAt {
                continue
            }
            uniqueById[item.sessionId] = item
        }
        let sorted = uniqueById.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.sessionId < rhs.sessionId
        }
        var out: [SessionSummary] = []
        out.reserveCapacity(sorted.count)
        var historyCount = 0
        for item in sorted {
            if item.state == .closed {
                guard historyCount < maxCachedHistoryPerHost else { continue }
                historyCount += 1
            }
            out.append(item)
        }
        return out
    }
}
