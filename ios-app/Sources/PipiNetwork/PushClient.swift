import Foundation
import PipiProtocol

/// 向 `pipi-relay` 上报 Apple APNs `deviceToken` 的客户端（`POST /v1/push/register`，`PROTOCOL.md §6.1`）。
public struct PushClient: Sendable {
    private let httpTransport: any HTTPTransport

    public init(httpTransport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.httpTransport = httpTransport
    }

    /// 向指定中继节点上报当前设备的 APNs Token 与环境（`sandbox` / `production`）。
    /// 严禁在任何日志中输出明文 `deviceToken` 或 `relayDeviceToken`。
    public func registerDeviceToken(
        relayUrl: String,
        relayDeviceToken: String,
        payload: PushRegisterRequest
    ) async throws {
        let trimmedToken = relayDeviceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw PipiNetworkError.unauthorized("缺少设备中继令牌")
        }

        let url = try RelayEndpointBuilder.httpURL(base: relayUrl, path: "/v1/push/register")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await httpTransport.send(request)
        if (200...299).contains(response.statusCode) {
            return
        }

        let parsedError = try? JSONDecoder().decode(RelayHTTPErrorBody.self, from: data)
        if response.statusCode == 401 || response.statusCode == 403 {
            throw PipiNetworkError.unauthorized(parsedError?.message ?? "中继拒绝设备推送注册")
        }
        throw PipiNetworkError.httpError(
            statusCode: response.statusCode,
            code: parsedError?.code,
            message: parsedError?.message ?? "APNs 注册返回 HTTP \(response.statusCode)"
        )
    }
}

private struct RelayHTTPErrorBody: Decodable {
    let code: String?
    let message: String?
}
