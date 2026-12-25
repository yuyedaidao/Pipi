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
        startWorkspaceObserver()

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
            await workspaceCoordinator.registerTransport(transport, for: host.hostId, hostName: host.hostName)

            let stream = transport.events
            eventTasks[host.hostId] = Task { [weak self] in
                for await event in stream {
                    await self?.handleTransportEvent(event, for: host.hostId)
                }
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

        case .epochUpdated(let sendEpoch, let recvEpoch):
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
            applyInnerRuntimeStatus(inner, status: &status, for: hostId)
        }

        await workspaceCoordinator.handleTransportEvent(event, for: hostId)
    }

    private func applyInnerRuntimeStatus(
        _ inner: InnerEnvelope,
        status: inout HostRuntimeStatus,
        for hostId: String
    ) {
        if inner.type == .error, let err = try? inner.decodePayload(ErrorPayload.self) {
            status.lastErrorMessage = err.code.localizedRecoveryHint
            runtimeByHostId[hostId] = status
            appendDiagnosticLog("收到宿主机错误：\(err.code.rawValue)")
        } else if inner.type == .hostStatus {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            status.lastSeenAt = nowMs
            status.lastErrorMessage = nil
            runtimeByHostId[hostId] = status
            appendDiagnosticLog("已同步宿主机状态，正在拉取会话快照")
        }
    }
}
