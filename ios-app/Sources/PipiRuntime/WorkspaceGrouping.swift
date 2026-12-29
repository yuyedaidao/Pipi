import Foundation
import PipiProtocol

/// 工作台首页按项目目录（或 Scratchpad 随手聊）聚合后的会话分组模型（SwiftUI `body` 零排序/分组开销）。
public struct ProjectSessionGroup: Sendable, Equatable, Identifiable {
    public let id: String
    public let hostId: String?
    public let hostName: String?
    public let projectName: String
    public let cwd: String?
    public let isScratchpad: Bool
    public let sessions: [WorkspaceSessionItem]
    public let latestUpdatedAt: Int64

    public init(
        id: String,
        hostId: String?,
        hostName: String?,
        projectName: String,
        cwd: String?,
        isScratchpad: Bool,
        sessions: [WorkspaceSessionItem],
        latestUpdatedAt: Int64
    ) {
        self.id = id
        self.hostId = hostId
        self.hostName = hostName
        self.projectName = projectName
        self.cwd = cwd
        self.isScratchpad = isScratchpad
        self.sessions = sessions
        self.latestUpdatedAt = latestUpdatedAt
    }
}

public extension WorkspaceSnapshot {
    /// 将活跃与历史会话按 `(hostId, normalizedCwd)` 或统一的 `"scratchpad"` 分组，按最新活跃时间倒序排列。
    func groupedSessions(
        filteredByHostId hostId: String? = nil,
        includeClosed: Bool = true
    ) -> [ProjectSessionGroup] {
        let sorted = sortedSessions(filteredByHostId: hostId, includeClosed: includeClosed)
        guard !sorted.isEmpty else { return [] }

        var scratchpadItems: [WorkspaceSessionItem] = []
        var projectBuckets: [String: [WorkspaceSessionItem]] = [:]

        for item in sorted {
            if item.summary.isScratchpad {
                scratchpadItems.append(item)
            } else {
                let normalized = Self.normalizeDirectoryPath(item.summary.cwd)
                let key = "\(item.hostId)::\(normalized)"
                projectBuckets[key, default: []].append(item)
            }
        }

        var groups: [ProjectSessionGroup] = []
        groups.reserveCapacity(projectBuckets.count + (scratchpadItems.isEmpty ? 0 : 1))

        if !scratchpadItems.isEmpty {
            let latest = scratchpadItems.map(\.summary.updatedAt).max() ?? 0
            groups.append(
                ProjectSessionGroup(
                    id: "scratchpad",
                    hostId: nil,
                    hostName: nil,
                    projectName: "随手聊",
                    cwd: nil,
                    isScratchpad: true,
                    sessions: scratchpadItems,
                    latestUpdatedAt: latest
                )
            )
        }

        for (groupId, items) in projectBuckets {
            guard let lead = items.first else { continue }
            let latest = items.map(\.summary.updatedAt).max() ?? lead.summary.updatedAt
            groups.append(
                ProjectSessionGroup(
                    id: groupId,
                    hostId: lead.hostId,
                    hostName: lead.hostName,
                    projectName: lead.summary.projectName,
                    cwd: lead.summary.cwd,
                    isScratchpad: false,
                    sessions: items,
                    latestUpdatedAt: latest
                )
            )
        }

        return groups.sorted { lhs, rhs in
            if lhs.latestUpdatedAt != rhs.latestUpdatedAt {
                return lhs.latestUpdatedAt > rhs.latestUpdatedAt
            }
            return lhs.id < rhs.id
        }
    }

    /// 规范化目录路径（移除尾部多余 `/`），用于客户端前缀白名单与项目分组键匹配。
    static func normalizeDirectoryPath(_ rawPath: String) -> String {
        var trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    /// 按路径段判断 `path` 是否等于或位于 `allowedRoots` 任一根目录内（避免 `/workEvil` 误命中 `/work`）。
    static func isPath(_ path: String, withinAllowedRoots allowedRoots: [String]) -> Bool {
        let normalizedTarget = normalizeDirectoryPath(path)
        guard !normalizedTarget.isEmpty else { return false }

        for root in allowedRoots {
            let normalizedRoot = normalizeDirectoryPath(root)
            guard !normalizedRoot.isEmpty else { continue }
            if normalizedTarget == normalizedRoot {
                return true
            }
            if normalizedRoot == "/" {
                if normalizedTarget.hasPrefix("/") {
                    return true
                }
            } else if normalizedTarget.hasPrefix(normalizedRoot + "/") {
                return true
            }
        }
        return false
    }
}
