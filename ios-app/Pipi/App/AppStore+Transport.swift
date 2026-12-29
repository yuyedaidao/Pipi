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

        var initialStatus = HostRuntimeStatus(
            connectionState: .connecting,
            lastSeenAt: host.lastSeenAt
        )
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
            initialStatus.connectionState = .disconnected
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

    /// 主机管理页下拉刷新：对所有未在线主机触发立即重连探测，已在线主机保持连接并顺带刷新会话列表。
    func refreshHostsOnPull() async {
        guard !hosts.isEmpty else { return }

        let offlineIds = hosts
            .map(\.hostId)
            .filter { runtimeByHostId[$0]?.isOnline != true }
        let onlineIds = hosts
            .map(\.hostId)
            .filter { runtimeByHostId[$0]?.isOnline == true }

        for hostId in offlineIds {
            guard !Task.isCancelled else { return }
            await reconnectHost(hostId: hostId)
        }
        for hostId in onlineIds {
            guard !Task.isCancelled else { return }
            await workspaceCoordinator.requestSessionList(for: hostId)
        }

        await waitForHostsToSettle(offlineIds)
    }

    /// 单机专属会话页下拉刷新：在线时刷新会话列表，离线时触发重连探测并等待收敛。
    func refreshHostOnPull(hostId: String) async {
        if runtimeByHostId[hostId]?.isOnline == true {
            await workspaceCoordinator.requestSessionList(for: hostId)
            return
        }
        await reconnectHost(hostId: hostId)
        await waitForHostsToSettle([hostId])
    }

    private func waitForHostsToSettle(_ offlineIds: [String]) async {
        guard !offlineIds.isEmpty else { return }

        let clock = ContinuousClock()
        let start = clock.now
        let minFeedback: Duration = .milliseconds(450)
        let maxWait: Duration = .seconds(2.5)

        while !Task.isCancelled {
            let elapsed = start.duration(to: clock.now)
            let allSettled = offlineIds.allSatisfy { hostId in
                switch runtimeByHostId[hostId]?.connectionState {
                case .connected, .hostOffline, .unauthorized:
                    return true
                case .connecting, .reconnecting, .disconnected, .none:
                    return false
                }
            }
            if (allSettled && elapsed >= minFeedback) || elapsed >= maxWait {
                break
            }
            try? await Task.sleep(for: .milliseconds(150))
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
            await applyConnectionState(newState, status: &status, for: hostId)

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

    private func applyConnectionState(
        _ newState: TransportConnectionState,
        status: inout HostRuntimeStatus,
        for hostId: String
    ) async {
        switch newState {
        case .connected:
            // 仅中继 WS 建连并发出 host.hello 尚不能证明宿主机在线，保持 connecting 直至收到宿主机首帧 E2EE 业务消息，
            // 避免离线主机在 50ms 内出现「连接中 -> 假在线 -> 主机离线」闪动。
            if status.connectionState != .connected {
                status.connectionState = .connecting
            }
        case .hostOffline(let lastSeenAt):
            status.connectionState = newState
            if let lastSeenAt {
                let changed = status.lastSeenAt != lastSeenAt
                status.lastSeenAt = lastSeenAt
                if changed {
                    try? await hostStore.updateLastSeen(hostId: hostId, timestamp: lastSeenAt)
                    hosts = (try? await hostStore.listHosts()) ?? hosts
                }
            }
        case .unauthorized(let message):
            status.connectionState = newState
            status.lastErrorMessage = message
        case .disconnected, .connecting, .reconnecting:
            status.connectionState = newState
        }
        runtimeByHostId[hostId] = status
    }

    private func applyInnerRuntimeStatus(
        _ inner: InnerEnvelope,
        status: inout HostRuntimeStatus,
        for hostId: String
    ) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if status.connectionState != .connected {
            status.connectionState = .connected
            status.lastSeenAt = nowMs
            status.lastErrorMessage = nil
            runtimeByHostId[hostId] = status
        }

        if inner.type == .error, let err = try? inner.decodePayload(ErrorPayload.self) {
            status.lastErrorMessage = err.code.localizedRecoveryHint
            runtimeByHostId[hostId] = status
            appendDiagnosticLog("收到宿主机错误：\(err.code.rawValue)")
        } else if inner.type == .hostStatus {
            status.lastSeenAt = nowMs
            status.lastErrorMessage = nil
            runtimeByHostId[hostId] = status
            appendDiagnosticLog("已同步宿主机状态，正在拉取会话快照")
        }
    }
}
