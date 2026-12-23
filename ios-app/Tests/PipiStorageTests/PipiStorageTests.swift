import Foundation
import PipiProtocol
import PipiStorage
import Testing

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

        prefs.appearance = .dark
        prefs.wrapCodeLines = true
        await store.save(prefs)
        let reloaded = await store.load()
        #expect(reloaded.appearance == .dark)
        #expect(reloaded.wrapCodeLines)
    }
}
