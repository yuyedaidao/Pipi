import Foundation
import PipiProtocol

/// 已配对宿主机的非敏感展示与诊断元数据。
public struct PairedHostRecord: Sendable, Codable, Equatable, Identifiable {
    public var id: String {
        hostId
    }

    public let hostId: String
    public var hostName: String
    public let hostOS: HostOS
    public let relayUrl: String?
    public let directUrl: String?
    public let hostPubKey: String
    public let pairedAt: Int64
    public var lastSeenAt: Int64?

    public init(
        hostId: String,
        hostName: String,
        hostOS: HostOS,
        relayUrl: String?,
        directUrl: String?,
        hostPubKey: String,
        pairedAt: Int64,
        lastSeenAt: Int64? = nil
    ) {
        self.hostId = hostId
        self.hostName = hostName
        self.hostOS = hostOS
        self.relayUrl = relayUrl
        self.directUrl = directUrl
        self.hostPubKey = hostPubKey
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
    }
}

/// 已配对宿主机的全部敏感密码学材料（仅存于硬件隔离 Keychain，日志脱敏）。
public struct PairedHostSecrets: Sendable, Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let devicePrivKey: Data
    public let keyC2H: Data
    public let keyH2C: Data
    public let relayDeviceToken: String

    public init(
        devicePrivKey: Data,
        keyC2H: Data,
        keyH2C: Data,
        relayDeviceToken: String
    ) {
        self.devicePrivKey = devicePrivKey
        self.keyC2H = keyC2H
        self.keyH2C = keyH2C
        self.relayDeviceToken = relayDeviceToken
    }

    public var description: String {
        "PairedHostSecrets[REDACTED]"
    }

    public var debugDescription: String {
        "PairedHostSecrets[REDACTED]"
    }
}

/// 单个宿主机持久化保存的 E2EE `(sendEpoch, recvEpoch)` 代际游标。
public struct HostEpochState: Sendable, Codable, Equatable {
    public var sendEpoch: UInt32
    public var recvEpoch: UInt32

    public init(sendEpoch: UInt32 = 0, recvEpoch: UInt32 = 0) {
        self.sendEpoch = sendEpoch
        self.recvEpoch = recvEpoch
    }
}
