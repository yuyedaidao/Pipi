import Foundation
import OSLog
import PipiProtocol

/// 按 `(hostId, sessionId)` 隔离的离线输入草稿键。
public struct DraftKey: Sendable, Hashable, Codable {
    public let hostId: String
    public let sessionId: String

    public init(hostId: String, sessionId: String) {
        self.hostId = hostId
        self.sessionId = sessionId
    }
}

/// 单条本地持久化的输入草稿记录。
public struct DraftEntry: Sendable, Codable, Equatable {
    public let key: DraftKey
    public let text: String
    public let updatedAtMs: Int64

    public init(key: DraftKey, text: String, updatedAtMs: Int64) {
        self.key = key
        self.text = text
        self.updatedAtMs = updatedAtMs
    }
}

/// 离线草稿存储统计摘要（供 Settings 草稿管理与 Home 离线诊断条使用）。
public struct DraftStorageSummary: Sendable, Equatable {
    public let count: Int
    public let totalBytes: Int
    public let countByHostId: [String: Int]
    public let activeKeys: Set<DraftKey>

    public static let empty = DraftStorageSummary(
        count: 0,
        totalBytes: 0,
        countByHostId: [:],
        activeKeys: []
    )

    public init(
        count: Int,
        totalBytes: Int,
        countByHostId: [String: Int],
        activeKeys: Set<DraftKey>
    ) {
        self.count = count
        self.totalBytes = totalBytes
        self.countByHostId = countByHostId
        self.activeKeys = activeKeys
    }

    /// 是否不存在任何本地草稿。
    public var isEmpty: Bool {
        activeKeys.isEmpty
    }

    /// 面向 UI 展示的格式化体积文案。
    public var formattedSize: String {
        if totalBytes < 1024 {
            return "\(totalBytes) B"
        }
        let kilobytes = Double(totalBytes) / 1024.0
        return String(format: "%.1f KB", kilobytes)
    }
}

/// 草稿底层持久化抽象（生产使用 `Application Support/Pipi/drafts/` 文件存储，单测与预览可注入内存实现）。
public protocol DraftPersistence: Sendable {
    func loadAll() async -> [DraftEntry]
    func saveAll(_ entries: [DraftEntry]) async throws
}

/// 基于本地文件系统的离线草稿持久化实现（自动设置 `isExcludedFromBackup = true`）。
public actor FileDraftPersistence: DraftPersistence {
    private static let logger = Logger(subsystem: PipiProtocolConstants.bundleID, category: "DraftStore")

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
            baseDir = appSupport
                .appending(path: "Pipi", directoryHint: .isDirectory)
                .appending(path: "drafts", directoryHint: .isDirectory)
        }
        self.directoryURL = baseDir
        fileURL = baseDir.appending(path: "drafts_v1.json", directoryHint: .notDirectory)
    }

    public func loadAll() -> [DraftEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }
        do {
            let data = try Data(contentsOf: fileURL)
            return try decoder.decode([DraftEntry].self, from: data)
        } catch {
            Self.logger.warning("failed to decode persisted drafts: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    public func saveAll(_ entries: [DraftEntry]) throws {
        try ensureDirectoryExcludedFromBackup()
        if entries.isEmpty {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        let data = try encoder.encode(entries)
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

/// 内存版草稿存储（用于单元测试与 SwiftUI `#Preview`）。
public actor InMemoryDraftPersistence: DraftPersistence {
    private var entries: [DraftEntry]
    private(set) var saveCallCount = 0

    public init(initial: [DraftEntry] = []) {
        entries = initial
    }

    public func loadAll() -> [DraftEntry] {
        entries
    }

    public func saveAll(_ entries: [DraftEntry]) {
        self.entries = entries
        saveCallCount += 1
    }

    public func recordedSaveCount() -> Int {
        saveCallCount
    }
}

/// 离线输入草稿管理器（`docs/ios-design.md §3.3`）。
///
/// 特性：
/// - 按 `(hostId, sessionId)` 严格隔离；
/// - 正常输入使用 300ms 防抖批量落盘，离开页面、退后台或发送失败时支持立即同步落盘；
/// - 空白文本自动清理草稿，发送成功后清除草稿。
public actor DraftStore {
    private static let logger = Logger(subsystem: PipiProtocolConstants.bundleID, category: "DraftStore")

    private let persistence: any DraftPersistence
    private let debounceInterval: Duration
    private let nowProvider: @Sendable () -> Int64

    private var entriesByKey: [DraftKey: DraftEntry] = [:]
    private var hasLoadedFromDisk = false
    private var debounceTasks: [DraftKey: Task<Void, Never>] = [:]
    private var dirty = false

    public init(
        persistence: any DraftPersistence = FileDraftPersistence(),
        debounceInterval: Duration = .milliseconds(300),
        nowProvider: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.persistence = persistence
        self.debounceInterval = debounceInterval
        self.nowProvider = nowProvider
    }

    /// 创建纯内存草稿库（供预览与快速测试使用）。
    public static func inMemory(debounceInterval: Duration = .milliseconds(300)) -> DraftStore {
        DraftStore(persistence: InMemoryDraftPersistence(), debounceInterval: debounceInterval)
    }

    /// 预加载已持久化草稿并返回最新统计摘要。
    public func bootstrap() async -> DraftStorageSummary {
        await ensureLoaded()
        return makeSummary()
    }

    /// 读取指定 `(hostId, sessionId)` 的草稿文本（若不存在则返回空字符串）。
    public func load(key: DraftKey) async -> String {
        await ensureLoaded()
        return entriesByKey[key]?.text ?? ""
    }

    /// 判断指定会话是否存在未发送草稿。
    public func hasDraft(key: DraftKey) async -> Bool {
        await ensureLoaded()
        return entriesByKey[key] != nil
    }

    /// 列出全部草稿（按更新时间倒序）。
    public func allDrafts() async -> [DraftEntry] {
        await ensureLoaded()
        return entriesByKey.values.sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    /// 获取草稿统计摘要（数量、字节大小与按主机统计）。
    public func summary() async -> DraftStorageSummary {
        await ensureLoaded()
        return makeSummary()
    }

    /// 300ms 防抖保存草稿；内存状态立即更新，磁盘写入在防抖窗口后合并落盘。
    public func scheduleSave(key: DraftKey, text: String) async -> DraftStorageSummary {
        await ensureLoaded()
        applyInMemory(key: key, text: text)

        debounceTasks[key]?.cancel()
        let delay = debounceInterval
        debounceTasks[key] = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.commitDebounced(for: key)
        }
        return makeSummary()
    }

    /// 立即落盘指定会话的草稿（用于发送失败保留或显式保存）。
    public func saveNow(key: DraftKey, text: String) async -> DraftStorageSummary {
        await ensureLoaded()
        debounceTasks[key]?.cancel()
        debounceTasks.removeValue(forKey: key)
        applyInMemory(key: key, text: text)
        await persistIfDirty()
        return makeSummary()
    }

    /// 立即将全部待防抖草稿刷入磁盘（用于页面返回或 App 退入后台）。
    public func flushAll() async -> DraftStorageSummary {
        await ensureLoaded()
        for task in debounceTasks.values {
            task.cancel()
        }
        debounceTasks.removeAll()
        await persistIfDirty()
        return makeSummary()
    }

    /// 删除指定会话草稿（用于发送成功后清理）。
    public func remove(key: DraftKey) async -> DraftStorageSummary {
        await ensureLoaded()
        debounceTasks[key]?.cancel()
        debounceTasks.removeValue(forKey: key)
        if entriesByKey.removeValue(forKey: key) != nil {
            dirty = true
            await persistIfDirty()
        }
        return makeSummary()
    }

    /// 清理某台已解绑主机的全部本地草稿。
    public func removeHostDrafts(hostId: String) async -> DraftStorageSummary {
        await ensureLoaded()
        let matchingKeys = entriesByKey.keys.filter { $0.hostId == hostId }
        for key in matchingKeys {
            debounceTasks[key]?.cancel()
            debounceTasks.removeValue(forKey: key)
            entriesByKey.removeValue(forKey: key)
            dirty = true
        }
        await persistIfDirty()
        return makeSummary()
    }

    /// 清空全部本地离线草稿（用于 Settings 草稿管理）。
    public func clearAll() async -> DraftStorageSummary {
        await ensureLoaded()
        for task in debounceTasks.values {
            task.cancel()
        }
        debounceTasks.removeAll()
        if !entriesByKey.isEmpty || dirty {
            entriesByKey.removeAll()
            dirty = true
            await persistIfDirty()
        }
        return makeSummary()
    }

    private func ensureLoaded() async {
        guard !hasLoadedFromDisk else { return }
        let loaded = await persistence.loadAll()
        for entry in loaded where !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            entriesByKey[entry.key] = entry
        }
        hasLoadedFromDisk = true
    }

    private func applyInMemory(key: DraftKey, text: String) {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if entriesByKey.removeValue(forKey: key) != nil {
                dirty = true
            }
            return
        }
        if entriesByKey[key]?.text == text {
            return
        }
        entriesByKey[key] = DraftEntry(key: key, text: text, updatedAtMs: nowProvider())
        dirty = true
    }

    private func commitDebounced(for key: DraftKey) async {
        debounceTasks.removeValue(forKey: key)
        await persistIfDirty()
    }

    private func persistIfDirty() async {
        guard dirty else { return }
        let snapshot = entriesByKey.values.sorted {
            if $0.key.hostId != $1.key.hostId {
                return $0.key.hostId < $1.key.hostId
            }
            return $0.key.sessionId < $1.key.sessionId
        }
        do {
            try await persistence.saveAll(snapshot)
            dirty = false
        } catch {
            Self.logger.warning("failed to persist drafts: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func makeSummary() -> DraftStorageSummary {
        var countByHost: [String: Int] = [:]
        var totalBytes = 0
        for (key, entry) in entriesByKey {
            countByHost[key.hostId, default: 0] += 1
            totalBytes += entry.text.utf8.count
        }
        return DraftStorageSummary(
            count: entriesByKey.count,
            totalBytes: totalBytes,
            countByHostId: countByHost,
            activeKeys: Set(entriesByKey.keys)
        )
    }
}
