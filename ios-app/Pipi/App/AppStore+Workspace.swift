import Foundation
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage

extension AppStore {
    // MARK: - 工作台状态观察与刷新

    func startWorkspaceObserver() {
        guard workspaceUpdatesTask == nil else { return }
        let coordinator = workspaceCoordinator
        Task { await coordinator.start() }
        let stream = coordinator.updates
        workspaceUpdatesTask = Task { [weak self] in
            for await snapshot in stream {
                guard let self, self.workspace != snapshot else { continue }
                self.workspace = snapshot
            }
        }
    }

    /// 注册活跃的 `ChatSessionViewModel` 并立即同步一次当前切片状态。
    func registerChatViewModel(_ viewModel: ChatSessionViewModel) {
        activeChatViewModels[viewModel.sessionKey] = WeakChatViewModelBox(viewModel)
        viewModel.sync(from: self)
    }

    func unregisterChatViewModel(for key: SessionKey, identity: ChatSessionViewModel) {
        if activeChatViewModels[key]?.value === identity {
            activeChatViewModels.removeValue(forKey: key)
        }
    }

    func syncActiveChatViewModels() {
        var staleKeys: [SessionKey] = []
        for (key, box) in activeChatViewModels {
            if let viewModel = box.value {
                viewModel.sync(from: self)
            } else {
                staleKeys.append(key)
            }
        }
        for key in staleKeys {
            activeChatViewModels.removeValue(forKey: key)
        }
    }

    /// 将 `WorkspaceSnapshot` 投影为首页与单机页所需的轻量缓存；纯流式增量更新时对分组缓存做 500ms 节流。
    func refreshWorkspaceFeedCache(from snapshot: WorkspaceSnapshot, previous: WorkspaceSnapshot) {
        updatePendingActionCaches(from: snapshot)

        let isStreamOnlyDelta = previous.sessionsByKey == snapshot.sessionsByKey
            && previous.hostNameById == snapshot.hostNameById
            && previous.pendingReviews == snapshot.pendingReviews
            && previous.pendingUIRequests == snapshot.pendingUIRequests
            && previous.capabilitiesByHostId == snapshot.capabilitiesByHostId

        if !isStreamOnlyDelta {
            feedRefreshTask?.cancel()
            feedRefreshTask = nil
            lastFeedGroupRefreshAt = .now
            updateSessionGroupCaches(from: snapshot)
            return
        }

        let elapsed = lastFeedGroupRefreshAt.duration(to: .now)
        if elapsed >= .milliseconds(500) {
            feedRefreshTask?.cancel()
            feedRefreshTask = nil
            lastFeedGroupRefreshAt = .now
            updateSessionGroupCaches(from: snapshot)
            return
        }

        guard feedRefreshTask == nil else { return }
        feedRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return
            }
            guard let self else { return }
            self.feedRefreshTask = nil
            self.lastFeedGroupRefreshAt = .now
            self.updateSessionGroupCaches(from: self.workspace)
        }
    }

    private func updatePendingActionCaches(from snapshot: WorkspaceSnapshot) {
        let nextPending = snapshot.allPendingActions
        if cachedPendingActions != nextPending {
            cachedPendingActions = nextPending
        }

        let nextPendingByHost = Dictionary(grouping: nextPending) { action in
            switch action {
            case let .review(item):
                return item.hostId
            case let .uiRequest(item):
                return item.hostId
            }
        }
        if cachedPendingActionsByHostId != nextPendingByHost {
            cachedPendingActionsByHostId = nextPendingByHost
        }
    }

    private func updateSessionGroupCaches(from snapshot: WorkspaceSnapshot) {
        let nextAllGroups = snapshot.groupedSessions(filteredByHostId: nil)
        if cachedAllSessionGroups != nextAllGroups {
            cachedAllSessionGroups = nextAllGroups
        }

        var nextCountsByHost: [String: Int] = [:]
        for key in snapshot.sessionsByKey.keys {
            nextCountsByHost[key.hostId, default: 0] += 1
        }
        if cachedSessionCountByHostId != nextCountsByHost {
            cachedSessionCountByHostId = nextCountsByHost
        }

        let nextTotalCount = snapshot.sessionsByKey.count
        if cachedTotalSessionCount != nextTotalCount {
            cachedTotalSessionCount = nextTotalCount
        }

        let nextGroupsByHost = Dictionary(
            uniqueKeysWithValues: nextCountsByHost.keys.map { hostId in
                (hostId, snapshot.groupedSessions(filteredByHostId: hostId))
            }
        )
        if cachedSessionGroupsByHostId != nextGroupsByHost {
            cachedSessionGroupsByHostId = nextGroupsByHost
        }
    }

    /// 跨主机聚合的待审与阻塞交互列表（不受会话主机筛选影响）。
    var pendingActions: [PendingActionItem] {
        cachedPendingActions
    }

    /// 工作台会话列表（单机展示全部，多机受 `selectedHostFilterId` 筛选）。
    var visibleSessions: [WorkspaceSessionItem] {
        let effectiveFilter = isMultiHost ? selectedHostFilterId : nil
        return workspace.sortedSessions(filteredByHostId: effectiveFilter)
    }

    /// 工作台按项目目录（及 Scratchpad 随手聊）分组后的会话列表（含活跃与历史）。
    var visibleSessionGroups: [ProjectSessionGroup] {
        if isMultiHost, let filterId = selectedHostFilterId {
            return cachedSessionGroupsByHostId[filterId] ?? []
        }
        return cachedAllSessionGroups
    }

    /// 指定主机的待审与阻塞交互列表。
    func pendingActions(for hostId: String) -> [PendingActionItem] {
        cachedPendingActionsByHostId[hostId] ?? []
    }

    /// 指定主机按项目目录（及 Scratchpad 随手聊）分组后的全部会话列表（含活跃与历史）。
    func sessionGroups(for hostId: String) -> [ProjectSessionGroup] {
        cachedSessionGroupsByHostId[hostId] ?? []
    }

    /// 全部未筛选会话数量（用于「全部 (N)」筛选芯片）。
    var totalActiveSessionCount: Int {
        cachedTotalSessionCount
    }

    func activeSessionCount(for hostId: String) -> Int {
        cachedSessionCountByHostId[hostId] ?? 0
    }

    func hostName(for hostId: String) -> String {
        if let record = hosts.first(where: { $0.hostId == hostId }) {
            return record.hostName
        }
        return workspace.hostNameById[hostId] ?? workspace.capabilitiesByHostId[hostId]?.hostName ?? hostId
    }

    func allowedRoots(for hostId: String) -> [String] {
        workspace.capabilitiesByHostId[hostId]?.allowedRoots ?? []
    }

    func refreshAllOnlineHostSessions() async {
        for host in onlineHosts {
            await workspaceCoordinator.requestSessionList(for: host.hostId)
        }
    }

    func refreshHostSessions(hostId: String) async {
        guard runtimeByHostId[hostId]?.isOnline == true else { return }
        await workspaceCoordinator.requestSessionList(for: hostId)
    }

    // MARK: - 会话生命周期操作

    func createSession(
        hostId: String,
        cwd: String,
        title: String?,
        mode: SessionMode = .normal,
        scratchpad: Bool = false
    ) async throws -> SessionKey {
        let key = try await workspaceCoordinator.createSession(
            hostId: hostId,
            cwd: cwd,
            title: title,
            mode: mode,
            scratchpad: scratchpad
        )
        let label = scratchpad ? "随手聊" : (mode == .planOnly ? "Plan-Only" : "标准模式")
        appendDiagnosticLog("已创建新会话（\(label)），准备进入对话流")
        return key
    }

    func listDirectory(hostId: String, path: String) async throws -> FsListDirResponse {
        try await workspaceCoordinator.listDirectory(hostId: hostId, path: path)
    }

    func attachSession(_ key: SessionKey) async {
        await workspaceCoordinator.attachSession(key)
    }

    func detachSession(_ key: SessionKey) async {
        await workspaceCoordinator.detachSession(key)
        draftSummary = await draftStore.summary()
    }

    func sendMessage(
        for key: SessionKey,
        text: String,
        runningDelivery: ChatDeliveryMode = .steer
    ) async throws {
        do {
            try await workspaceCoordinator.sendMessage(
                for: key,
                text: text,
                runningDelivery: runningDelivery
            )
            draftSummary = await draftStore.summary()
        } catch {
            draftSummary = await draftStore.summary()
            throw error
        }
    }

    func loadOlderEvents(for key: SessionKey, limit: Int = 500) async {
        do {
            try await workspaceCoordinator.loadOlderEvents(for: key, limit: limit)
        } catch {
            appendDiagnosticLog("加载历史消息失败：\(error.localizedDescription)")
        }
    }

    func abortSession(_ key: SessionKey) async throws {
        try await workspaceCoordinator.abortSession(key)
        appendDiagnosticLog("已发送任务中止请求")
    }

    func renameSession(_ key: SessionKey, title: String) async throws {
        try await workspaceCoordinator.renameSession(key, title: title)
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        appendDiagnosticLog("已重命名会话：\(trimmed)")
    }

    // MARK: - 输入框模型/思考/命令/文件引用

    func fetchSessionCapabilities(for key: SessionKey) async throws -> SessionCapabilitiesResponse {
        try await workspaceCoordinator.fetchSessionCapabilities(for: key)
    }

    func setSessionModel(
        for key: SessionKey,
        provider: String,
        modelId: String
    ) async throws -> SessionModelUpdateResult {
        let result = try await workspaceCoordinator.setSessionModel(
            for: key,
            provider: provider,
            modelId: modelId
        )
        recordRecentModel(provider: result.currentProvider, modelId: result.currentModelId)
        appendDiagnosticLog("已切换模型：\(result.currentProvider)/\(result.currentModelId)")
        return result
    }

    func setSessionThinkingLevel(
        for key: SessionKey,
        level: String
    ) async throws -> SessionThinkingUpdateResult {
        let result = try await workspaceCoordinator.setSessionThinkingLevel(for: key, level: level)
        appendDiagnosticLog("已切换思考深度：\(result.thinkingLevel)")
        return result
    }

    func compactSession(for key: SessionKey, customInstructions: String? = nil) async throws {
        try await workspaceCoordinator.compactSession(for: key, customInstructions: customInstructions)
        recordRecentSlashCommand("compact")
        appendDiagnosticLog("已触发上下文压缩")
    }

    func searchSessionFiles(
        for key: SessionKey,
        query: String,
        limit: Int = 50
    ) async throws -> SessionSearchFilesResponse {
        try await workspaceCoordinator.searchSessionFiles(for: key, query: query, limit: limit)
    }

    func recordRecentModel(provider: String, modelId: String) {
        let key = "\(provider)::\(modelId)"
        guard !provider.isEmpty, !modelId.isEmpty else { return }
        updatePreferences { prefs in
            var next = prefs.recentModelKeys.filter { $0 != key }
            next.insert(key, at: 0)
            prefs.recentModelKeys = Array(next.prefix(5))
        }
    }

    func recordRecentSlashCommand(_ name: String) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleaned.isEmpty else { return }
        updatePreferences { prefs in
            var next = prefs.recentSlashCommands.filter { $0.caseInsensitiveCompare(cleaned) != .orderedSame }
            next.insert(cleaned, at: 0)
            prefs.recentSlashCommands = Array(next.prefix(5))
        }
    }

    func respondToUIRequest(
        _ item: PendingUIRequestItem,
        cancelled: Bool,
        value: JSONValue
    ) async throws {
        try await workspaceCoordinator.respondToUIRequest(item, cancelled: cancelled, value: value)
        appendDiagnosticLog(cancelled ? "已取消阻塞交互弹窗" : "已回复阻塞交互弹窗")
    }

    func pruneExpiredUIRequests() async {
        await workspaceCoordinator.pruneExpiredUIRequests()
    }

    // MARK: - 纯原生 Plannotator 审阅操作

    func fetchReview(hostId: String, reviewId: String) async throws -> ReviewDetailPayload {
        let detail = try await workspaceCoordinator.fetchReview(hostId: hostId, reviewId: reviewId)
        appendDiagnosticLog("已拉取计划详情：\(reviewId)")
        return detail
    }

    func approveReview(hostId: String, reviewId: String, note: String?) async throws {
        try await workspaceCoordinator.approveReview(hostId: hostId, reviewId: reviewId, note: note)
        appendDiagnosticLog("已提交批准执行：\(reviewId)")
    }

    func denyReview(
        hostId: String,
        reviewId: String,
        summary: String,
        comments: [ReviewComment],
        answers: [ReviewAnswer]
    ) async throws {
        try await workspaceCoordinator.denyReview(
            hostId: hostId,
            reviewId: reviewId,
            summary: summary,
            comments: comments,
            answers: answers
        )
        appendDiagnosticLog("已提交批注退回：\(reviewId)（\(comments.count) 条批注）")
    }

    // MARK: - 离线草稿（DraftStore）联动

    func loadDraft(for key: SessionKey) async -> String {
        await draftStore.load(key: DraftKey(hostId: key.hostId, sessionId: key.sessionId))
    }

    func scheduleDraftSave(for key: SessionKey, text: String) async {
        draftSummary = await draftStore.scheduleSave(
            key: DraftKey(hostId: key.hostId, sessionId: key.sessionId),
            text: text
        )
    }

    func saveDraftImmediately(for key: SessionKey, text: String) async {
        draftSummary = await draftStore.saveNow(
            key: DraftKey(hostId: key.hostId, sessionId: key.sessionId),
            text: text
        )
    }

    func flushDrafts() async {
        draftSummary = await draftStore.flushAll()
    }

    func clearAllDrafts() async {
        draftSummary = await draftStore.clearAll()
        appendDiagnosticLog("已清空全部本地离线草稿")
    }

    func hasDraft(for key: SessionKey) -> Bool {
        draftSummary.activeKeys.contains(DraftKey(hostId: key.hostId, sessionId: key.sessionId))
    }

    func draftCount(for hostId: String) -> Int {
        draftSummary.countByHostId[hostId] ?? 0
    }
}
