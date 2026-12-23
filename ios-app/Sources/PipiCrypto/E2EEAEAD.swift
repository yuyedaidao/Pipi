import CryptoKit
import Foundation
import PipiProtocol

/// 无状态加密帧路由与序号参数（避免过长函数签名并增强类型安全）。
public struct E2EEFrameHeader: Sendable, Equatable {
    public let from: String
    public let recipient: String
    public let epoch: UInt32
    public let counter: UInt64

    public init(from: String, recipient: String, epoch: UInt32, counter: UInt64) {
        self.from = from
        self.recipient = recipient
        self.epoch = epoch
        self.counter = counter
    }
}

/// 无状态 AES-256-GCM 帧加解密原语（严格对齐 `PROTOCOL.md §2.3` 与 `e2ee_v1.json`）。
public enum E2EEAEAD {
    /// 构造 12 字节大端序 Nonce：`uint32_be(epoch) || uint64_be(counter)`。
    public static func buildNonceData(epoch: UInt32, counter: UInt64) throws -> Data {
        guard epoch >= 1 else {
            throw PipiCryptoError.invalidNonceComponent("epoch 必须 >= 1")
        }
        guard counter >= 1 else {
            throw PipiCryptoError.invalidNonceComponent("counter 必须 >= 1")
        }
        var bytes = Data()
        bytes.reserveCapacity(E2EEConstants.nonceSize)
        var bigEpoch = epoch.bigEndian
        var bigCounter = counter.bigEndian
        withUnsafeBytes(of: &bigEpoch) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: &bigCounter) { bytes.append(contentsOf: $0) }
        return bytes
    }

    /// 构造 AAD：`UTF-8("pipi:v1:<kind>:<from>:<to>")`。
    public static func buildAAD(kind: String, from: String, recipient: String) -> Data {
        Data("\(E2EEConstants.aadPrefix)\(kind):\(from):\(recipient)".utf8)
    }

    /// 使用给定方向密钥执行无状态 AES-256-GCM 加密，输出标准外层路由信封。
    /// 密文字段布局为 `base64url(ciphertext || 16B GCM tag)`（不含 nonce 前缀）。
    public static func sealFrame(
        key: SymmetricKey,
        header: E2EEFrameHeader,
        plaintext: Data
    ) throws -> OuterE2EEEnvelope {
        guard !header.from.isEmpty, !header.recipient.isEmpty else {
            throw PipiCryptoError.invalidNonceComponent("from/to 不能为空")
        }
        let nonceData = try buildNonceData(epoch: header.epoch, counter: header.counter)
        let nonce: AES.GCM.Nonce
        do {
            nonce = try AES.GCM.Nonce(data: nonceData)
        } catch {
            throw PipiCryptoError.invalidNonceComponent("构造 AES.GCM.Nonce 失败")
        }

        let aad = buildAAD(
            kind: PipiProtocolConstants.outerKindE2EE,
            from: header.from,
            recipient: header.recipient
        )
        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        } catch {
            throw PipiCryptoError.decryptFailed("AES-256-GCM 加密失败")
        }

        var combined = Data()
        combined.reserveCapacity(sealedBox.ciphertext.count + sealedBox.tag.count)
        combined.append(sealedBox.ciphertext)
        combined.append(sealedBox.tag)

        return OuterE2EEEnvelope(
            version: PipiProtocolConstants.protocolVersion,
            kind: PipiProtocolConstants.outerKindE2EE,
            from: header.from,
            recipient: header.recipient,
            epoch: header.epoch,
            counter: header.counter,
            ciphertext: Base64URL.encode(combined)
        )
    }

    /// 使用给定方向密钥校验信封格式、AAD 绑定并解密密文（不含状态机重放检查）。
    /// 任何外层字段篡改、方向密钥错误或标签认证失败均统一抛出 `.decryptFailed`（映射 `E2EE_DECRYPT_FAILED`）。
    public static func openFrame(key: SymmetricKey, envelope: OuterE2EEEnvelope) throws -> Data {
        do {
            try envelope.validate()
        } catch {
            throw PipiCryptoError.decryptFailed("外层 E2EE 信封格式无效: \(error.localizedDescription)")
        }

        guard let rawCombined = Base64URL.decode(envelope.ciphertext) else {
            throw PipiCryptoError.decryptFailed("密文 Base64URL 解码失败")
        }
        guard rawCombined.count >= E2EEConstants.gcmTagSize else {
            throw PipiCryptoError.decryptFailed("密文长度不足 16 字节 GCM 认证标签")
        }

        let nonceData: Data
        do {
            nonceData = try buildNonceData(epoch: envelope.epoch, counter: envelope.counter)
        } catch {
            throw PipiCryptoError.decryptFailed("无效的 Nonce 参数")
        }

        let splitIndex = rawCombined.count - E2EEConstants.gcmTagSize
        let ciphertext = rawCombined.prefix(splitIndex)
        let tag = rawCombined.suffix(E2EEConstants.gcmTagSize)
        let aad = buildAAD(kind: envelope.kind, from: envelope.from, recipient: envelope.recipient)

        do {
            let nonce = try AES.GCM.Nonce(data: nonceData)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw PipiCryptoError.decryptFailed("AES-256-GCM 认证或解密失败")
        }
    }
}
