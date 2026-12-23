import Foundation
import PipiProtocol

/// 中继连通性自检（iOS Doctor `/healthz`）结果。
public struct RelayHealthCheckResult: Sendable, Equatable {
    public let relayUrl: String
    public let health: RelayHealthResponse
    public let rttMs: Int

    public init(relayUrl: String, health: RelayHealthResponse, rttMs: Int) {
        self.relayUrl = relayUrl
        self.health = health
        self.rttMs = rttMs
    }
}

/// 面向设置页「连接与诊断」的中继 `/healthz` 探测客户端。
public struct RelayDiagnosticsClient: Sendable {
    private let httpTransport: any HTTPTransport

    public init(httpTransport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.httpTransport = httpTransport
    }

    /// 发起 `GET {relayUrl}/healthz` 并计算往返延迟（ms）。
    public func checkHealth(relayUrl: String) async throws -> RelayHealthCheckResult {
        let url = try RelayEndpointBuilder.httpURL(base: relayUrl, path: "/healthz")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10

        let clock = ContinuousClock()
        let start = clock.now
        let (data, response) = try await httpTransport.send(request)
        let elapsed = start.duration(to: clock.now)

        guard response.statusCode == 200 else {
            throw PipiNetworkError.httpError(
                statusCode: response.statusCode,
                code: nil,
                message: "中继健康检查返回 HTTP \(response.statusCode)"
            )
        }

        let health: RelayHealthResponse
        do {
            health = try JSONDecoder().decode(RelayHealthResponse.self, from: data)
        } catch {
            throw PipiNetworkError.invalidResponse("健康检查响应解析失败: \(error.localizedDescription)")
        }

        let rttMs = max(
            1,
            Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        )
        return RelayHealthCheckResult(relayUrl: relayUrl, health: health, rttMs: rttMs)
    }
}
