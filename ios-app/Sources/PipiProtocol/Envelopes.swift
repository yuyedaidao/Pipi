import Foundation

/// RFC 4648 §5 无 padding Base64URL 编解码工具，确保与 Go `base64.RawURLEncoding` 字节级一致。
public enum Base64URL {
    /// 将原始字节编码为无 `=` 填充的 Base64URL 字符串。
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 严格解码无 `=` 填充的 Base64URL 字符串；若包含非合法字符或 `=` 则返回 `nil`。
    public static func decode(_ string: String) -> Data? {
        guard !string.isEmpty, isValidFormat(string) else {
            return nil
        }
        var standard = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = standard.count % 4
        if remainder == 1 {
            return nil
        }
        if remainder > 0 {
            standard.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: standard)
    }

    /// 校验字符串仅由 `[A-Za-z0-9_-]` 组成且不含 `=` 填充。
    public static func isValidFormat(_ string: String) -> Bool {
        guard !string.isEmpty else { return false }
        for scalar in string.unicodeScalars {
            let value = scalar.value
            let isUpper = value >= 0x41 && value <= 0x5A
            let isLower = value >= 0x61 && value <= 0x7A
            let isDigit = value >= 0x30 && value <= 0x39
            let isURLSafe = value == 0x2D || value == 0x5F
            if !(isUpper || isLower || isDigit || isURLSafe) {
                return false
            }
        }
        return true
    }

    /// 校验字符串是否为合法的固定长度十六进制字符串。
    public static func isValidHex(_ string: String, expectedLength: Int) -> Bool {
        guard string.count == expectedLength else { return false }
        for scalar in string.unicodeScalars {
            let value = scalar.value
            let isDigit = value >= 0x30 && value <= 0x39
            let isLowerHex = value >= 0x61 && value <= 0x66
            let isUpperHex = value >= 0x41 && value <= 0x46
            if !(isDigit || isLowerHex || isUpperHex) {
                return false
            }
        }
        return true
    }
}

/// 外层 E2EE 路由信封（`PROTOCOL.md §2.3` 与 `envelope.schema.json`）。
public struct OuterE2EEEnvelope: Sendable, Codable, Equatable {
    public let version: Int
    public let kind: String
    public let from: String
    public let recipient: String
    public let epoch: UInt32
    public let counter: UInt64
    public let ciphertext: String

    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case kind
        case from
        case recipient = "to"
        case epoch
        case counter
        case ciphertext
    }

    public init(
        version: Int = PipiProtocolConstants.protocolVersion,
        kind: String = PipiProtocolConstants.outerKindE2EE,
        from: String,
        recipient: String,
        epoch: UInt32,
        counter: UInt64,
        ciphertext: String
    ) {
        self.version = version
        self.kind = kind
        self.from = from
        self.recipient = recipient
        self.epoch = epoch
        self.counter = counter
        self.ciphertext = ciphertext
    }

    /// 校验外层信封的版本、类型、路由身份、单调序号与密文编码。
    public func validate() throws {
        guard version == PipiProtocolConstants.protocolVersion else {
            throw PipiProtocolError.invalidVersion(version)
        }
        guard kind == PipiProtocolConstants.outerKindE2EE else {
            throw PipiProtocolError.invalidKind(kind)
        }
        guard !from.isEmpty else {
            throw PipiProtocolError.emptyField("from")
        }
        guard !recipient.isEmpty else {
            throw PipiProtocolError.emptyField("to")
        }
        guard epoch >= 1 else {
            throw PipiProtocolError.invalidEpoch(epoch)
        }
        guard counter >= 1 else {
            throw PipiProtocolError.invalidCounter(counter)
        }
        guard Base64URL.isValidFormat(ciphertext) else {
            throw PipiProtocolError.invalidBase64URL("ciphertext")
        }
    }

    /// 构造协议规定的 AES-256-GCM 附加认证数据（AAD）：`pipi:v1:<kind>:<from>:<to>`。
    public func buildAAD() -> Data {
        Data("pipi:v1:\(kind):\(from):\(recipient)".utf8)
    }
}

/// 中继下发的明文控制错误帧（如 `HOST_OFFLINE` + `lastSeenAt`、`UNAUTHORIZED`、`INVALID_FRAME`）。
public struct RelayControlErrorFrame: Sendable, Codable, Equatable {
    public let version: Int
    public let kind: String
    public let type: String
    public let code: String
    public let hostId: String?
    public let deviceId: String?
    public let lastSeenAt: Int64?
    public let message: String

    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case kind
        case type
        case code
        case hostId
        case deviceId
        case lastSeenAt
        case message
    }

    public init(
        version: Int = PipiProtocolConstants.protocolVersion,
        kind: String = PipiProtocolConstants.outerKindControl,
        type: String = "error",
        code: String,
        hostId: String? = nil,
        deviceId: String? = nil,
        lastSeenAt: Int64? = nil,
        message: String
    ) {
        self.version = version
        self.kind = kind
        self.type = type
        self.code = code
        self.hostId = hostId
        self.deviceId = deviceId
        self.lastSeenAt = lastSeenAt
        self.message = message
    }

    /// 尝试映射为强类型标准错误码。
    public var errorCode: PipiErrorCode? {
        PipiErrorCode(rawValue: code)
    }
}

/// 外层帧轻量头部探测结构体，用于区分 `e2ee` 密文帧与 `control` 控制帧。
public struct OuterFrameHeader: Sendable, Codable, Equatable {
    public let version: Int
    public let kind: String

    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case kind
    }
}

/// 内层统一业务信封（E2EE 解密后的 JSON，`PROTOCOL.md §3.1`）。
public struct InnerEnvelope: Sendable, Codable, Equatable {
    public let version: Int
    public let id: String
    public let type: InnerMessageType
    public let sessionId: String?
    public let timestampMs: Int64
    public let payload: JSONValue

    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case id
        case type
        case sessionId
        case timestampMs = "ts"
        case payload
    }

    public init(
        version: Int = PipiProtocolConstants.protocolVersion,
        id: String,
        type: InnerMessageType,
        sessionId: String? = nil,
        timestampMs: Int64,
        payload: JSONValue = .object([:])
    ) {
        self.version = version
        self.id = id
        self.type = type
        self.sessionId = sessionId
        self.timestampMs = timestampMs
        self.payload = payload
    }

    /// 使用强类型 `Encodable` Payload 构造内层业务信封并执行结构校验。
    public static func make<T: Encodable>(
        id: String = InnerEnvelope.generateMessageID(),
        type: InnerMessageType,
        sessionId: String? = nil,
        timestampMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        payload: T
    ) throws -> InnerEnvelope {
        let jsonPayload = try JSONValue.fromEncodable(payload)
        let envelope = InnerEnvelope(
            version: PipiProtocolConstants.protocolVersion,
            id: id,
            type: type,
            sessionId: sessionId,
            timestampMs: timestampMs,
            payload: jsonPayload
        )
        try envelope.validate()
        return envelope
    }

    /// 构造空对象 payload 的内层业务信封（如 `session.list`、`session.abort`）。
    public static func makeEmpty(
        id: String = InnerEnvelope.generateMessageID(),
        type: InnerMessageType,
        sessionId: String? = nil,
        timestampMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> InnerEnvelope {
        let envelope = InnerEnvelope(
            version: PipiProtocolConstants.protocolVersion,
            id: id,
            type: type,
            sessionId: sessionId,
            timestampMs: timestampMs,
            payload: .object([:])
        )
        try envelope.validate()
        return envelope
    }

    /// 生成全局唯一的客户端请求消息 ID。
    public static func generateMessageID(prefix: String = "msg") -> String {
        let compact = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return "\(prefix)_\(compact.prefix(16))"
    }

    /// 校验内层业务信封的基础合法性。
    public func validate() throws {
        guard version == PipiProtocolConstants.protocolVersion else {
            throw PipiProtocolError.invalidVersion(version)
        }
        guard !id.isEmpty else {
            throw PipiProtocolError.emptyField("id")
        }
        guard timestampMs >= 0 else {
            throw PipiProtocolError.invalidTimestamp(timestampMs)
        }
        guard case .object = payload else {
            throw PipiProtocolError.payloadNotObject
        }
    }

    /// 将 `payload` 解码为目标强类型结构体。
    public func decodePayload<T: Decodable>(_ targetType: T.Type) throws -> T {
        try payload.decode(targetType)
    }
}

/// `pipid pair` 生成的扫码配对二维码 JSON 载荷（`PROTOCOL.md §2.1`）。
public struct QRPairingPayload: Sendable, Codable, Equatable {
    public let version: Int
    public let hostId: String
    public let hostName: String
    public let hostOS: HostOS
    public let relayUrl: String?
    public let directUrl: String?
    public let hostPubKey: String
    public let pairCode: String
    public let expiresAt: Int64

    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case hostId
        case hostName
        case hostOS = "os"
        case relayUrl
        case directUrl
        case hostPubKey
        case pairCode
        case expiresAt
    }

    public init(
        version: Int = PipiProtocolConstants.protocolVersion,
        hostId: String,
        hostName: String,
        hostOS: HostOS,
        relayUrl: String?,
        directUrl: String?,
        hostPubKey: String,
        pairCode: String,
        expiresAt: Int64
    ) {
        self.version = version
        self.hostId = hostId
        self.hostName = hostName
        self.hostOS = hostOS
        self.relayUrl = relayUrl
        self.directUrl = directUrl
        self.hostPubKey = hostPubKey
        self.pairCode = pairCode
        self.expiresAt = expiresAt
    }

    /// 校验配对载荷全部安全边界（公钥 43 字符 Base64URL、配对码 64 位 Hex、非负时间戳）。
    public func validate() throws {
        guard version == PipiProtocolConstants.protocolVersion else {
            throw PipiProtocolError.invalidVersion(version)
        }
        guard !hostId.isEmpty else {
            throw PipiProtocolError.emptyField("hostId")
        }
        guard !hostName.isEmpty else {
            throw PipiProtocolError.emptyField("hostName")
        }
        guard hostPubKey.count == PipiProtocolConstants.pubKeyBase64URLLength,
              Base64URL.isValidFormat(hostPubKey)
        else {
            throw PipiProtocolError.invalidPublicKeyFormat
        }
        guard Base64URL.isValidHex(pairCode, expectedLength: PipiProtocolConstants.pairCodeHexLength) else {
            throw PipiProtocolError.invalidPairCodeFormat
        }
        guard expiresAt >= 0 else {
            throw PipiProtocolError.invalidTimestamp(expiresAt)
        }
    }

    /// 判断配对二维码在指定时刻是否已过期。
    public func isExpired(at now: Date = Date()) -> Bool {
        Int64(now.timeIntervalSince1970 * 1000) >= expiresAt
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(hostId, forKey: .hostId)
        try container.encode(hostName, forKey: .hostName)
        try container.encode(hostOS, forKey: .hostOS)
        try container.encode(relayUrl, forKey: .relayUrl)
        try container.encode(directUrl, forKey: .directUrl)
        try container.encode(hostPubKey, forKey: .hostPubKey)
        try container.encode(pairCode, forKey: .pairCode)
        try container.encode(expiresAt, forKey: .expiresAt)
    }
}

/// iOS 扫码后向 `POST /v1/pair/claim` 提交的配对请求体（严格对齐 `relay/internal/pair/pair.go`）。
public struct PairClaimRequest: Sendable, Codable, Equatable {
    public let hostId: String
    public let pairCodeHash: String
    public let deviceId: String
    public let deviceName: String
    public let bundleId: String
    public let devicePubKey: String
    public let proof: String

    public init(
        hostId: String,
        pairCodeHash: String,
        deviceId: String,
        deviceName: String,
        bundleId: String = PipiProtocolConstants.bundleID,
        devicePubKey: String,
        proof: String
    ) {
        self.hostId = hostId
        self.pairCodeHash = pairCodeHash
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.bundleId = bundleId
        self.devicePubKey = devicePubKey
        self.proof = proof
    }
}

/// `POST /v1/pair/claim` 宿主机批准后返回的响应体。
public struct PairClaimResponse: Sendable, Codable, Equatable {
    public let hostId: String
    public let deviceId: String
    public let relayDeviceToken: String

    public init(hostId: String, deviceId: String, relayDeviceToken: String) {
        self.hostId = hostId
        self.deviceId = deviceId
        self.relayDeviceToken = relayDeviceToken
    }
}

/// 中继 HTTP 接口统一错误响应体。
public struct RelayAPIErrorBody: Sendable, Codable, Equatable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

/// `GET /healthz` 响应体（用于设置页 iOS Doctor 连通性自检）。
public struct RelayHealthResponse: Sendable, Codable, Equatable {
    public let isOK: Bool
    public let version: String
    public let apnsEnabled: Bool
    public let timestampMs: Int64

    private enum CodingKeys: String, CodingKey {
        case isOK = "ok"
        case version
        case apnsEnabled
        case timestampMs = "ts"
    }

    public init(isOK: Bool, version: String, apnsEnabled: Bool, timestampMs: Int64) {
        self.isOK = isOK
        self.version = version
        self.apnsEnabled = apnsEnabled
        self.timestampMs = timestampMs
    }
}
