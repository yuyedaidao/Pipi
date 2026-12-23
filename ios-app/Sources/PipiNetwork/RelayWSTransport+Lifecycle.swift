import Foundation
import OSLog
import PipiCrypto
import PipiProtocol

extension RelayWSTransport {
    func runReconnectLoop() async {
        var attempt = 0

        while isRunning, !Task.isCancelled, !stopDueToUnauthorized {
            transitionState(.connecting)

            let didEstablish = await connectAndPumpOnce()
            if !isRunning || Task.isCancelled || stopDueToUnauthorized {
                break
            }

            if didEstablish {
                attempt = 0
            } else {
                attempt += 1
            }

            let delay = computeBackoffDuration(attempt: attempt)
            transitionState(.reconnecting(attempt: max(1, attempt), nextDelaySeconds: durationToSeconds(delay)))

            let sleepTask = Task<Void, Never> {
                _ = try? await Task.sleep(for: delay)
            }
            backoffSleepTask = sleepTask
            await sleepTask.value
            backoffSleepTask = nil
        }

        if !stopDueToUnauthorized, !isRunning {
            transitionState(.disconnected)
        }
    }

    func connectAndPumpOnce() async -> Bool {
        let wsURL: URL
        do {
            wsURL = try RelayEndpointBuilder.webSocketURL(base: relayUrl)
        } catch {
            Self.logger.error("invalid relay url for host \(self.hostId, privacy: .private)")
            return false
        }

        let headers = ["Authorization": "Bearer \(relayDeviceToken)"]
        let connection: any WebSocketConnection
        do {
            connection = try await dialer.connect(url: wsURL, headers: headers)
        } catch {
            Self.logger.warning(
                "ws dial failed for host \(self.hostId, privacy: .private): \(error.localizedDescription, privacy: .public)"
            )
            return false
        }

        connectionGeneration += 1
        let generation = connectionGeneration
        activeConnection = connection

        // ADR-03 强不变量：建连后发首帧前必须先落盘 send_epoch += 1
        do {
            let newEpoch = try await e2eeSession.advanceSendEpoch()
            let snap = await e2eeSession.snapshot()
            eventContinuation.yield(.epochUpdated(sendEpoch: newEpoch, recvEpoch: snap.lastRecvEpoch))
        } catch {
            Self.logger.error("advanceSendEpoch failed on connect; closing ws (Fail-Closed)")
            await teardownActiveConnection(matchingGeneration: generation)
            return false
        }

        transitionState(.connected)

        do {
            try await sendInitialHandshakeAndReattach()
        } catch {
            Self.logger.warning("initial handshake failed: \(error.localizedDescription, privacy: .public)")
            await teardownActiveConnection(matchingGeneration: generation)
            return false
        }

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

        await teardownActiveConnection(matchingGeneration: generation)
        return true
    }

    func sendInitialHandshakeAndReattach() async throws {
        let hello = try InnerEnvelope.make(
            type: .hostHello,
            payload: HostHelloPayload(
                deviceId: deviceId,
                appVersion: config.appVersion,
                platform: "ios"
            )
        )
        try await send(hello)

        for sessionId in activeSessions.keys.sorted() {
            let lastSeq = activeSessions[sessionId] ?? 0
            let attach = try InnerEnvelope.make(
                type: .sessionAttach,
                sessionId: sessionId,
                payload: SessionAttachPayload(lastSeq: lastSeq)
            )
            try await send(attach)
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
                    return false
                } catch {
                    return false
                }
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
            Self.logger.warning("e2ee openInner failed: \(error.localizedDescription, privacy: .public)")
            return
        }

        let snap = await e2eeSession.snapshot()
        eventContinuation.yield(.epochUpdated(sendEpoch: snap.sendEpoch, recvEpoch: snap.lastRecvEpoch))

        if case .hostOffline = state {
            transitionState(.connected)
        }

        if inner.type == .sessionEvent, let sessionId = inner.sessionId, let payload = try? inner.decodePayload(SessionEventPayload.self) {
            trackActiveSession(sessionId: sessionId, lastSeq: payload.seq)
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
        if let connection = activeConnection {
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
