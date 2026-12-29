import Foundation
import PipiMarkdown
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage

extension AppStore {
    // MARK: - SwiftUI `#Preview` 样例工厂

    static func preview(withSampleHosts: Bool = false, singleHost: Bool = false) -> AppStore {
        let store = AppStore(
            hostStore: HostStore(secureStore: InMemorySecureStore()),
            preferencesStore: InMemoryPreferencesStore(),
            draftStore: DraftStore.inMemory(),
            sessionCacheStore: SessionCacheStore.inMemory()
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
                        "/Users/wyq/Work/Project/2026/auth-service"
                    ],
                    providers: ["pi-rpc", "pi-bridge"],
                    plannotatorAvailable: true,
                    sleepPrevented: true
                ),
                updatedAtMs: nowMs
            )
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
        var sessions = makePrimaryPreviewSessions(macId: macId, primaryKey: primaryKey, nowMs: nowMs)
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

    private static func makePrimaryPreviewSessions(
        macId: String,
        primaryKey: SessionKey,
        nowMs: Int64
    ) -> [SessionKey: SessionSummary] {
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
        let pipiExtraKey = SessionKey(hostId: macId, sessionId: "sess_preview_03")
        let pipiExtra = SessionSummary(
            sessionId: pipiExtraKey.sessionId,
            provider: "pi-rpc",
            source: .rpc,
            mode: .planOnly,
            cwd: "/Users/wyq/Work/Project/2026/Pipi",
            worktreePath: nil,
            projectName: "Pipi",
            title: "梳理 M3-02 远程目录浏览安全边界",
            state: .closed,
            latestSeq: 2,
            pendingReviewId: nil,
            pendingUIRequestId: nil,
            resumable: true,
            updatedAt: nowMs - 180_000
        )
        let scratchKey = SessionKey(hostId: macId, sessionId: "sess_preview_sp")
        let scratch = SessionSummary(
            sessionId: scratchKey.sessionId,
            provider: "pi-rpc",
            source: .rpc,
            mode: .normal,
            cwd: "/Users/wyq/Library/Caches/pipi/scratchpad/sess_preview_sp",
            worktreePath: nil,
            projectName: "Scratchpad",
            title: "对比 SQLite WAL 与内存缓存方案",
            state: .idle,
            latestSeq: 4,
            pendingReviewId: nil,
            pendingUIRequestId: nil,
            isScratchpad: true,
            updatedAt: nowMs - 120_000
        )
        return [primaryKey: sess1, pipiExtraKey: pipiExtra, scratchKey: scratch]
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
            )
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
        let introText = "我先读取认证刷新模块并跑一遍并发竞态测试，定位问题根因。"
        let conclusionText = """
        ### 并发审计结论

        弱网重试携带同一 `refresh_token` 会触发并发覆盖，建议引入 `singleflight` 与 **15 秒宽限期**：

        | 风险点 | 现状 | 改造方案 |
        | :--- | :--- | :--- |
        | 并发刷新竞态 | 无锁覆盖 | `singleflight` 合并请求 |
        | 弱网重试掉线 | 立即失效 | 保留 `15s` 宽限期 |

        ```go
        // 使用 singleflight 合并同用户的并发刷新请求
        res, err, _ := s.sfGroup.Do(key, func() (any, error) {
            return s.rotateTokenWithGraceTx(ctx, oldToken)
        })
        ```

        - [x] 已完成风险分析与测试验证
        - [ ] 等待计划审批后开始修改代码
        """

        return SessionStreamState(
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
                    blocks: [
                        .thinking(
                            id: "assistant_seq_2_th_0",
                            text: "已读取 auth/refresh.go 与 store/token_repo.go，正在核对 RefreshToken 事务隔离级别与单用户并发锁路径。",
                            isStreaming: false
                        ),
                        .text(
                            id: "assistant_seq_2_tx_1",
                            rawText: introText,
                            markdownBlocks: ChatMarkdownParser.parse(introText, idPrefix: "assistant_seq_2_tx_1")
                        ),
                        .tool(
                            ChatToolCall(
                                id: "tool_1",
                                name: "read",
                                summary: "auth/refresh.go (L1-L186)",
                                output: "定位 RefreshToken() 缺少 singleflight 保护。",
                                status: .succeeded,
                                durationMs: 42
                            )
                        ),
                        .tool(
                            ChatToolCall(
                                id: "tool_2",
                                name: "bash",
                                summary: "go test -race ./internal/auth/...",
                                output: "PASS ok auth-service/internal/auth 0.412s",
                                status: .succeeded,
                                durationMs: 412
                            )
                        ),
                        .text(
                            id: "assistant_seq_2_tx_2",
                            rawText: conclusionText,
                            markdownBlocks: ChatMarkdownParser.parse(conclusionText, idPrefix: "assistant_seq_2_tx_2")
                        ),
                    ],
                    timestampMs: nowMs - 45_000,
                    isStreaming: false
                ),
            ],
            lastAppliedSeq: 6,
            isAttached: true,
            hasCompletedInitialSync: true
        )
    }
}
