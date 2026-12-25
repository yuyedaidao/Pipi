import CryptoKit
import Foundation
import PipiCrypto
import PipiNetwork
import PipiProtocol
import PipiStorage
import Testing

// MARK: - 测试用 Mock HTTP & Mock WebSocket

private actor MockHTTPTransport: HTTPTransport {
    private var handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await handler(request)
    }
}

private actor MockWebSocketConnection: WebSocketConnection {
    private var incomingQueue: [Result<String, any Error>] = []
    private var receiveContinuations: [CheckedContinuation<String, any Error>] = []
    private(set) var sentTexts: [String] = []
    private(set) var pingCount = 0
    private(set) var isClosed = false
    private var hangPing = false
    /// 模拟 URLSession `sendPing`：半开连接下不响应取消，只有 `close()` 才会以错误结束。
    private var pingWaiters: [CheckedContinuation<Void, any Error>] = []

    func setHangPing(_ shouldHang: Bool) {
        hangPing = shouldHang
    }

    func pushIncoming(_ text: String) {
        if !receiveContinuations.isEmpty {
            let cont = receiveContinuations.removeFirst()
            cont.resume(returning: text)
        } else {
            incomingQueue.append(.success(text))
        }
    }

    func pushError(_ error: any Error) {
        if !receiveContinuations.isEmpty {
            let cont = receiveContinuations.removeFirst()
            cont.resume(throwing: error)
        } else {
            incomingQueue.append(.failure(error))
        }
    }

    func receiveText() async throws -> String {
        if !incomingQueue.isEmpty {
            return try incomingQueue.removeFirst().get()
        }
        if isClosed {
            throw PipiNetworkError.transportDisconnected
        }
        return try await withCheckedThrowingContinuation { continuation in
            receiveContinuations.append(continuation)
        }
    }

    func sendText(_ text: String) async throws {
        // A suspension before the socket write exposes concurrent writers.
        try await Task.sleep(for: .milliseconds(1))
        if isClosed {
            throw PipiNetworkError.transportDisconnected
        }
        sentTexts.append(text)
    }

    func sendPing() async throws {
        if isClosed {
            throw PipiNetworkError.transportDisconnected
        }
        pingCount += 1
        if hangPing {
            try await withCheckedThrowingContinuation { continuation in
                pingWaiters.append(continuation)
            }
        }
    }

    func close() async {
        isClosed = true
        let waiters = pingWaiters
        pingWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: PipiNetworkError.transportDisconnected)
        }
        let pending = receiveContinuations
        receiveContinuations.removeAll()
        for cont in pending {
            cont.resume(throwing: PipiNetworkError.transportDisconnected)
        }
    }
}

private actor MockWebSocketDialer: WebSocketDialer {
    private var connections: [MockWebSocketConnection]
    private(set) var dialCount = 0
    private(set) var lastHeaders: [String: String] = [:]

    private var initialError: PipiNetworkError?

    init(connections: [MockWebSocketConnection], initialError: PipiNetworkError? = nil) {
        self.connections = connections
        self.initialError = initialError
    }

    func connect(url _: URL, headers: [String: String]) async throws -> any WebSocketConnection {
        dialCount += 1
        lastHeaders = headers
        if let initialError {
            self.initialError = nil
            throw initialError
        }
        guard !connections.isEmpty else {
            throw PipiNetworkError.transportDisconnected
        }
        return connections.removeFirst()
    }
}

@Suite("PipiNetwork 配对、健康检查与 WSS 状态机测试")
struct PipiNetworkTests {
    @Test("PairClient 完整配对握手：HMAC proof 校验、ECDH/HKDF 双向派生与 Keychain 落盘")
    func pairClientEndToEnd() async throws {
        let hostKP = E2EEKeyPair()
        let pairCode = String(repeating: "a1", count: 32)
        let hostId = "9a1f2b3c-1111-4222-8333-444455556666"

        let qrPayload = QRPairingPayload(
            hostId: hostId,
            hostName: "MacBook-Pro",
            hostOS: .darwin,
            relayUrl: "https://relay.pipi.example.com",
            directUrl: nil,
            hostPubKey: hostKP.publicKeyBase64URL,
            pairCode: pairCode,
            expiresAt: 2_000_000_000_000
        )

        let mockHTTP = MockHTTPTransport { request in
            let body = try #require(request.httpBody)
            let claimReq = try JSONDecoder().decode(PairClaimRequest.self, from: body)

            // 模拟宿主机用明文 pairCode 核验 pairCodeHash 与 HMAC proof
            #expect(try claimReq.pairCodeHash == (E2EEKeyDerivation.hashPairCode(pairCode)))
            try E2EEKeyDerivation.verifyPairingProof(
                pairCode: pairCode,
                hostId: hostId,
                deviceId: claimReq.deviceId,
                devicePubKeyBase64URL: claimReq.devicePubKey,
                proofBase64URL: claimReq.proof
            )

            let resp = PairClaimResponse(
                hostId: hostId,
                deviceId: claimReq.deviceId,
                relayDeviceToken: "relay_dev_tok_123"
            )
            let respData = try JSONEncoder().encode(resp)
            let url = try #require(request.url)
            let httpResp = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (respData, httpResp)
        }

        let secureStore = InMemorySecureStore()
        let hostStore = HostStore(secureStore: secureStore)
        let client = PairClient(
            httpTransport: mockHTTP,
            nowProvider: { Date(timeIntervalSince1970: 1_797_600_000) }
        )

        let record = try await client.claimPairing(qrPayload: qrPayload, deviceName: "iPhone 16 Pro", hostStore: hostStore)
        #expect(record.hostId == hostId)
        #expect(record.hostName == "MacBook-Pro")

        // 验证宿主机侧使用独立 ECDH 派生的密钥与客户端存入 Keychain 的密钥 100% 一致
        let savedSecrets = try await hostStore.loadSecrets(hostId: hostId)
        #expect(savedSecrets.relayDeviceToken == "relay_dev_tok_123")
        let deviceKP = try E2EEKeyPair(privateKeyData: savedSecrets.devicePrivKey)
        let hostDerived = try E2EEKeyDerivation.deriveSessionKeys(
            localPrivateKey: hostKP.privateKey,
            peerPublicKey: deviceKP.privateKey.publicKey,
            pairCode: pairCode
        )
        #expect(savedSecrets.keyC2H == hostDerived.keyC2H)
        #expect(savedSecrets.keyH2C == hostDerived.keyH2C)
    }

    @Test("RelayDiagnosticsClient 解析 /healthz 并统计 RTT")
    func diagnosticsHealthCheck() async throws {
        let mockHTTP = MockHTTPTransport { request in
            let url = try #require(request.url)
            #expect(url.path == "/healthz")
            let body = try JSONEncoder().encode(RelayHealthResponse(
                isOK: true,
                version: "0.1.0",
                apnsEnabled: true,
                timestampMs: 1_797_600_000_000
            ))
            let resp = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (body, resp)
        }

        let diagnostics = RelayDiagnosticsClient(httpTransport: mockHTTP)
        let result = try await diagnostics.checkHealth(relayUrl: "https://relay.pipi.example.com/")
        #expect(result.health.isOK)
        #expect(result.health.apnsEnabled)
        #expect(result.rttMs >= 1)
    }

    @Test("RelayWSTransport 建连推进 send_epoch、发 host.hello + lastSeq 补帧、识别 HOST_OFFLINE 与心跳超时重连")
    func transportHandshakeOfflineAndReconnect() async throws {
        let hostId = "host-01"
        let deviceId = "dev-01"
        let keys = try E2EESessionKeys(
            keyC2H: Data(repeating: 0x1A, count: 32),
            keyH2C: Data(repeating: 0x2B, count: 32)
        )

        let clientEpochStore = InMemoryEpochPersistence()
        let clientSession = try E2EESession(
            role: .client,
            localId: deviceId,
            peerId: hostId,
            keys: keys,
            epochStore: clientEpochStore
        )
        let hostSession = try E2EESession(
            role: .host,
            localId: hostId,
            peerId: deviceId,
            keys: keys
        )
        _ = try await hostSession.advanceSendEpoch()

        let conn1 = MockWebSocketConnection()
        await conn1.setHangPing(true) // 模拟首次连接心跳超时触发重连
        let conn2 = MockWebSocketConnection()
        let dialer = MockWebSocketDialer(connections: [conn1, conn2])

        let transport = RelayWSTransport(
            hostId: hostId,
            deviceId: deviceId,
            relayUrl: "https://relay.pipi.example.com",
            relayDeviceToken: "tok_ws_123",
            e2eeSession: clientSession,
            dialer: dialer,
            config: RelayWSTransportConfiguration(
                pingInterval: .milliseconds(40),
                pongTimeout: .milliseconds(60),
                initialBackoff: .milliseconds(25),
                maxBackoff: .milliseconds(80),
                jitterRatio: 0
            )
        )

        await transport.trackActiveSession(sessionId: "sess_abc", lastSeq: 42)
        await transport.start()

        // 等待首次建连并发出 host.hello + session.attach(lastSeq=42)
        try await waitUntil { await conn1.sentTexts.count >= 2 }
        let headers = await dialer.lastHeaders
        #expect(headers["Authorization"] == "Bearer tok_ws_123")

        let sent1 = await conn1.sentTexts
        let outerHello = try JSONDecoder().decode(OuterE2EEEnvelope.self, from: Data(sent1[0].utf8))
        #expect(outerHello.epoch == 1)
        #expect(outerHello.counter == 1)
        let innerHello = try await hostSession.openInner(outerHello)
        #expect(innerHello.type == .hostHello)

        let outerAttach = try JSONDecoder().decode(OuterE2EEEnvelope.self, from: Data(sent1[1].utf8))
        #expect(outerAttach.epoch == 1)
        #expect(outerAttach.counter == 2)
        let innerAttach = try await hostSession.openInner(outerAttach)
        #expect(innerAttach.type == .sessionAttach)
        #expect(innerAttach.sessionId == "sess_abc")
        let attachPayload = try innerAttach.decodePayload(SessionAttachPayload.self)
        #expect(attachPayload.lastSeq == 42)

        // 注入中继明文控制帧 HOST_OFFLINE 并验证状态切换
        let offlineFrame = RelayControlErrorFrame(
            code: PipiErrorCode.hostOffline.rawValue,
            hostId: hostId,
            lastSeenAt: 1_797_600_555_000,
            message: "target host is currently offline"
        )
        let offlineJSON = try String(decoding: JSONEncoder().encode(offlineFrame), as: UTF8.self)
        await conn1.pushIncoming(offlineJSON)
        try await waitUntil { await transport.currentState() == .hostOffline(lastSeenAt: 1_797_600_555_000) }

        // 等待 conn1 因心跳超时断开，自动重连至 conn2 且 send_epoch 推进至 2
        try await waitUntil(timeoutMs: 2000) {
            let dials = await dialer.dialCount
            let sentCount = await conn2.sentTexts.count
            return dials >= 2 && sentCount >= 2
        }

        let sent2 = await conn2.sentTexts
        let reconnectHello = try JSONDecoder().decode(OuterE2EEEnvelope.self, from: Data(sent2[0].utf8))
        #expect(reconnectHello.epoch == 2 && reconnectHello.counter == 1)
        #expect(await clientEpochStore.epochs(for: hostId).sendEpoch == 2)

        await transport.stop()
        #expect(await transport.currentState() == .disconnected)
    }

    @Test("握手鉴权失败不推进 epoch，手动重试恢复，并发发送保持线上顺序")
    func unauthorizedHandshakeThenConcurrentWrites() async throws {
        let connection = MockWebSocketConnection()
        let dialer = MockWebSocketDialer(connections: [connection], initialError: .unauthorized("HTTP 401"))
        let keys = try E2EESessionKeys(keyC2H: Data(repeating: 1, count: 32), keyH2C: Data(repeating: 2, count: 32))
        let session = try E2EESession(role: .client, localId: "device", peerId: "host", keys: keys)
        let transport = RelayWSTransport(
            hostId: "host", deviceId: "device", relayUrl: "https://relay.example.com",
            relayDeviceToken: "fixture", e2eeSession: session, dialer: dialer,
            config: RelayWSTransportConfiguration(initialBackoff: .milliseconds(5), jitterRatio: 0)
        )
        await transport.start()
        try await waitUntil { await transport.currentState() == .unauthorized("HTTP 401") }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await session.snapshot().sendEpoch == 0)
        #expect(await dialer.dialCount == 1)

        await transport.reconnectNow()
        try await waitUntil { await transport.currentState() == .connected }
        let envelope = try InnerEnvelope.make(type: .sessionAttach, sessionId: "sess_test", payload: SessionAttachPayload(lastSeq: 0))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<100 {
                group.addTask { try await transport.send(envelope) }
            }
            try await group.waitForAll()
        }
        let frames = try await connection.sentTexts.map { try JSONDecoder().decode(OuterE2EEEnvelope.self, from: Data($0.utf8)) }
        await transport.stop()
        #expect(frames.map(\.counter) == Array(1...101))
        #expect(frames.allSatisfy { $0.epoch == 1 })
    }

    @Test("未跟踪会话的迟到事件不会重新登记重连补帧，且跳号不会越过缺口")
    func untrackedAndGappedEventsDoNotCorruptReattachSeq() async throws {
        let keys = try E2EESessionKeys(keyC2H: Data(repeating: 0x3A, count: 32), keyH2C: Data(repeating: 0x4B, count: 32))
        let clientSession = try E2EESession(role: .client, localId: "dev-1", peerId: "host-1", keys: keys)
        let hostSession = try E2EESession(role: .host, localId: "host-1", peerId: "dev-1", keys: keys)
        _ = try await hostSession.advanceSendEpoch()

        let conn1 = MockWebSocketConnection()
        let conn2 = MockWebSocketConnection()
        let dialer = MockWebSocketDialer(connections: [conn1, conn2])
        let transport = RelayWSTransport(
            hostId: "host-1", deviceId: "dev-1", relayUrl: "https://relay.example.com",
            relayDeviceToken: "tok", e2eeSession: clientSession, dialer: dialer,
            config: RelayWSTransportConfiguration(initialBackoff: .milliseconds(10), jitterRatio: 0)
        )

        await transport.trackActiveSession(sessionId: "sess_tracked", lastSeq: 5)
        await transport.start()
        try await waitUntil { await conn1.sentTexts.count >= 2 }

        // 1. 连续事件 seq=6 推进到 6；跳号事件 seq=9 不越过缺口
        let ev6 = try InnerEnvelope.make(
            type: .sessionEvent, sessionId: "sess_tracked",
            payload: SessionEventPayload(seq: 6, kind: "text_delta", data: .object(["delta": .string("ok")]))
        )
        let ev9 = try InnerEnvelope.make(
            type: .sessionEvent, sessionId: "sess_tracked",
            payload: SessionEventPayload(seq: 9, kind: "text_delta", data: .object(["delta": .string("gap")]))
        )
        // 2. 已退订/未跟踪会话的迟到事件不应被重新加入 activeSessions
        let evUntracked = try InnerEnvelope.make(
            type: .sessionEvent, sessionId: "sess_detached",
            payload: SessionEventPayload(seq: 1, kind: "text_delta", data: .object(["delta": .string("late")]))
        )
        for env in [ev6, ev9, evUntracked] {
            let outer = try await hostSession.sealInner(env)
            let json = try String(decoding: JSONEncoder().encode(outer), as: UTF8.self)
            await conn1.pushIncoming(json)
        }
        try await Task.sleep(for: .milliseconds(40))

        // 触发重连：应仅对 sess_tracked 补发 lastSeq=6，且不包含 sess_detached
        await transport.reconnectNow()
        try await waitUntil { await conn2.sentTexts.count >= 2 }
        let sent2 = await conn2.sentTexts
        #expect(sent2.count == 2)
        let outerAttach = try JSONDecoder().decode(OuterE2EEEnvelope.self, from: Data(sent2[1].utf8))
        let innerAttach = try await hostSession.openInner(outerAttach)
        #expect(innerAttach.sessionId == "sess_tracked")
        #expect(try innerAttach.decodePayload(SessionAttachPayload.self).lastSeq == 6)

        await transport.stop()
    }

    @Test("中继端点拒绝明文 URL 以及会干扰固定路径的凭据、查询与片段", arguments: [
        "http://relay.example.com", "ws://relay.example.com", "https://user@relay.example.com",
        "https://relay.example.com?unexpected=1", "https://relay.example.com#unexpected",
    ])
    func rejectsUnsafeEndpoints(base: String) {
        #expect(throws: PipiNetworkError.self) { try RelayEndpointBuilder.webSocketURL(base: base) }
    }

    private func waitUntil(timeoutMs: Int = 1500, condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while ContinuousClock.now < deadline {
            if await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw PipiNetworkError.invalidResponse("等待异步条件超时 (\(timeoutMs)ms)")
    }
}
