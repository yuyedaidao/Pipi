import Foundation
import PipiProtocol

/// 工作台运行时错误（强类型映射协议错误码与本地校验失败）。
public enum WorkspaceCoordinatorError: Error, Sendable, Equatable, LocalizedError {
    case hostDisconnected(hostId: String)
    case rootNotAllowed(cwd: String)
    case requestTimedOut(action: String)
    case invalidAck(String)
    case protocolError(code: PipiErrorCode, message: String)
    case uiRequestExpired
    case emptyMessage
    case emptySessionTitle
    case unsupportedHostFeature(String)

    public var errorDescription: String? {
        switch self {
        case .hostDisconnected:
            return PipiErrorCode.hostOffline.localizedRecoveryHint
        case .rootNotAllowed:
            return PipiErrorCode.cwdNotAllowed.localizedRecoveryHint
        case let .requestTimedOut(action):
            return "\(action)超时，请检查宿主机连接状态后重试。"
        case let .invalidAck(detail):
            return "宿主机返回格式异常：\(detail)"
        case let .protocolError(code, message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return code.localizedRecoveryHint
            }
            return "\(code.localizedRecoveryHint)（\(trimmed)）"
        case .uiRequestExpired:
            return PipiErrorCode.uiRequestExpired.localizedRecoveryHint
        case .emptyMessage:
            return "请输入指令内容。"
        case .emptySessionTitle:
            return "请输入会话名称。"
        case let .unsupportedHostFeature(message):
            return message
        }
    }
}
