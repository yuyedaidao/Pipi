import CryptoKit
import Foundation
import PipiProtocol

/// E2EE 密码学协议常量（与 Go `daemon/internal/crypto/` 字节级一致）。
public enum E2EEConstants {
    public static let keySize = 32
    public static let nonceSize = 12
    public static let gcmTagSize = 16
    public static let hkdfInfoC2H = "pipi-e2ee-v1-c2h"
    public static let hkdfInfoH2C = "pipi-e2ee-v1-h2c"
    public static let aadPrefix = "pipi:v1:"
    /// 当 `epoch` 接近 `UInt32.max`（剩余 65535 次重启/重连窗口）时提示重新配对轮换密钥。
    public static let epochRotationWarningThreshold: UInt32 = .max - UInt32(UInt16.max)
}

/// 端点通信角色，用于严格绑定发送/接收方向密钥，防止密文反射攻击。
public enum E2EERole: Sendable, Equatable {
    /// 移动端客户端（iOS App）：发送使用 `keyC2H`，接收使用 `keyH2C`。
    case client
    /// 宿主机守护进程（`pipid`）：发送使用 `keyH2C`，接收使用 `keyC2H`（主要用于双端交叉测试）。
    case host
}

/// 封装 Apple `CryptoKit` X25519 密钥对，并实现日志脱敏。
public struct E2EEKeyPair: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let privateKey: Curve25519.KeyAgreement.PrivateKey

    /// 使用系统密码学随机源生成新的 X25519 密钥对。
    public init() {
        privateKey = Curve25519.KeyAgreement.PrivateKey()
    }

    /// 从 32 字节原始私钥构造 X25519 密钥对。
    public init(privateKeyData: Data) throws {
        guard privateKeyData.count == E2EEConstants.keySize else {
            throw PipiCryptoError.invalidKeyLength(expected: E2EEConstants.keySize, actual: privateKeyData.count)
        }
        do {
            privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKeyData)
        } catch {
            throw PipiCryptoError.invalidKeyLength(expected: E2EEConstants.keySize, actual: privateKeyData.count)
        }
    }

    /// 从 64 位十六进制字符串构造 X25519 密钥对（用于黄金向量验算）。
    public init(privateKeyHex: String) throws {
        let data = try HexCodec.decode(privateKeyHex)
        try self.init(privateKeyData: data)
    }

    /// 32 字节原始私钥（仅限写入受硬件隔离的 Keychain，绝不打印日志）。
    public var rawPrivateKeyData: Data {
        privateKey.rawRepresentation
    }

    /// 32 字节原始公钥。
    public var rawPublicKeyData: Data {
        privateKey.publicKey.rawRepresentation
    }

    /// 43 字符无 padding Base64URL 编码公钥。
    public var publicKeyBase64URL: String {
        Base64URL.encode(rawPublicKeyData)
    }

    public var description: String {
        "E2EEKeyPair[REDACTED]"
    }

    public var debugDescription: String {
        "E2EEKeyPair[REDACTED]"
    }
}

/// 双向 256-bit AES-GCM 会话密钥对（脱敏实现，永不在日志中输出明文字节）。
public struct E2EESessionKeys: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Client (iOS) -> Host (`pipid`)
    public let keyC2H: Data
    /// Host (`pipid`) -> Client (iOS)
    public let keyH2C: Data

    public init(keyC2H: Data, keyH2C: Data) throws {
        guard keyC2H.count == E2EEConstants.keySize else {
            throw PipiCryptoError.invalidKeyLength(expected: E2EEConstants.keySize, actual: keyC2H.count)
        }
        guard keyH2C.count == E2EEConstants.keySize else {
            throw PipiCryptoError.invalidKeyLength(expected: E2EEConstants.keySize, actual: keyH2C.count)
        }
        self.keyC2H = keyC2H
        self.keyH2C = keyH2C
    }

    /// 按端点角色返回绑定的 `(sendKey, recvKey)`。
    public func symmetricKeys(for role: E2EERole) -> (sendKey: SymmetricKey, recvKey: SymmetricKey) {
        switch role {
        case .client:
            return (SymmetricKey(data: keyC2H), SymmetricKey(data: keyH2C))
        case .host:
            return (SymmetricKey(data: keyH2C), SymmetricKey(data: keyC2H))
        }
    }

    public var description: String {
        "E2EESessionKeys[REDACTED]"
    }

    public var debugDescription: String {
        "E2EESessionKeys[REDACTED]"
    }
}

/// 十六进制编解码工具。
public enum HexCodec {
    private static let hexDigits = Array("0123456789abcdef".utf8)

    public static func encode(_ data: Data) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(data.count * 2)
        for byte in data {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func decode(_ hex: String) throws -> Data {
        let utf8 = Array(hex.utf8)
        guard !utf8.isEmpty, utf8.count.isMultiple(of: 2) else {
            throw PipiCryptoError.invalidHexEncoding
        }
        var output = Data()
        output.reserveCapacity(utf8.count / 2)
        var index = 0
        while index < utf8.count {
            guard let high = nibble(utf8[index]), let low = nibble(utf8[index + 1]) else {
                throw PipiCryptoError.invalidHexEncoding
            }
            output.append((high << 4) | low)
            index += 2
        }
        return output
    }

    private static func nibble(_ ascii: UInt8) -> UInt8? {
        switch ascii {
        case 0x30 ... 0x39: return ascii - 0x30
        case 0x61 ... 0x66: return ascii - 0x61 + 10
        case 0x41 ... 0x46: return ascii - 0x41 + 10
        default: return nil
        }
    }
}

/// X25519 + SHA-256 + HMAC-SHA256 + HKDF-SHA256 配对与密钥派生原语。
public enum E2EEKeyDerivation {
    /// 解析 43 字符无 padding Base64URL 编码的 X25519 公钥。
    public static func parsePublicKey(base64URL: String) throws -> Curve25519.KeyAgreement.PublicKey {
        guard base64URL.count == PipiProtocolConstants.pubKeyBase64URLLength,
              let raw = Base64URL.decode(base64URL)
        else {
            throw PipiCryptoError.invalidBase64URL
        }
        guard raw.count == E2EEConstants.keySize else {
            throw PipiCryptoError.invalidKeyLength(expected: E2EEConstants.keySize, actual: raw.count)
        }
        do {
            return try Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw)
        } catch {
            throw PipiCryptoError.invalidKeyLength(expected: E2EEConstants.keySize, actual: raw.count)
        }
    }

    /// 校验配对码是否为 64 位十六进制字符串。
    public static func validatePairCode(_ pairCode: String) throws {
        guard Base64URL.isValidHex(pairCode, expectedLength: PipiProtocolConstants.pairCodeHexLength) else {
            throw PipiCryptoError.invalidPairCode
        }
    }

    /// 按 `PROTOCOL.md §2.2` 计算 `hex(SHA-256(UTF-8(pairCode)))`。
    public static func hashPairCode(_ pairCode: String) throws -> String {
        try validatePairCode(pairCode)
        let digest = SHA256.hash(data: Data(pairCode.utf8))
        return HexCodec.encode(Data(digest))
    }

    /// 按 `PROTOCOL.md §2.2` 计算配对认证标签：
    /// `base64url(HMAC-SHA256(key=UTF-8(pairCode), msg=UTF-8(hostId || deviceId || devicePubKeyB64)))`。
    public static func computePairingProof(
        pairCode: String,
        hostId: String,
        deviceId: String,
        devicePubKeyBase64URL: String
    ) throws -> String {
        try validatePairCode(pairCode)
        guard !hostId.isEmpty, !deviceId.isEmpty else {
            throw PipiCryptoError.invalidPairingProof
        }
        _ = try parsePublicKey(base64URL: devicePubKeyBase64URL)

        let key = SymmetricKey(data: Data(pairCode.utf8))
        let message = Data("\(hostId)\(deviceId)\(devicePubKeyBase64URL)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: key)
        return Base64URL.encode(Data(mac))
    }

    /// 常量时间校验配对 `proof`。
    public static func verifyPairingProof(
        pairCode: String,
        hostId: String,
        deviceId: String,
        devicePubKeyBase64URL: String,
        proofBase64URL: String
    ) throws {
        try validatePairCode(pairCode)
        guard !hostId.isEmpty, !deviceId.isEmpty else {
            throw PipiCryptoError.invalidPairingProof
        }
        _ = try parsePublicKey(base64URL: devicePubKeyBase64URL)
        guard let proofData = Base64URL.decode(proofBase64URL) else {
            throw PipiCryptoError.invalidPairingProof
        }

        let key = SymmetricKey(data: Data(pairCode.utf8))
        let message = Data("\(hostId)\(deviceId)\(devicePubKeyBase64URL)".utf8)
        guard HMAC<SHA256>.isValidAuthenticationCode(proofData, authenticating: message, using: key) else {
            throw PipiCryptoError.invalidPairingProof
        }
    }

    /// 执行 X25519 ECDH 密钥协商，返回 32 字节共享密钥字节。
    public static func deriveSharedSecret(
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        peerPublicKey: Curve25519.KeyAgreement.PublicKey
    ) throws -> Data {
        do {
            let shared = try localPrivateKey.sharedSecretFromKeyAgreement(with: peerPublicKey)
            return shared.withUnsafeBytes { Data($0) }
        } catch {
            throw PipiCryptoError.decryptFailed("X25519 ECDH 密钥协商失败")
        }
    }

    /// 基于本端 X25519 私钥、对端公钥与一次性 `pairCode` 派生双向 E2EE 对称密钥。
    public static func deriveSessionKeys(
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        peerPublicKey: Curve25519.KeyAgreement.PublicKey,
        pairCode: String
    ) throws -> E2EESessionKeys {
        let sharedSecret = try deriveSharedSecret(localPrivateKey: localPrivateKey, peerPublicKey: peerPublicKey)
        return try deriveSessionKeys(sharedSecret: sharedSecret, pairCode: pairCode)
    }

    /// 从 32 字节 ECDH 共享密钥与 `pairCode` 执行 HKDF-SHA256 双向派生。
    /// 性能优化：单次 `HKDF.extract` 生成 PRK，再分别针对 `c2h` 与 `h2c` 执行 `expand`。
    public static func deriveSessionKeys(sharedSecret: Data, pairCode: String) throws -> E2EESessionKeys {
        guard sharedSecret.count == E2EEConstants.keySize else {
            throw PipiCryptoError.invalidKeyLength(expected: E2EEConstants.keySize, actual: sharedSecret.count)
        }
        try validatePairCode(pairCode)

        let ikm = SymmetricKey(data: sharedSecret)
        let salt = Data(pairCode.utf8)
        let prk = HKDF<SHA256>.extract(inputKeyMaterial: ikm, salt: salt)

        let keyC2H = HKDF<SHA256>.expand(
            pseudoRandomKey: prk,
            info: Data(E2EEConstants.hkdfInfoC2H.utf8),
            outputByteCount: E2EEConstants.keySize
        )
        let keyH2C = HKDF<SHA256>.expand(
            pseudoRandomKey: prk,
            info: Data(E2EEConstants.hkdfInfoH2C.utf8),
            outputByteCount: E2EEConstants.keySize
        )

        let c2hData = keyC2H.withUnsafeBytes { Data($0) }
        let h2cData = keyH2C.withUnsafeBytes { Data($0) }
        return try E2EESessionKeys(keyC2H: c2hData, keyH2C: h2cData)
    }
}
