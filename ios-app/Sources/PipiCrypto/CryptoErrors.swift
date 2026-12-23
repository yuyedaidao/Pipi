import Foundation
import PipiProtocol

/// Pipi E2EE 密码学引擎强类型错误，完整映射 `PROTOCOL.md §7` 标准安全错误码。
public enum PipiCryptoError: Error, Sendable, Equatable, LocalizedError {
    case invalidKeyLength(expected: Int, actual: Int)
    case invalidHexEncoding
    case invalidBase64URL
    case invalidPairCode
    case invalidPairingProof
    case invalidNonceComponent(String)
    case decryptFailed(String)
    case replayDetected(epoch: UInt32, counter: UInt64, lastEpoch: UInt32, lastCounter: UInt64)
    case sendEpochNotReady
    case epochExhausted
    case counterExhausted
    case persistenceFailed(String)

    /// 映射到跨端标准错误码（如 `E2EE_DECRYPT_FAILED`、`REPLAY_DETECTED`、`PAIR_CODE_INVALID`）。
    public var protocolErrorCode: PipiErrorCode? {
        switch self {
        case .invalidPairCode, .invalidPairingProof:
            return .pairCodeInvalid
        case .decryptFailed:
            return .e2eeDecryptFailed
        case .replayDetected:
            return .replayDetected
        default:
            return nil
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .invalidKeyLength(expected, actual):
            return "密钥长度不合法：期望 \(expected) 字节，实际 \(actual) 字节"
        case .invalidHexEncoding:
            return "十六进制密钥编码格式无效"
        case .invalidBase64URL:
            return "无 padding Base64URL 编码格式无效"
        case .invalidPairCode:
            return "配对码必须为 64 位十六进制字符串"
        case .invalidPairingProof:
            return "配对认证证明（HMAC-SHA256）校验失败"
        case let .invalidNonceComponent(detail):
            return "无效的 AES-GCM Nonce 参数: \(detail)"
        case let .decryptFailed(detail):
            return "E2EE 解密或认证失败: \(detail)"
        case let .replayDetected(epoch, counter, lastEpoch, lastCounter):
            return "检测到非单调重放帧 (\(epoch), \(counter)) <= (\(lastEpoch), \(lastCounter))"
        case .sendEpochNotReady:
            return "尚未完成持久化 send_epoch 自增，拒绝加密发送"
        case .epochExhausted:
            return "send_epoch 已达到 UInt32 上限，请重新配对轮换密钥"
        case .counterExhausted:
            return "连接内帧序号 counter 已达上限，需重连推进 epoch"
        case let .persistenceFailed(detail):
            return "持久化 E2EE epoch 失败（已 Fail-Closed 阻断）: \(detail)"
        }
    }
}
