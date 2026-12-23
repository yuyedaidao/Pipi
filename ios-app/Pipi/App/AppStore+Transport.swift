import Foundation
import PipiCrypto
import PipiNetwork
import PipiProtocol
import PipiStorage

extension AppStore {
    /// 为指定已配对宿主机初始化 `E2EESession` 与 `RelayWSTransport` 并启动事件监听。
    func startTransport(for host: PairedHostRecord) async {
        await stopTransport(for: host.hostId)

        guard let relayUrl = host.relayUrl, !relayUrl.isEmpty else {
            runtimeByHostId[host.hostId]?.lastErrorMessage = "缺少中继地址"
            return
        }

        do {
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
            eventTasks[host.hostId] = Task { [weak self] in
                for await event in stream {
                    await self?.handleTransportEvent(event, for: host.hostId)
                }
            }
            await transport.start()
        } catch {
            var status = runtimeByHostId[host.hostId] ?? HostRuntimeStatus()
            status.connectionState = .disconnected
            status.lastErrorMessage = error.localizedDescription
            runtimeByHostId[host.hostId] = status
            appendDiagnosticLog("启动主机连接失败：\(error.localizedDescription)")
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
        case let .stateChanged(newState):
            status.connectionState = newState
            if case let .hostOffline(lastSeenAt) = newState {
                if let lastSeenAt {
                    status.lastSeenAt = lastSeenAt
                    try? await hostStore.updateLastSeen(hostId: hostId, timestamp: lastSeenAt)
                    hosts = (try? await hostStore.listHosts()) ?? hosts
                }
            } else if case .connected = newState {
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                status.lastSeenAt = nowMs
                status.lastErrorMessage = nil
            } else if case let .unauthorized(message) = newState {
                status.lastErrorMessage = message
            }
            runtimeByHostId[hostId] = status

        case let .epochUpdated(sendEpoch, recvEpoch):
            status.sendEpoch = sendEpoch
            status.recvEpoch = recvEpoch
            runtimeByHostId[hostId] = status

        case let .controlError(frame):
            if let code = frame.errorCode {
                status.lastErrorMessage = code.localizedRecoveryHint
            } else {
                status.lastErrorMessage = frame.message
            }
            runtimeByHostId[hostId] = status
            appendDiagnosticLog("中继控制消息：\(frame.code)")

        case let .innerMessage(inner):
            if inner.type == .error, let err = try? inner.decodePayload(ErrorPayload.self) {
                status.lastErrorMessage = err.code.localizedRecoveryHint
                runtimeByHostId[hostId] = status
                appendDiagnosticLog("收到宿主机错误：\(err.code.rawValue)")
            }
        }
    }
}
