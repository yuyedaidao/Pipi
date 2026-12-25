import Foundation
import OSLog
import PipiCrypto
import PipiProtocol

extension RelayWSTransport {
    /// 连接至少存活该时长才视为稳定并重置退避，防止「建连即断」形成 1s 热循环。
    static let stableConnectionThreshold: Duration = .seconds(10)

    func runReconnectLoop(loopGeneration generation: UInt64) async {
        defer {
            // 循环退出后复位运行标志，使 start()/reconnectNow() 可重新拉起（仅当未被新循环取代）
            if loopGeneration == generation {
                isRunning = false
                runnerTask = nil
            }
        }
        var attempt = 0

        while isRunning, !Task.isCancelled, !stopDueToUnauthorized {
            transitionState(.connecting)

            let connectedFor = await connectAndPumpOnce()
            if !isRunning || Task.isCancelled || stopDueToUnauthorized {
                break
            }

            attempt = connectedFor >= Self.stableConnectionThreshold ? 1 : min(attempt + 1, 11)

            let delay = computeBackoffDuration(attempt: attempt)
            transitionState(.reconnecting(attempt: max(1, attempt), nextDelaySeconds: durationToSeconds(delay)))

            let sleepTask = Task<Void, Never> {
                _ = try? await Task.sleep(for: delay)
            }
            backoffSleepTask = sleepTask
            await sleepTask.value
            if loopGeneration == generation { backoffSleepTask = nil }
        }
    }

    func connectAndPumpOnce() async -> Duration {
        let wsURL: URL
        do {
            wsURL = try RelayEndpointBuilder.webSocketURL(base: relayUrl)
        } catch {
            Self.logger.error("invalid relay url for host \(self.hostId, privacy: .private)")
            return .zero
        }

        let headers = ["Authorization": "Bearer \(relayDeviceToken)"]
        let connection: any WebSocketConnection
        do {
            connection = try await dialer.connect(url: wsURL, headers: headers)
        } catch let PipiNetworkError.unauthorized(detail) {
            guard !Task.isCancelled else { return .zero }
            // 握手阶段 401/403：设备已吊销或令牌失效，停止重连等待用户重新配对
            Self.logger.error("ws handshake unauthorized for host \(self.hostId, privacy: .private)")
            stopDueToUnauthorized = true
            transitionState(.unauthorized(detail))
            return .zero
        } catch {
            Self.logger.warning(
                "ws dial failed for host \(self.hostId, privacy: .private): \(error.localizedDescription, privacy: .public)"
            )
            return .zero
        }

        await sendTail?.value
        guard !Task.isCancelled else {
            await connection.close()
            return .zero
        }
        connectionGeneration += 1
        let generation = connectionGeneration
        activeConnection = connection
        isHandshakeComplete = false

        // ADR-03 强不变量：建连后发首帧前必须先落盘 send_epoch += 1
        do {
            let newEpoch = try await e2eeSession.advanceSendEpoch()
            let snap = await e2eeSession.snapshot()
            guard connectionGeneration == generation else { return .zero }
            eventContinuation.yield(.epochUpdated(sendEpoch: newEpoch, recvEpoch: snap.lastRecvEpoch))
        } catch {
            Self.logger.error("advanceSendEpoch failed on connect; closing ws (Fail-Closed)")
            await teardownActiveConnection(matchingGeneration: generation)
            return .zero
        }

        do {
            try await sendInitialHandshakeAndReattach(generation: generation)
        } catch {
            Self.logger.warning("initial handshake failed: \(error.localizedDescription, privacy: .public)")
            await teardownActiveConnection(matchingGeneration: generation)
            return .zero
        }
        guard connectionGeneration == generation else { return .zero }
        let connectedAt = ContinuousClock.now
        // host.hello 发出后才放行外部发送并对外宣告在线
        isHandshakeComplete = true
        transitionState(.connected)

        startPingLoop(for: connection, generation: generation)

        while isRunning && !Task.isCancelled && connectionGeneration == generation {
            do {
                let text = try await connection.receiveText()
                await handleIncomingText(text, generation: generation)
            } catch {
                Self.logger.info("ws read loop ended for host \(self.hostId, privacy: .private)")
                break
            }
        }

        let connectedFor = ContinuousClock.now - connectedAt
        await teardownActiveConnection(matchingGeneration: generation)
        return connectedFor
    }

    func sendInitialHandshakeAndReattach(generation: UInt64) async throws {
        let hello = try InnerEnvelope.make(
            type: .hostHello,
            payload: HostHelloPayload(
                deviceId: deviceId,
                appVersion: config.appVersion,
                platform: "ios"
            )
        )
        try await enqueueSend(hello, generation: generation)

        for sessionId in activeSessions.keys.sorted() {
            let lastSeq = activeSessions[sessionId] ?? 0
            let attach = try InnerEnvelope.make(
                type: .sessionAttach,
                sessionId: sessionId,
                payload: SessionAttachPayload(lastSeq: lastSeq)
            )
            try await enqueueSend(attach, generation: generation)
        }
    }

    func startPingLoop(for connection: any WebSocketConnection, generation: UInt64) {
        pingTask?.cancel()
        let pingInterval = config.pingInterval
        let pongTimeout = config.pongTimeout

        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: pingInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }

                let pingSucceeded = await Self.performPingWithTimeout(
                    connection: connection,
                    timeout: pongTimeout
                )
                if !pingSucceeded {
                    await self?.handlePingTimeout(generation: generation)
                    return
                }
            }
        }
    }

    static func performPingWithTimeout(
        connection: any WebSocketConnection,
        timeout: Duration
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    try await connection.sendPing()
                    return true
                } catch {
                    return false
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return false
                }
                // URLSession sendPing 不响应取消：必须主动关闭连接让其以错误回调结束，
                // 否则 TaskGroup 会一直等待该子任务，超时永远无法生效。
                await connection.close()
                return false
            }
            let firstResult = await group.next() ?? false
            group.cancelAll()
            return firstResult
        }
    }

    func handlePingTimeout(generation: UInt64) async {
        guard connectionGeneration == generation else { return }
        Self.logger.warning("ws ping timeout for host \(self.hostId, privacy: .private); triggering reconnect")
        await teardownActiveConnection(matchingGeneration: generation)
    }

    func handleIncomingText(_ text: String, generation: UInt64) async {
        guard connectionGeneration == generation else { return }
        guard let rawData = text.data(using: .utf8),
              let header = try? decoder.decode(OuterFrameHeader.self, from: rawData)
        else {
            Self.logger.warning("discard malformed outer ws frame")
            return
        }

        switch header.kind {
        case PipiProtocolConstants.outerKindControl:
            await handleControlFrame(rawData, generation: generation)
        case PipiProtocolConstants.outerKindE2EE:
            await handleE2EEFrame(rawData, generation: generation)
        default:
            Self.logger.warning("discard unknown outer frame kind: \(header.kind, privacy: .public)")
        }
    }

    func handleControlFrame(_ data: Data, generation: UInt64) async {
        guard let control = try? decoder.decode(RelayControlErrorFrame.self, from: data) else {
            Self.logger.warning("discard malformed control frame")
            return
        }

        eventContinuation.yield(.controlError(control))

        switch control.errorCode {
        case .hostOffline:
            transitionState(.hostOffline(lastSeenAt: control.lastSeenAt))
        case .unauthorized:
            stopDueToUnauthorized = true
            transitionState(.unauthorized(control.message))
            await teardownActiveConnection(matchingGeneration: generation)
        default:
            break
        }
    }

    func handleE2EEFrame(_ data: Data, generation: UInt64) async {
        guard let outer = try? decoder.decode(OuterE2EEEnvelope.self, from: data) else {
            Self.logger.warning("discard malformed outer e2ee envelope")
            return
        }

        let inner: InnerEnvelope
        do {
            inner = try await e2eeSession.openInner(outer)
        } catch {
            guard connectionGeneration == generation else { return }
            let code = (error as? PipiCryptoError)?.protocolErrorCode ?? .e2eeDecryptFailed
            Self.logger.warning("e2ee envelope rejected: \(code.rawValue, privacy: .public)")
            eventContinuation.yield(.decryptRejected(code))
            return
        }

        let snap = await e2eeSession.snapshot()
        guard connectionGeneration == generation else { return }
        eventContinuation.yield(.epochUpdated(sendEpoch: snap.sendEpoch, recvEpoch: snap.lastRecvEpoch))

        if case .hostOffline = state {
            transitionState(.connected)
        }

        if inner.type == .sessionEvent,
           let sessionId = inner.sessionId,
           let payload = try? inner.decodePayload(SessionEventPayload.self),
           let trackedSeq = activeSessions[sessionId],
           trackedSeq == 0 || payload.seq == trackedSeq + 1 {
            activeSessions[sessionId] = max(trackedSeq, payload.seq)
        }

        if inner.type == .error, let errPayload = try? inner.decodePayload(ErrorPayload.self), errPayload.code == .replayDetected {
            eventContinuation.yield(.innerMessage(inner))
            if consecutiveReplayRecoveries < config.maxConsecutiveReplayRecoveries {
                consecutiveReplayRecoveries += 1
                Self.logger.warning(
                    "received REPLAY_DETECTED; reconnecting to advance send_epoch (\(self.consecutiveReplayRecoveries))"
                )
                await teardownActiveConnection(matchingGeneration: generation)
            }
            return
        }

        consecutiveReplayRecoveries = 0
        eventContinuation.yield(.innerMessage(inner))
    }

    func teardownActiveConnection(matchingGeneration: UInt64? = nil) async {
        if let matchingGeneration, matchingGeneration != connectionGeneration {
            return
        }
        pingTask?.cancel()
        pingTask = nil
        isHandshakeComplete = false
        if let connection = activeConnection {
            connectionGeneration += 1
            activeConnection = nil
            await connection.close()
        }
    }

    func transitionState(_ newState: TransportConnectionState) {
        guard state != newState else { return }
        state = newState
        eventContinuation.yield(.stateChanged(newState))
    }

    func computeBackoffDuration(attempt: Int) -> Duration {
        let baseSeconds = durationToSeconds(config.initialBackoff)
        let maxSeconds = durationToSeconds(config.maxBackoff)
        let exponent = Double(min(max(attempt - 1, 0), 10))
        let rawSeconds = min(baseSeconds * pow(2.0, exponent), maxSeconds)
        let jitterFactor = config.jitterRatio > 0
            ? Double.random(in: (1.0 - config.jitterRatio) ... (1.0 + config.jitterRatio))
            : 1.0
        let finalSeconds = max(0.005, min(rawSeconds * jitterFactor, maxSeconds))
        return .milliseconds(Int64((finalSeconds * 1000).rounded()))
    }

    func durationToSeconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
