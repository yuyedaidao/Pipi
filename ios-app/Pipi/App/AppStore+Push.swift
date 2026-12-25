import Foundation
import PipiNetwork
import PipiProtocol
import PipiStorage
import UIKit
import UserNotifications

/// APNs 推送注册状态（联动 `SettingsView` 第 3 分组展示）。
enum APNsRegistrationState: Equatable, Sendable {
    case idle
    case requestingPermission
    case permissionDenied
    case registeringWithRelay
    case registered(hostCount: Int, syncedAt: Date)
    case failed(String)

    var statusLabel: String {
        switch self {
        case .idle:
            return "等待注册"
        case .requestingPermission:
            return "正在请求推送权限…"
        case .permissionDenied:
            return "系统通知权限已关闭"
        case .registeringWithRelay:
            return "正在上报至中继…"
        case let .registered(hostCount, _):
            return hostCount > 0 ? "APNs 推送已就绪" : "已获取令牌（待配对主机）"
        case .failed:
            return "推送注册异常"
        }
    }

    var isReady: Bool {
        if case let .registered(hostCount, _) = self {
            return hostCount > 0
        }
        return false
    }
}

extension AppStore {
    /// 当前构建对应的 Apple APNs 环境标识（`PROTOCOL.md §6.1`）。
    static var currentAPNsEnvironment: String {
        #if DEBUG
        return "sandbox"
        #else
        return "production"
        #endif
    }

    static var currentAPNsEnvironmentDisplayName: String {
        currentAPNsEnvironment == "sandbox" ? "Sandbox" : "Production"
    }

    /// 绑定 `APNsBridge` 回调，并查询/拉起 APNs 注册。
    func setupAPNsAndDeepLinkBridge() {
        APNsBridge.shared.attach(
            onDeviceToken: { [weak self] tokenHex in
                guard let self else { return }
                self.apnsDeviceTokenHex = tokenHex
                Task {
                    await self.uploadAPNsTokenToPairedHosts(tokenHex)
                }
            },
            onRegistrationError: { [weak self] message in
                guard let self else { return }
                self.apnsState = .failed(message)
                self.appendDiagnosticLog("APNs 注册失败：\(message)")
            },
            onDeepLinkURL: { [weak self] url in
                guard let self else { return }
                self.deepLinkRouter.enqueue(url: url, appStore: self)
            }
        )

        Task {
            await refreshAPNsAuthorizationStatus(requestIfNeeded: !hosts.isEmpty)
        }
    }

    /// 刷新系统通知权限状态；`requestIfNeeded` 为 `true` 时在未决定状态下向用户申请权限并触发系统注册。
    func refreshAPNsAuthorizationStatus(requestIfNeeded: Bool) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        apnsAuthorizationStatus = settings.authorizationStatus

        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            UIApplication.shared.registerForRemoteNotifications()
            if let tokenHex = apnsDeviceTokenHex {
                await uploadAPNsTokenToPairedHosts(tokenHex)
            }
        case .notDetermined:
            guard requestIfNeeded else { return }
            apnsState = .requestingPermission
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
                let updated = await center.notificationSettings()
                apnsAuthorizationStatus = updated.authorizationStatus
                if granted {
                    UIApplication.shared.registerForRemoteNotifications()
                    appendDiagnosticLog("已获取通知权限，正在向 Apple 请求 APNs 令牌")
                } else {
                    apnsState = .permissionDenied
                    appendDiagnosticLog("用户拒绝了通知权限")
                }
            } catch {
                apnsState = .failed(error.localizedDescription)
                appendDiagnosticLog("申请通知权限失败：\(error.localizedDescription)")
            }
        case .denied:
            apnsState = .permissionDenied
        @unknown default:
            break
        }
    }

    /// 设置页「重新注册」按钮触发：请求权限、刷新系统 APNs 令牌并重新上报全部已配对主机对应的中继节点。
    func reRegisterAPNs() async {
        await refreshAPNsAuthorizationStatus(requestIfNeeded: true)
    }

    /// 将当前设备 APNs Token 上报给全部已配对主机对应的 `pipi-relay`（`POST /v1/push/register`）。
    func uploadAPNsTokenToPairedHosts(_ tokenHex: String) async {
        let trimmed = tokenHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !deviceId.isEmpty else { return }

        let hostsWithRelay = hosts.filter { ($0.relayUrl?.isEmpty == false) }
        guard !hostsWithRelay.isEmpty else {
            apnsState = .registered(hostCount: 0, syncedAt: Date())
            return
        }

        apnsState = .registeringWithRelay
        let payload = PushRegisterRequest(
            deviceId: deviceId,
            deviceToken: trimmed,
            bundleId: PipiProtocolConstants.bundleID,
            apnsEnv: Self.currentAPNsEnvironment
        )

        var successCount = 0
        var lastError: String?

        for host in hostsWithRelay {
            guard let relayUrl = host.relayUrl else { continue }
            do {
                let secrets = try await hostStore.loadSecrets(hostId: host.hostId)
                try await pushClient.registerDeviceToken(
                    relayUrl: relayUrl,
                    relayDeviceToken: secrets.relayDeviceToken,
                    payload: payload
                )
                successCount += 1
            } catch {
                lastError = error.localizedDescription
            }
        }

        if successCount > 0 {
            let now = Date()
            apnsLastSyncedAt = now
            apnsState = .registered(hostCount: successCount, syncedAt: now)
            appendDiagnosticLog(
                "APNs 令牌已上报至 \(successCount) 台主机中继（\(Self.currentAPNsEnvironmentDisplayName)）"
            )
        } else if let lastError {
            apnsState = .failed(lastError)
            appendDiagnosticLog("APNs 令牌上报失败：\(lastError)")
        }
    }
}
