import CryptoKit
import Foundation
import OSLog
import PipiProtocol

/// 每个配对对端的持久化 `epoch` 存储抽象（iOS 生产实现为 Keychain `AfterFirstUnlockThisDeviceOnly`）。
///
/// 安全契约：
/// - `saveSendEpoch` 必须在加密本次连接第一帧前完成持久化落盘；落盘失败必须 Fail-Closed 拒绝加密。
/// - `saveRecvEpoch` 仅在接收端观察到更高 `epoch` 且通过 AES-256-GCM 认证后调用（每个连接代际仅落盘一次）。
public protocol EpochPersistence: Sendable {
    func saveSendEpoch(peerId: String, epoch: UInt32) async throws
    func saveRecvEpoch(peerId: String, epoch: UInt32) async throws
}

/// 并发安全的内存版 `EpochPersistence`（用于单元测试与 Fail-Closed 失败注入）。
public actor InMemoryEpochPersistence: EpochPersistence {
    private var sendEpochs: [String: UInt32] = [:]
    private var recvEpochs: [String: UInt32] = [:]
    private var failNextSendSave = false
    private var failNextRecvSave = false

    public init() {}

    public func setFailNextSendSave(_ shouldFail: Bool) {
        failNextSendSave = shouldFail
    }

    public func setFailNextRecvSave(_ shouldFail: Bool) {
        failNextRecvSave = shouldFail
    }

    public func saveSendEpoch(peerId: String, epoch: UInt32) async throws {
        if failNextSendSave {
            failNextSendSave = false
            throw PipiCryptoError.persistenceFailed("simulated send_epoch write failure")
        }
        sendEpochs[peerId] = epoch
    }

    public func saveRecvEpoch(peerId: String, epoch: UInt32) async throws {
        if failNextRecvSave {
            failNextRecvSave = false
            throw PipiCryptoError.persistenceFailed("simulated recv_epoch write failure")
        }
        recvEpochs[peerId] = epoch
    }

    public func epochs(for peerId: String) -> (sendEpoch: UInt32, recvEpoch: UInt32) {
        (sendEpochs[peerId] ?? 0, recvEpochs[peerId] ?? 0)
    }
}

/// 纯字典序 `(epoch, counter)` 接收防重放窗口。
public struct ReplayWindow: Sendable, Equatable {
    public private(set) var lastEpoch: UInt32
    public private(set) var lastCounter: UInt64

    public init(lastEpoch: UInt32 = 0, lastCounter: UInt64 = 0) {
        self.lastEpoch = lastEpoch
        self.lastCounter = lastCounter
    }

    /// 从持久化 `recv_epoch` 恢复防重放窗口。
    /// 当恢复的 `persistedRecvEpoch > 0` 时，将 `lastCounter` 置为 `UInt64.max`，
    /// 彻底封死 App 重启后旧同一 `epoch` 内的历史帧重放。
    public init(persistedRecvEpoch: UInt32) {
        if persistedRecvEpoch == 0 {
            lastEpoch = 0
            lastCounter = 0
        } else {
            lastEpoch = persistedRecvEpoch
            lastCounter = UInt64.max
        }
    }

    /// 无副作用严格字典序检查：`(epoch > lastEpoch) || (epoch == lastEpoch && counter > lastCounter)`。
    public func check(epoch: UInt32, counter: UInt64) throws {
        guard epoch >= 1, counter >= 1 else {
            throw PipiCryptoError.replayDetected(
                epoch: epoch,
                counter: counter,
                lastEpoch: lastEpoch,
                lastCounter: lastCounter
            )
        }
        let isStrictlyGreater = (epoch > lastEpoch) || (epoch == lastEpoch && counter > lastCounter)
        guard isStrictlyGreater else {
            throw PipiCryptoError.replayDetected(
                epoch: epoch,
                counter: counter,
                lastEpoch: lastEpoch,
                lastCounter: lastCounter
            )
        }
    }

    /// 在密文通过 AES-256-GCM 认证后推进窗口游标。
    public mutating func commit(epoch: UInt32, counter: UInt64) {
        lastEpoch = epoch
        lastCounter = counter
    }
}

/// `E2EESession` 内部代际与计数器的只读快照（用于诊断页、日志与测试断言）。
public struct E2EESessionSnapshot: Sendable, Equatable {
    public let sendEpoch: UInt32
    public let nextSendCounter: UInt64
    public let isSendEpochReady: Bool
    public let lastRecvEpoch: UInt32
    public let lastRecvCounter: UInt64
    public let needsKeyRotation: Bool
}

/// 单个已配对对端的双向 E2EE 状态机会话（Swift 6 `actor` 严格串行隔离）。
///
/// 防重入与安全不变量：
/// 1. 建连/重启必须先调用 `advanceSendEpoch()` 完成 `send_epoch += 1` 持久化落盘；写盘期间拒绝加密，写盘失败保持 Fail-Closed。
/// 2. 接收流程：路由绑定校验 → 无副作用重放预检 → 同步 AES-256-GCM 认证 → 跨代际写盘 → 写盘返回后二次校验防 actor 重入 → 提交游标。
public actor E2EESession {
    private static let logger = Logger(subsystem: PipiProtocolConstants.bundleID, category: "E2EESession")

    public let role: E2EERole
    public let localId: String
    public let peerId: String

    private let sendKey: SymmetricKey
    private let recvKey: SymmetricKey
    private let epochStore: (any EpochPersistence)?

    private var sendEpoch: UInt32
    private var nextSendCounter: UInt64 = 0
    private var isSendReady = false
    private var isAdvancingSendEpoch = false
    private var recvWindow: ReplayWindow

    public init(
        role: E2EERole = .client,
        localId: String,
        peerId: String,
        keys: E2EESessionKeys,
        persistedSendEpoch: UInt32 = 0,
        persistedRecvEpoch: UInt32 = 0,
        epochStore: (any EpochPersistence)? = nil
    ) throws {
        guard !localId.isEmpty, !peerId.isEmpty else {
            throw PipiCryptoError.invalidNonceComponent("localId 与 peerId 不能为空")
        }
        self.role = role
        self.localId = localId
        self.peerId = peerId
        let directional = keys.symmetricKeys(for: role)
        sendKey = directional.sendKey
        recvKey = directional.recvKey
        self.epochStore = epochStore
        sendEpoch = persistedSendEpoch
        recvWindow = ReplayWindow(persistedRecvEpoch: persistedRecvEpoch)
    }

    /// 每次进程启动或重新建立 WebSocket 连接时调用：
    /// 先执行 `send_epoch += 1` 并完成持久化落盘，成功后重置 `counter = 1` 解锁发送。
    @discardableResult
    public func advanceSendEpoch() async throws -> UInt32 {
        guard !isAdvancingSendEpoch else {
            throw PipiCryptoError.sendEpochNotReady
        }
        guard sendEpoch < UInt32.max else {
            Self.logger.error("e2ee send_epoch exhausted for peer \(self.peerId, privacy: .private)")
            throw PipiCryptoError.epochExhausted
        }

        let nextEpoch = sendEpoch + 1
        // 落盘期间显式闭锁发送并标记推进中，彻底消除 actor 重入竞态
        isSendReady = false
        isAdvancingSendEpoch = true
        defer { isAdvancingSendEpoch = false }

        if let epochStore {
            do {
                try await epochStore.saveSendEpoch(peerId: peerId, epoch: nextEpoch)
            } catch {
                Self.logger.error("persist send_epoch failed for peer \(self.peerId, privacy: .private)")
                throw PipiCryptoError.persistenceFailed(error.localizedDescription)
            }
        }

        sendEpoch = nextEpoch
        nextSendCounter = 1
        isSendReady = true

        if nextEpoch >= E2EEConstants.epochRotationWarningThreshold {
            Self.logger.warning("send_epoch approaching UInt32 limit; advise re-pairing")
        } else {
            Self.logger.debug("advanced send_epoch to \(nextEpoch, privacy: .public)")
        }
        return nextEpoch
    }

    /// 使用当前连接代际与严格递增的 `counter` 加密任意明文字节。
    public func seal(_ plaintext: Data) throws -> OuterE2EEEnvelope {
        guard isSendReady, !isAdvancingSendEpoch, sendEpoch >= 1, nextSendCounter >= 1 else {
            throw PipiCryptoError.sendEpochNotReady
        }
        guard nextSendCounter < UInt64.max else {
            throw PipiCryptoError.counterExhausted
        }
        let epoch = sendEpoch
        let counter = nextSendCounter
        nextSendCounter += 1
        let header = E2EEFrameHeader(
            from: localId,
            recipient: peerId,
            epoch: epoch,
            counter: counter
        )
        return try E2EEAEAD.sealFrame(key: sendKey, header: header, plaintext: plaintext)
    }

    /// 校验、序列化并加密一条内层业务信封。
    public func sealInner(_ inner: InnerEnvelope) throws -> OuterE2EEEnvelope {
        try inner.validate()
        let raw = try JSONEncoder().encode(inner)
        return try seal(raw)
    }

    /// 校验路由身份、严格字典序防重放与 AES-256-GCM 认证解密。
    public func open(_ envelope: OuterE2EEEnvelope) async throws -> Data {
        do {
            try envelope.validate()
        } catch {
            throw PipiCryptoError.decryptFailed("外层信封无效: \(error.localizedDescription)")
        }
        guard envelope.from == peerId, envelope.recipient == localId else {
            Self.logger.warning("e2ee routing identity mismatch")
            throw PipiCryptoError.decryptFailed("外层路由身份与当前对端不匹配")
        }

        // 1. 无副作用重放预检
        try recvWindow.check(epoch: envelope.epoch, counter: envelope.counter)

        // 2. 同步 AES-256-GCM 解密与 AAD 认证（若伪造高 epoch 包，在此直接拒绝，绝不污染游标）
        let plaintext = try E2EEAEAD.openFrame(key: recvKey, envelope: envelope)

        // 3. 跨代际增长时落盘新 recv_epoch；await 返回后二次校验防 actor 重入乱序覆盖
        if envelope.epoch > recvWindow.lastEpoch, let epochStore {
            do {
                try await epochStore.saveRecvEpoch(peerId: peerId, epoch: envelope.epoch)
            } catch {
                Self.logger.error("persist recv_epoch failed for peer \(self.peerId, privacy: .private)")
                throw PipiCryptoError.persistenceFailed(error.localizedDescription)
            }
            try recvWindow.check(epoch: envelope.epoch, counter: envelope.counter)
        }

        // 4. 提交游标
        recvWindow.commit(epoch: envelope.epoch, counter: envelope.counter)
        return plaintext
    }

    /// 解密并反序列化、校验内层业务信封。
    public func openInner(_ envelope: OuterE2EEEnvelope) async throws -> InnerEnvelope {
        let plaintext = try await open(envelope)
        do {
            let inner = try JSONDecoder().decode(InnerEnvelope.self, from: plaintext)
            try inner.validate()
            return inner
        } catch {
            throw PipiCryptoError.decryptFailed("解密后的内层 JSON 结构无效: \(error.localizedDescription)")
        }
    }

    /// 返回当前会话状态只读快照。
    public func snapshot() -> E2EESessionSnapshot {
        E2EESessionSnapshot(
            sendEpoch: sendEpoch,
            nextSendCounter: nextSendCounter,
            isSendEpochReady: isSendReady,
            lastRecvEpoch: recvWindow.lastEpoch,
            lastRecvCounter: recvWindow.lastCounter,
            needsKeyRotation: sendEpoch >= E2EEConstants.epochRotationWarningThreshold
                || recvWindow.lastEpoch >= E2EEConstants.epochRotationWarningThreshold
        )
    }
}
