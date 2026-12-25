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
                self?.workspace = snapshot
            }
        }
    }

    /// 跨主机聚合的待审与阻塞交互列表（不受会话主机筛选影响）。
    var pendingActions: [PendingActionItem] {
        workspace.allPendingActions
    }

    /// 工作台会话列表（单机展示全部，多机受 `selectedHostFilterId` 筛选）。
    var visibleSessions: [WorkspaceSessionItem] {
        let effectiveFilter = isMultiHost ? selectedHostFilterId : nil
        return workspace.sortedSessions(filteredByHostId: effectiveFilter)
    }

    /// 全部未筛选活跃会话数量（用于「全部 (N)」筛选芯片）。
    var totalActiveSessionCount: Int {
        workspace.sortedSessions(filteredByHostId: nil).count
    }

    func activeSessionCount(for hostId: String) -> Int {
        workspace.sortedSessions(filteredByHostId: hostId).count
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

    // MARK: - 会话生命周期操作

    func createSession(
        hostId: String,
        cwd: String,
        title: String?,
        mode: SessionMode = .normal
    ) async throws -> SessionKey {
        let key = try await workspaceCoordinator.createSession(
            hostId: hostId,
            cwd: cwd,
            title: title,
            mode: mode
        )
        appendDiagnosticLog("已创建新会话（\(mode == .planOnly ? "Plan-Only" : "标准模式")），准备进入对话流")
        return key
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

    func loadOlderEvents(for key: SessionKey, limit: Int = 50) async {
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

    // MARK: - SwiftUI `#Preview` 样例工厂

    static func preview(withSampleHosts: Bool = false, singleHost: Bool = false) -> AppStore {
        let store = AppStore(
            hostStore: HostStore(secureStore: InMemorySecureStore()),
            preferencesStore: InMemoryPreferencesStore(),
            draftStore: DraftStore.inMemory()
        )
        store.deviceId = "7b8c9d0e-aaaa-4bbb-8ccc-ddddeeeeffff"
        store.isBootstrapped = true
        guard withSampleHosts else { return store }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let macId = "9a1f2b3c-1111-4222-8333-444455556666"
        let linuxId = "3c4d5e6f-2222-4333-8444-555566667777"
        let mac = PairedHostRecord(
            hostId: macId,
            hostName: "MacBook-Pro",
            hostOS: .darwin,
            relayUrl: "https://relay.pipi.example.com",
            directUrl: nil,
            hostPubKey: "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
            pairedAt: nowMs - 86_400_000,
            lastSeenAt: nowMs
        )
        let linux = PairedHostRecord(
            hostId: linuxId,
            hostName: "Dev-Workstation",
            hostOS: .linux,
            relayUrl: "https://relay.pipi.example.com",
            directUrl: nil,
            hostPubKey: "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
            pairedAt: nowMs - 172_800_000,
            lastSeenAt: nowMs - 720_000
        )

        store.hosts = singleHost ? [mac] : [mac, linux]
        store.runtimeByHostId[macId] = HostRuntimeStatus(
            connectionState: .connected,
            sendEpoch: 4,
            recvEpoch: 3,
            lastSeenAt: nowMs
        )
        if !singleHost {
            store.runtimeByHostId[linuxId] = HostRuntimeStatus(
                connectionState: .hostOffline(lastSeenAt: nowMs - 720_000),
                sendEpoch: 2,
                recvEpoch: 2,
                lastSeenAt: nowMs - 720_000
            )
        }

        store.workspace = makePreviewWorkspace(
            macId: macId,
            linuxId: singleHost ? nil : linuxId,
            nowMs: nowMs
        )
        let draftKey = DraftKey(hostId: macId, sessionId: "sess_preview_01")
        store.draftSummary = DraftStorageSummary(
            count: 1,
            totalBytes: 64,
            countByHostId: [macId: 1],
            activeKeys: [draftKey]
        )
        return store
    }

    private struct PreviewSessionBundle {
        let sessions: [SessionKey: SessionSummary]
        let hostNames: [String: String]
        let uiRequests: [PendingUIRequestItem]
    }

    private static func makePreviewWorkspace(
        macId: String,
        linuxId: String?,
        nowMs: Int64
    ) -> WorkspaceSnapshot {
        let sess1Key = SessionKey(hostId: macId, sessionId: "sess_preview_01")
        let bundle = makePreviewSessionsAndUI(
            macId: macId,
            linuxId: linuxId,
            primaryKey: sess1Key,
            nowMs: nowMs
        )
        let capabilities: [String: HostCapabilities] = [
            macId: HostCapabilities(
                payload: HostStatusPayload(
                    hostId: macId,
                    hostName: "MacBook-Pro",
                    allowedRoots: [
                        "/Users/wyq/Work/Project/2026/Pipi",
                        "/Users/wyq/Work/Project/2026/auth-service",
                    ],
                    providers: ["pi-rpc", "pi-bridge"],
                    plannotatorAvailable: true,
                    sleepPrevented: true
                ),
                updatedAtMs: nowMs
            ),
        ]
        let reviews = makePreviewReviews(
            macId: macId,
            primarySessionId: sess1Key.sessionId,
            includeSessionReview: linuxId != nil,
            nowMs: nowMs
        )
        let sampleStream = makePreviewStream(key: sess1Key, nowMs: nowMs)

        return WorkspaceSnapshot(
            capabilitiesByHostId: capabilities,
            sessionsByKey: bundle.sessions,
            hostNameById: bundle.hostNames,
            pendingReviews: reviews,
            pendingUIRequests: bundle.uiRequests,
            streamsByKey: [sess1Key: sampleStream],
            attachedSessionKey: sess1Key
        )
    }

    private static func makePreviewSessionsAndUI(
        macId: String,
        linuxId: String?,
        primaryKey: SessionKey,
        nowMs: Int64
    ) -> PreviewSessionBundle {
        let sess1 = SessionSummary(
            sessionId: primaryKey.sessionId,
            provider: "pi-rpc",
            source: .rpc,
            mode: .normal,
            cwd: "/Users/wyq/Work/Project/2026/Pipi",
            worktreePath: nil,
            projectName: "Pipi",
            title: "梳理认证刷新并发风险并输出改造计划",
            state: .running,
            model: "claude-sonnet-4-5",
            thinkingLevel: "medium",
            usage: UsageSummary(contextTokens: 84_000, contextWindow: 200_000, percent: 42.0),
            latestSeq: 6,
            pendingReviewId: "pn-session-01",
            pendingUIRequestId: nil,
            gitStatus: GitStatusSummary(
                isGitRepo: true,
                branch: "main",
                changedFiles: 3,
                stagedFiles: 1,
                unstagedFiles: 2,
                untrackedFiles: 0,
                additions: 48,
                deletions: 12,
                updatedAt: nowMs - 45_000
            ),
            updatedAt: nowMs - 45_000
        )
        var sessions: [SessionKey: SessionSummary] = [primaryKey: sess1]
        var hostNames: [String: String] = [macId: "MacBook-Pro"]
        var uiRequests: [PendingUIRequestItem] = []

        if let linuxId {
            hostNames[linuxId] = "Dev-Workstation"
            let sess2Key = SessionKey(hostId: linuxId, sessionId: "sess_preview_02")
            sessions[sess2Key] = SessionSummary(
                sessionId: sess2Key.sessionId,
                provider: "pi-bridge",
                source: .terminal,
                mode: .normal,
                cwd: "/srv/work/api-gateway",
                worktreePath: nil,
                projectName: "api-gateway",
                title: "令牌桶限流迁移脚本确认",
                state: .waitingUI,
                latestSeq: 12,
                pendingReviewId: nil,
                pendingUIRequestId: "ui_preview_01",
                updatedAt: nowMs - 240_000
            )
            uiRequests.append(
                PendingUIRequestItem(
                    hostId: linuxId,
                    hostName: "Dev-Workstation",
                    sessionId: sess2Key.sessionId,
                    projectName: "api-gateway",
                    request: SessionUIRequestPayload(
                        requestId: "ui_preview_01",
                        kind: "confirm",
                        title: "确认执行数据库迁移",
                        message: "将对本地测试库执行 0012_refresh_grace.sql，是否继续？",
                        options: [],
                        defaultValue: nil,
                        timeoutMs: 300_000
                    ),
                    receivedAtMs: nowMs - 30_000
                )
            )
        }
        return PreviewSessionBundle(sessions: sessions, hostNames: hostNames, uiRequests: uiRequests)
    }

    private static func makePreviewReviews(
        macId: String,
        primarySessionId: String,
        includeSessionReview: Bool,
        nowMs: Int64
    ) -> [PendingReviewItem] {
        var reviews = [
            PendingReviewItem(
                hostId: macId,
                hostName: "MacBook-Pro",
                review: PlannotatorOpenedPayload(
                    reviewId: "pn-standalone-01",
                    mode: .plan,
                    title: "重构认证刷新并发锁与宽限期机制",
                    target: "/Users/wyq/Work/Project/2026/auth-service/plan.md",
                    sessionId: nil,
                    openedAt: nowMs - 15_000
                )
            ),
        ]
        if includeSessionReview {
            reviews.append(
                PendingReviewItem(
                    hostId: macId,
                    hostName: "MacBook-Pro",
                    review: PlannotatorOpenedPayload(
                        reviewId: "pn-session-01",
                        mode: .plan,
                        title: "登录模块并发风险改造计划",
                        target: "/Users/wyq/Work/Project/2026/Pipi/plan.md",
                        sessionId: primarySessionId,
                        openedAt: nowMs - 120_000
                    )
                )
            )
        }
        return reviews
    }

    private static func makePreviewStream(key: SessionKey, nowMs: Int64) -> SessionStreamState {
        SessionStreamState(
            key: key,
            messages: [
                ChatMessageItem(
                    id: "user_seq_1",
                    role: .user(delivery: .prompt),
                    text: "梳理 auth-service 登录刷新 Token 的并发风险，先输出改造计划。",
                    timestampMs: nowMs - 90_000
                ),
                ChatMessageItem(
                    id: "assistant_seq_2",
                    role: .assistant,
                    text: "已完成并发审计，核心风险集中在弱网重试同时携带同一 refresh_token 时会触发竞态覆盖。\n\n```go\nres, err, _ := s.sfGroup.Do(key, func() (any, error) {\n    return s.rotateTokenWithGraceTx(ctx, oldToken)\n})\n```\n\n我已生成结构化改造计划，等待审批放行。",
                    thinking: "已读取 auth/refresh.go 与 store/token_repo.go，定位单用户并发刷新竞态问题…",
                    tools: [
                        ChatToolCall(
                            id: "tool_1",
                            name: "read",
                            summary: "auth/refresh.go (L1-L186)",
                            output: "定位 RefreshToken() 缺少 singleflight 保护。",
                            status: .succeeded,
                            durationMs: 42
                        ),
                        ChatToolCall(
                            id: "tool_2",
                            name: "bash",
                            summary: "go test -race ./internal/auth/...",
                            output: "PASS ok auth-service/internal/auth 0.412s",
                            status: .succeeded,
                            durationMs: 412
                        ),
                    ],
                    timestampMs: nowMs - 45_000,
                    isStreaming: false
                ),
            ],
            lastAppliedSeq: 6,
            isAttached: true
        )
    }
}
