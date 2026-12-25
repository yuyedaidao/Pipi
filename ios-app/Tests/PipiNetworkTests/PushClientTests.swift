import Foundation
import PipiNetwork
import PipiProtocol
import Testing

private actor PushMockHTTPTransport: HTTPTransport {
    private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await handler(request)
    }
}

@Suite("PipiNetwork PushClient APNs 注册测试")
struct PushClientTests {
    @Test("POST /v1/push/register 正确携带 Bearer Token 与请求载荷")
    func registerSuccess() async throws {
        let transport = PushMockHTTPTransport { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.absoluteString == "https://relay.pipi.example.com/v1/push/register")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer dev-token-123")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

            let body = try #require(request.httpBody)
            let decoded = try JSONDecoder().decode(PushRegisterRequest.self, from: body)
            #expect(decoded.deviceId == "dev-01")
            #expect(decoded.deviceToken == "aabbccdd")
            #expect(decoded.bundleId == PipiProtocolConstants.bundleID)
            #expect(decoded.apnsEnv == "sandbox")

            let url = try #require(request.url)
            let response = try #require(
                HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )
            )
            return (Data("{\"ok\":true}".utf8), response)
        }

        let client = PushClient(httpTransport: transport)
        try await client.registerDeviceToken(
            relayUrl: "https://relay.pipi.example.com",
            relayDeviceToken: "dev-token-123",
            payload: PushRegisterRequest(
                deviceId: "dev-01",
                deviceToken: "aabbccdd",
                apnsEnv: "sandbox"
            )
        )
    }

    @Test("HTTP 401 映射为 PipiNetworkError.unauthorized")
    func registerUnauthorized() async throws {
        let transport = PushMockHTTPTransport { request in
            let url = try #require(request.url)
            let response = try #require(
                HTTPURLResponse(
                    url: url,
                    statusCode: 401,
                    httpVersion: nil,
                    headerFields: nil
                )
            )
            return (Data("{\"code\":\"UNAUTHORIZED\",\"message\":\"invalid token\"}".utf8), response)
        }

        let client = PushClient(httpTransport: transport)
        await #expect(throws: PipiNetworkError.unauthorized("invalid token")) {
            try await client.registerDeviceToken(
                relayUrl: "https://relay.pipi.example.com",
                relayDeviceToken: "expired-token",
                payload: PushRegisterRequest(
                    deviceId: "dev-01",
                    deviceToken: "aabbccdd",
                    apnsEnv: "production"
                )
            )
        }
    }
}
