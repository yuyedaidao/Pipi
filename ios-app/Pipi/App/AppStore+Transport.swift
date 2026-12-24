import Foundation
import PipiCrypto
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage

extension AppStore {
    /// 为指定已配对宿主机初始化 `E2EESession` 与 `RelayWSTransport` 并启动事件监听。
    func startTransport(for host: PairedHostRecord) async {
        await stopTransport(for: host.hostId)

        var initialStatus = HostRuntimeStatus(lastSeenAt: host.lastSeenAt)
        do {
            guard let relayUrl = host.relayUrl else { throw PipiNetworkError.invalidURL("缺少中继地址") }
            _ = try RelayEndpointBuilder.webSocketURL(base: relayUrl)
            let secrets = try await hostStore.loadSecrets(hostId: host.hostId)
            let epochs = try await hostStore.loadEpochs(hostId: host.hostId)
            let sessionKeys = try E2EESessionKeys(keyC2H: secrets.keyC2H, keyH2C: secrets.keyH2C)
            let epochAdapter = HostStoreEpochAdapter(hostStore: hostStore)
            let e2eeSession = try E2EESession(
                role: .client,
                localId: deviceId,
                peerId: host.hostId,
                keys: sessionKeys,
                persistedSendEpoch: epochs.sendEpoch,
                persistedRecvEpoch: epochs.recvEpoch,
                epochStore: epochAdapter
            )

            initialStatus.sendEpoch = epochs.sendEpoch
            initialStatus.recvEpoch = epochs.recvEpoch
            runtimeByHostId[host.hostId] = initialStatus

            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
            let transport = RelayWSTransport(
                hostId: host.hostId,
                deviceId: deviceId,
                relayUrl: relayUrl,
                relayDeviceToken: secrets.relayDeviceToken,
                e2eeSession: e2eeSession,
                dialer: dialer,
                config: RelayWSTransportConfiguration(appVersion: appVersion)
            )
            transports[host.hostId] = transport

            let stream = transport.events
            let workspace = HostWorkspace(hostId: host.hostId, transport: transport)
            workspaces[host.hostId] = workspace
            for key in drafts.keys where key.hostId == host.hostId {
                _ = workspace.stream(key.sessionId)
            }
            eventTasks[host.hostId] = Task { [weak self] in
                let coalescer = DeltaCoalescer()
                async let consumer: Void = coalescer.consume(stream)
                for await batch in coalescer.batches {
                    guard !Task.isCancelled else { break }
                    for item in batch {
                        switch item {
                        case .transport(let event):
                            await self?.handleTransportEvent(event, for: host.hostId)
                        case .text(let id, let events, let joined):
                            workspace.applyText(id, events: events, joined: joined)
                        case .delta(let id, let payload):
                            workspace.apply(id, event: payload)
                        }
                    }
                    await workspace.checkpoint()
                }
                _ = await consumer
            }
            await transport.start()
        } catch {
            initialStatus.lastErrorMessage = error.localizedDescription
            runtimeByHostId[host.hostId] = initialStatus
            appendDiagnosticLog("一台主机初始化连接失败，请查看主机详情")
        }
    }

    /// 回到前台时重新验证连接，但不自动重试已被拒绝的设备令牌。
    func reconnectOnForeground() async {
        for transport in Array(transports.values) {
            guard !Task.isCancelled else { return }
            if case .unauthorized = await transport.currentState() { continue }
            await transport.reconnectNow()
        }
    }

    /// 停止并清理指定宿主机的 WSS 连接任务。
    func stopTransport(for hostId: String) async {
        workspaces.removeValue(forKey: hostId)?.disconnected()
        eventTasks[hostId]?.cancel()
        eventTasks.removeValue(forKey: hostId)
        if let transport = transports.removeValue(forKey: hostId) {
            await transport.stop()
        }
    }

    private func handleTransportEvent(_ event: TransportEvent, for hostId: String) async {
        var status = runtimeByHostId[hostId] ?? HostRuntimeStatus()

        switch event {
        case .stateChanged(let newState):
            await updateConnection(newState, for: hostId)
        case .epochUpdated(let sendEpoch, let recvEpoch):
            guard status.sendEpoch != sendEpoch || status.recvEpoch != recvEpoch else { return }
            status.sendEpoch = sendEpoch
            status.recvEpoch = recvEpoch
            runtimeByHostId[hostId] = status

        case .decryptRejected(let code):
            status.rejectedFrameCount += 1
            status.lastRejectedFrameCode = code
            runtimeByHostId[hostId] = status

        case .controlError(let frame):
            if let code = frame.errorCode {
                status.lastErrorMessage = code.localizedRecoveryHint
            } else {
                status.lastErrorMessage = frame.message
            }
            runtimeByHostId[hostId] = status
            appendDiagnosticLog("中继控制消息：\(frame.code)")

        case .innerMessage(let inner):
            do { try await workspaces[hostId]?.receive(inner) } catch {
                workspaces[hostId]?.issue = "同步失败，请重新连接主机"
                appendDiagnosticLog("会话同步失败：\(inner.type.rawValue)")
            }
            if inner.type == .error, let err = try? inner.decodePayload(ErrorPayload.self) {
                status.lastErrorMessage = err.code.localizedRecoveryHint
                runtimeByHostId[hostId] = status
                appendDiagnosticLog("收到宿主机错误：\(err.code.rawValue)")
            }
        }
    }

    private func updateConnection(_ newState: TransportConnectionState, for hostId: String) async {
        var status = runtimeByHostId[hostId] ?? HostRuntimeStatus()
        if newState != .connected { workspaces[hostId]?.disconnected() }
        status.connectionState = newState
        if case .hostOffline(let lastSeenAt) = newState {
            if let lastSeenAt {
                status.lastSeenAt = lastSeenAt
                try? await hostStore.updateLastSeen(hostId: hostId, timestamp: lastSeenAt)
                hosts = (try? await hostStore.listHosts()) ?? hosts
            }
        } else if case .connected = newState {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            status.lastSeenAt = nowMs
            status.lastErrorMessage = nil
        } else if case .unauthorized(let message) = newState {
            status.lastErrorMessage = message
        }
        runtimeByHostId[hostId] = status
    }
}
