import Foundation
import PipiProtocol
import PipiStorage
import Testing

private actor SlowReadSecureStore: SecureStore {
    private var values: [String: Data] = [:]

    func read(account: String) async throws -> Data? {
        let snapshot = values[account]
        try await Task.sleep(for: .milliseconds(10))
        return snapshot
    }

    func write(_ data: Data, account: String) {
        values[account] = data
    }

    func delete(account: String) {
        values.removeValue(forKey: account)
    }
}

@Suite("PipiStorage 主机、密钥与持久化 epoch 测试")
struct PipiStorageTests {
    @Test("HostStore 完整 CRUD、持久化 epoch 推进与解绑清理")
    func hostStoreLifecycle() async throws {
        let secureStore = InMemorySecureStore()
        let hostStore = HostStore(secureStore: secureStore)

        // 1. deviceId 首次生成后稳定复用
        let devId1 = try await hostStore.loadOrCreateDeviceId()
        let devId2 = try await hostStore.loadOrCreateDeviceId()
        #expect(!devId1.isEmpty)
        #expect(devId1 == devId2)

        // 2. 保存已配对主机与密钥材料
        let record = PairedHostRecord(
            hostId: "host-1",
            hostName: "MacBook-Pro",
            hostOS: .darwin,
            relayUrl: "https://relay.pipi.example.com",
            directUrl: nil,
            hostPubKey: "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
            pairedAt: 1_797_600_000_000
        )
        let secrets = PairedHostSecrets(
            devicePrivKey: Data(repeating: 0x11, count: 32),
            keyC2H: Data(repeating: 0x22, count: 32),
            keyH2C: Data(repeating: 0x33, count: 32),
            relayDeviceToken: "tok_secret_value"
        )
        #expect(secrets.description.contains("REDACTED"))

        try await hostStore.savePairedHost(record: record, secrets: secrets)

        let listed = try await hostStore.listHosts()
        #expect(listed == [record])
        let loadedSecrets = try await hostStore.loadSecrets(hostId: "host-1")
        #expect(loadedSecrets == secrets)

        // 3. 持久化 send_epoch 与 recv_epoch 独立推进
        try await hostStore.saveSendEpoch(peerId: "host-1", epoch: 3)
        try await hostStore.saveRecvEpoch(peerId: "host-1", epoch: 2)
        let epochs = try await hostStore.loadEpochs(hostId: "host-1")
        #expect(epochs == HostEpochState(sendEpoch: 3, recvEpoch: 2))

        // 4. 重命名与更新 lastSeenAt
        let renamed = try await hostStore.renameHost(hostId: "host-1", newName: "Studio Mac")
        #expect(renamed.hostName == "Studio Mac")
        try await hostStore.updateLastSeen(hostId: "host-1", timestamp: 1_797_600_999_000)
        let reloaded = try await hostStore.host(for: "host-1")
        #expect(reloaded?.hostName == "Studio Mac")
        #expect(reloaded?.lastSeenAt == 1_797_600_999_000)

        // 5. 解绑彻底清理密钥与 epoch
        try await hostStore.deleteHost(hostId: "host-1")
        #expect(try await hostStore.listHosts().isEmpty)
        await #expect(throws: PipiStorageError.hostNotFound("host-1")) {
            _ = try await hostStore.loadSecrets(hostId: "host-1")
        }
        let clearedEpochs = try await hostStore.loadEpochs(hostId: "host-1")
        #expect(clearedEpochs == HostEpochState(sendEpoch: 0, recvEpoch: 0))
    }

    @Test("并发更新代际和主机记录不会覆盖彼此")
    func concurrentUpdates() async throws {
        let hostStore = HostStore(secureStore: SlowReadSecureStore())
        let secrets = PairedHostSecrets(
            devicePrivKey: Data(repeating: 1, count: 32), keyC2H: Data(repeating: 2, count: 32),
            keyH2C: Data(repeating: 3, count: 32), relayDeviceToken: "fixture"
        )
        let records = ["first", "second"].map { id in
            PairedHostRecord(hostId: id, hostName: id, hostOS: .darwin, relayUrl: nil, directUrl: nil, hostPubKey: "fixture", pairedAt: 1)
        }
        try await hostStore.savePairedHost(record: records[0], secrets: secrets)
        async let pair: Void = hostStore.savePairedHost(record: records[1], secrets: secrets)
        async let seen: Void = hostStore.updateLastSeen(hostId: "first", timestamp: 2)
        async let send: Void = hostStore.saveSendEpoch(peerId: "first", epoch: 3)
        async let recv: Void = hostStore.saveRecvEpoch(peerId: "first", epoch: 4)
        _ = try await (pair, seen, send, recv)
        #expect(try await hostStore.host(for: "first")?.lastSeenAt == 2)
        #expect(try await hostStore.host(for: "second") == records[1])
        #expect(try await hostStore.loadEpochs(hostId: "first") == HostEpochState(sendEpoch: 3, recvEpoch: 4))
    }

    @Test("SecureStore 写盘失败时 saveSendEpoch 准确抛错不吞异常")
    func secureStoreWriteFailurePropagates() async throws {
        let secureStore = InMemorySecureStore()
        let hostStore = HostStore(secureStore: secureStore)
        await secureStore.setFailNextWrite(true)

        await #expect(throws: PipiStorageError.self) {
            try await hostStore.saveSendEpoch(peerId: "host-fail", epoch: 1)
        }
    }

    @Test("AppPreferences 内存与编码默认值对齐设计规范")
    func preferencesDefaults() async {
        let store = InMemoryPreferencesStore()
        var prefs = await store.load()
        #expect(prefs.appearance == .system)
        #expect(prefs.appearance.displayName == "跟随系统")
        #expect(prefs.confirmBeforeApprove)
        #expect(prefs.toolCardDefaultState == .collapsed)
        #expect(prefs.defaultPlanOnly)
        #expect(prefs.runningSendMode == .steer)
        #expect(prefs.runningSendMode.shortLabel == "插话")
        #expect(RunningSendMode.followUp.shortLabel == "排队")

        prefs.appearance = .dark
        prefs.wrapCodeLines = true
        prefs.defaultPlanOnly = false
        prefs.runningSendMode = .followUp
        await store.save(prefs)
        let reloaded = await store.load()
        #expect(reloaded.appearance == .dark)
        #expect(reloaded.wrapCodeLines)
        #expect(!reloaded.defaultPlanOnly)
        #expect(reloaded.runningSendMode == .followUp)

        // 旧版 JSON 缺少 M2-03 新增字段时应向后兼容回落默认值
        let legacyJSON = Data("""
        {"appearance":"light","wrapCodeLines":true,"hapticsEnabled":false}
        """.utf8)
        let legacy = try? JSONDecoder().decode(AppPreferences.self, from: legacyJSON)
        #expect(legacy?.appearance == .light)
        #expect(legacy?.wrapCodeLines == true)
        #expect(legacy?.hapticsEnabled == false)
        #expect(legacy?.defaultPlanOnly == true)
        #expect(legacy?.runningSendMode == .steer)
    }

    @Test("DraftStore 按 (hostId, sessionId) 隔离、防抖合并写入、重启恢复与清空")
    func draftStoreIsolationDebounceAndRecovery() async throws {
        let persistence = InMemoryDraftPersistence()
        let store = DraftStore(persistence: persistence, debounceInterval: .milliseconds(30))

        let keyA = DraftKey(hostId: "host-a", sessionId: "sess-1")
        let keyB = DraftKey(hostId: "host-b", sessionId: "sess-1")

        _ = await store.scheduleSave(key: keyA, text: "先")
        _ = await store.scheduleSave(key: keyA, text: "先梳")
        _ = await store.scheduleSave(key: keyA, text: "先梳理并发风险")
        _ = await store.scheduleSave(key: keyB, text: "另一个主机的同名会话草稿")

        #expect(await store.load(key: keyA) == "先梳理并发风险")
        #expect(await store.load(key: keyB) == "另一个主机的同名会话草稿")

        try await Task.sleep(for: .milliseconds(70))
        let summaryAfterDebounce = await store.summary()
        #expect(summaryAfterDebounce.count == 2)
        #expect(summaryAfterDebounce.countByHostId["host-a"] == 1)
        #expect(summaryAfterDebounce.countByHostId["host-b"] == 1)
        #expect(await persistence.recordedSaveCount() <= 2)

        _ = await store.scheduleSave(key: keyA, text: "待立刻刷盘的草稿")
        _ = await store.flushAll()
        #expect(await store.load(key: keyA) == "待立刻刷盘的草稿")

        _ = await store.remove(key: keyA)
        #expect(await store.load(key: keyA).isEmpty)
        #expect(await store.load(key: keyB) == "另一个主机的同名会话草稿")

        let cleared = await store.clearAll()
        #expect(cleared.isEmpty)
        #expect(await store.load(key: keyB).isEmpty)
    }

    @Test("FileDraftPersistence 原子写盘、设置不备份标记并支持重启后恢复")
    func fileDraftPersistenceRestartRecovery() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "pipi-draft-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let key = DraftKey(hostId: "host-mac", sessionId: "sess-restart")
        let writer = DraftStore(
            persistence: FileDraftPersistence(directoryURL: tempDir),
            debounceInterval: .milliseconds(20)
        )
        let savedSummary = await writer.saveNow(key: key, text: "断网离线保存的指令草稿")
        #expect(savedSummary.count == 1)
        #expect(savedSummary.totalBytes > 0)

        let fileURL = tempDir.appending(path: "drafts_v1.json").resolvingSymlinksInPath()
        let resourceValues = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(resourceValues.isExcludedFromBackup == true)

        let restored = DraftStore(persistence: FileDraftPersistence(directoryURL: tempDir))
        let bootSummary = await restored.bootstrap()
        #expect(bootSummary.count == 1)
        #expect(await restored.load(key: key) == "断网离线保存的指令草稿")
    }

    @Test("SessionCacheStore 按主机缓存、截断历史 100 条、解绑清除与不备份标记")
    func sessionCacheStorePersistenceAndTrimming() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "pipi-cache-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SessionCacheStore(persistence: FileSessionCachePersistence(directoryURL: tempDir))
        var list: [SessionSummary] = [
            SessionSummary(
                sessionId: "active-1",
                provider: "pi-rpc",
                source: .rpc,
                mode: .normal,
                cwd: "/work/app",
                worktreePath: nil,
                projectName: "app",
                title: "Active",
                state: .running,
                latestSeq: 2,
                pendingReviewId: nil,
                pendingUIRequestId: nil,
                updatedAt: 500
            )
        ]
        for idx in 1 ... 110 {
            list.append(SessionSummary(
                sessionId: "hist-\(idx)",
                provider: "pi-rpc",
                source: .rpc,
                mode: .normal,
                cwd: "/work/app",
                worktreePath: nil,
                projectName: "app",
                title: "Hist \(idx)",
                state: .closed,
                latestSeq: 1,
                pendingReviewId: nil,
                pendingUIRequestId: nil,
                resumable: idx % 2 == 0,
                updatedAt: Int64(1000 + idx)
            ))
        }

        await store.saveSessions(list, for: "host-1")
        let cacheURL = tempDir.appending(path: "session_cache_v1.json").resolvingSymlinksInPath()
        let attrs = try cacheURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(attrs.isExcludedFromBackup == true)

        let reloadedStore = SessionCacheStore(persistence: FileSessionCachePersistence(directoryURL: tempDir))
        let loaded = await reloadedStore.loadAll()
        let hostItems = try #require(loaded["host-1"])
        // 1 条活跃 + 最多 100 条历史 = 101 条。
        #expect(hostItems.count == 101)
        #expect(hostItems.contains { $0.sessionId == "active-1" })
        #expect(hostItems.contains { $0.sessionId == "hist-110" && $0.resumable })
        #expect(!hostItems.contains { $0.sessionId == "hist-1" })

        await reloadedStore.removeHost("host-1")
        #expect((await reloadedStore.loadAll())["host-1"] == nil)
    }
}
