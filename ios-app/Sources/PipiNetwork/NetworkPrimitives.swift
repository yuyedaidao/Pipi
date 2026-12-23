import Foundation
import PipiCrypto
import PipiProtocol
import PipiStorage

/// 网络层、配对与 WSS 传输错误。
public enum PipiNetworkError: Error, Sendable, Equatable, LocalizedError {
    case invalidURL(String)
    case missingRelayURL
    case pairingExpired
    case httpError(statusCode: Int, code: String?, message: String)
    case transportDisconnected
    case unauthorized(String)
    case hostOffline(lastSeenAt: Int64?)
    case pingTimeout
    case invalidResponse(String)

    public var protocolErrorCode: PipiErrorCode? {
        switch self {
        case let .httpError(_, code, _):
            return code.flatMap(PipiErrorCode.init(rawValue:))
        case .unauthorized:
            return .unauthorized
        case .hostOffline:
            return .hostOffline
        case .pairingExpired:
            return .pairCodeInvalid
        default:
            return nil
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .invalidURL(url):
            return "无效的中继地址: \(url)"
        case .missingRelayURL:
            return "配对信息中缺少可用的中继地址（relayUrl）"
        case .pairingExpired:
            return "配对二维码已过期，请在电脑端重新运行 pipid pair"
        case let .httpError(statusCode, code, message):
            if let code, let known = PipiErrorCode(rawValue: code) {
                return known.localizedRecoveryHint
            }
            return "中继服务返回错误（HTTP \(statusCode)）: \(message)"
        case .transportDisconnected:
            return "当前未连接到中继服务"
        case let .unauthorized(detail):
            return "认证失效，请重新配对: \(detail)"
        case .hostOffline:
            return PipiErrorCode.hostOffline.localizedRecoveryHint
        case .pingTimeout:
            return "WebSocket 心跳超时（60s 无响应）"
        case let .invalidResponse(detail):
            return "中继响应格式异常: \(detail)"
        }
    }
}

/// 将 `HostStore` 适配为 `PipiCrypto.EpochPersistence`，保持 `PipiStorage` 与 `PipiCrypto` 相互解耦。
public struct HostStoreEpochAdapter: EpochPersistence {
    private let hostStore: HostStore

    public init(hostStore: HostStore) {
        self.hostStore = hostStore
    }

    public func saveSendEpoch(peerId: String, epoch: UInt32) async throws {
        try await hostStore.saveSendEpoch(peerId: peerId, epoch: epoch)
    }

    public func saveRecvEpoch(peerId: String, epoch: UInt32) async throws {
        try await hostStore.saveRecvEpoch(peerId: peerId, epoch: epoch)
    }
}

/// 可注入测试的 HTTP 传输协议。
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// 基于 Apple `URLSession` 的默认 HTTP 传输实现（原生遵循系统代理设置）。
public struct URLSessionHTTPTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PipiNetworkError.invalidResponse("非 HTTP 响应")
        }
        return (data, httpResponse)
    }
}

/// 单条 WebSocket 连接抽象（便于在 `PipiNetworkTests` 中全链路 Mock）。
public protocol WebSocketConnection: Sendable {
    func receiveText() async throws -> String
    func sendText(_ text: String) async throws
    func sendPing() async throws
    func close() async
}

/// WebSocket 拨号器抽象。
public protocol WebSocketDialer: Sendable {
    func connect(url: URL, headers: [String: String]) async throws -> any WebSocketConnection
}

/// 基于 Apple `URLSessionWebSocketTask` 的原生连接封装（支持系统代理与 HTTP/HTTPS 443 隧道）。
public actor URLSessionWebSocketConnection: WebSocketConnection {
    private let task: URLSessionWebSocketTask

    public init(task: URLSessionWebSocketTask) {
        self.task = task
        self.task.maximumMessageSize = 4 * 1024 * 1024
        self.task.resume()
    }

    public func receiveText() async throws -> String {
        let message = try await task.receive()
        switch message {
        case let .string(text):
            return text
        case let .data(data):
            guard let text = String(data: data, encoding: .utf8) else {
                throw PipiNetworkError.invalidResponse("收到非 UTF-8 WebSocket 二进制帧")
            }
            return text
        @unknown default:
            throw PipiNetworkError.invalidResponse("收到未知 WebSocket 消息类型")
        }
    }

    public func sendText(_ text: String) async throws {
        try await task.send(.string(text))
    }

    public func sendPing() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            task.sendPing { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    public func close() async {
        task.cancel(with: .goingAway, reason: nil)
    }
}

/// 默认 `URLSessionWebSocketTask` 拨号器。
public struct URLSessionWebSocketDialer: WebSocketDialer {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func connect(url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let task = session.webSocketTask(with: request)
        return URLSessionWebSocketConnection(task: task)
    }
}

/// 构造中继 HTTP 与 WSS 端点的 URL 工具。
public enum RelayEndpointBuilder {
    /// 拼接中继 HTTP 路径（如 `/v1/pair/claim`、`/healthz`）。
    public static func httpURL(base: String, path: String) throws -> URL {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              components.host != nil
        else {
            throw PipiNetworkError.invalidURL(base)
        }
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = URL(string: "\(trimmed)\(normalizedPath)") else {
            throw PipiNetworkError.invalidURL("\(trimmed)\(normalizedPath)")
        }
        return url
    }

    /// 将中继 HTTP/HTTPS 基础地址转换为 `/v1/ws` WebSocket 地址。
    public static func webSocketURL(base: String) throws -> URL {
        let http = try httpURL(base: base, path: "/v1/ws")
        guard var components = URLComponents(url: http, resolvingAgainstBaseURL: false) else {
            throw PipiNetworkError.invalidURL(base)
        }
        if components.scheme?.lowercased() == "https" {
            components.scheme = "wss"
        } else if components.scheme?.lowercased() == "http" {
            components.scheme = "ws"
        }
        guard let wsURL = components.url else {
            throw PipiNetworkError.invalidURL(base)
        }
        return wsURL
    }
}
