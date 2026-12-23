import Foundation
import OSLog
import PipiProtocol

/// 管理全部已配对宿主机元数据、Keychain 敏感密钥材料、持久化 E2EE `epoch` 与本机 `deviceId`。
///
/// 全部敏感材料与代际游标统一通过 `SecureStore` 写入 Keychain（`AfterFirstUnlockThisDeviceOnly`），
/// 避免明文落盘或同步进 iCloud。
public actor HostStore {
    private static let logger = Logger(subsystem: PipiProtocolConstants.bundleID, category: "HostStore")

    private enum AccountKey {
        static let deviceId = "pipi.device.id"
        static let hostList = "pipi.hosts.records"

        static func secrets(hostId: String) -> String {
            "pipi.host.\(hostId).secrets"
        }

        static func epochs(hostId: String) -> String {
            "pipi.host.\(hostId).epochs"
        }
    }

    private let secureStore: any SecureStore
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(secureStore: any SecureStore = KeychainSecureStore()) {
        self.secureStore = secureStore
    }

    /// 读取或首次生成并持久化本机唯一 `deviceId`（UUID 小写字符串）。
    public func loadOrCreateDeviceId() async throws -> String {
        if let existing = try await secureStore.read(account: AccountKey.deviceId) {
            let decoded = String(data: existing, encoding: .utf8) ?? ""
            if !decoded.isEmpty {
                return decoded
            }
        }
        let generated = UUID().uuidString.lowercased()
        try await secureStore.write(Data(generated.utf8), account: AccountKey.deviceId)
        return generated
    }

    /// 列出全部已配对宿主机记录（按配对时间倒排）。
    public func listHosts() async throws -> [PairedHostRecord] {
        guard let data = try await secureStore.read(account: AccountKey.hostList) else {
            return []
        }
        do {
            let records = try decoder.decode([PairedHostRecord].self, from: data)
            return records.sorted { $0.pairedAt > $1.pairedAt }
        } catch {
            throw PipiStorageError.decodingFailed("host records: \(error.localizedDescription)")
        }
    }

    /// 按 `hostId` 查询单个已配对宿主机元数据。
    public func host(for hostId: String) async throws -> PairedHostRecord? {
        let hosts = try await listHosts()
        return hosts.first { $0.hostId == hostId }
    }

    /// 原子化写入新配对或重新配对的宿主机（先写敏感密钥与重置 `epoch = (0, 0)`，最后更新主机索引）。
    public func savePairedHost(record: PairedHostRecord, secrets: PairedHostSecrets) async throws {
        let secretsData: Data
        let epochData: Data
        do {
            secretsData = try encoder.encode(secrets)
            epochData = try encoder.encode(HostEpochState(sendEpoch: 0, recvEpoch: 0))
        } catch {
            throw PipiStorageError.encodingFailed("paired host secrets: \(error.localizedDescription)")
        }

        try await secureStore.write(secretsData, account: AccountKey.secrets(hostId: record.hostId))
        try await secureStore.write(epochData, account: AccountKey.epochs(hostId: record.hostId))

        var hosts = try await listHosts()
        hosts.removeAll { $0.hostId == record.hostId }
        hosts.append(record)
        try await persistHosts(hosts)

        Self.logger.info("persisted paired host \(record.hostId, privacy: .private)")
    }

    /// 重命名已配对宿主机。
    public func renameHost(hostId: String, newName: String) async throws -> PairedHostRecord {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PipiStorageError.encodingFailed("主机名称不能为空")
        }
        var hosts = try await listHosts()
        guard let idx = hosts.firstIndex(where: { $0.hostId == hostId }) else {
            throw PipiStorageError.hostNotFound(hostId)
        }
        hosts[idx].hostName = trimmed
        let updated = hosts[idx]
        try await persistHosts(hosts)
        return updated
    }

    /// 更新宿主机最近在线时间戳（收到 `HOST_OFFLINE.lastSeenAt` 或成功握手时调用）。
    public func updateLastSeen(hostId: String, timestamp: Int64) async throws {
        var hosts = try await listHosts()
        guard let idx = hosts.firstIndex(where: { $0.hostId == hostId }) else {
            return
        }
        hosts[idx].lastSeenAt = timestamp
        try await persistHosts(hosts)
    }

    /// 读取指定宿主机的敏感密钥与中继设备令牌。
    public func loadSecrets(hostId: String) async throws -> PairedHostSecrets {
        guard let data = try await secureStore.read(account: AccountKey.secrets(hostId: hostId)) else {
            throw PipiStorageError.hostNotFound(hostId)
        }
        do {
            return try decoder.decode(PairedHostSecrets.self, from: data)
        } catch {
            throw PipiStorageError.decodingFailed("host secrets: \(error.localizedDescription)")
        }
    }

    /// 读取指定宿主机的持久化 E2EE `(sendEpoch, recvEpoch)`。
    public func loadEpochs(hostId: String) async throws -> HostEpochState {
        guard let data = try await secureStore.read(account: AccountKey.epochs(hostId: hostId)) else {
            return HostEpochState()
        }
        do {
            return try decoder.decode(HostEpochState.self, from: data)
        } catch {
            throw PipiStorageError.decodingFailed("host epochs: \(error.localizedDescription)")
        }
    }

    /// 持久化推进指定宿主机的 `send_epoch`（必须在加密连接首帧前落盘成功）。
    public func saveSendEpoch(peerId: String, epoch: UInt32) async throws {
        var current = try await loadEpochs(hostId: peerId)
        current.sendEpoch = epoch
        let encoded: Data
        do {
            encoded = try encoder.encode(current)
        } catch {
            throw PipiStorageError.encodingFailed("send_epoch: \(error.localizedDescription)")
        }
        try await secureStore.write(encoded, account: AccountKey.epochs(hostId: peerId))
    }

    /// 持久化推进指定宿主机的 `recv_epoch`。
    public func saveRecvEpoch(peerId: String, epoch: UInt32) async throws {
        var current = try await loadEpochs(hostId: peerId)
        current.recvEpoch = epoch
        let encoded: Data
        do {
            encoded = try encoder.encode(current)
        } catch {
            throw PipiStorageError.encodingFailed("recv_epoch: \(error.localizedDescription)")
        }
        try await secureStore.write(encoded, account: AccountKey.epochs(hostId: peerId))
    }

    /// 解绑并彻底删除指定宿主机的全部本地记录、密钥材料与 `epoch`。
    public func deleteHost(hostId: String) async throws {
        try await secureStore.delete(account: AccountKey.secrets(hostId: hostId))
        try await secureStore.delete(account: AccountKey.epochs(hostId: hostId))
        var hosts = try await listHosts()
        hosts.removeAll { $0.hostId == hostId }
        try await persistHosts(hosts)
        Self.logger.info("deleted paired host \(hostId, privacy: .private)")
    }

    private func persistHosts(_ hosts: [PairedHostRecord]) async throws {
        let data: Data
        do {
            data = try encoder.encode(hosts)
        } catch {
            throw PipiStorageError.encodingFailed("host records: \(error.localizedDescription)")
        }
        try await secureStore.write(data, account: AccountKey.hostList)
    }
}
