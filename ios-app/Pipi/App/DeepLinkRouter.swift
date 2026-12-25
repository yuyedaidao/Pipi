import Foundation
import PipiNetwork
import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// DeepLink 命中离线主机时的可恢复提示模型。
struct DeepLinkOfflinePrompt: Identifiable, Equatable {
    let id = UUID()
    let hostId: String
    let hostName: String
    let lastSeenAt: Int64?
    let destination: AppRoute
    let originalLink: PipiDeepLink
}

/// 统一消费冷启动与热后台 `pipi://` DeepLink（`docs/ios-design.md §3.3` & `PROTOCOL.md §6.4`）。
@Observable
@MainActor
final class DeepLinkRouter {
    var pendingLink: PipiDeepLink?
    var offlinePrompt: DeepLinkOfflinePrompt?

    /// 解析并排队外部 URL（`pipi://pair` 直达配对弹窗，`review`/`session` 入队等待宿主就绪后直达）。
    func enqueue(url: URL, appStore: AppStore) {
        do {
            let link = try PipiDeepLink.parse(url: url)
            switch link {
            case let .pair(payload):
                appStore.pendingPairing = PairingRequest(payload: payload, source: .externalLink)
                appStore.appendDiagnosticLog("收到外部配对链接")
            case .review, .session:
                pendingLink = link
                appStore.appendDiagnosticLog("收到 DeepLink 路由，准备直达目标页面")
            }
        } catch {
            appStore.lastAlertMessage = error.localizedDescription
        }
    }

    /// 当 `AppStore` 完成冷启动加载后消费挂起的 DeepLink；如目标主机已确认为离线，弹出离线恢复提示。
    func consumeIfReady(appStore: AppStore, navigationPath: inout NavigationPath) {
        guard appStore.isBootstrapped, let link = pendingLink else { return }

        switch link {
        case .pair:
            pendingLink = nil

        case let .review(hostId, reviewId):
            pendingLink = nil
            let existingPending = appStore.workspace.pendingReviews.first {
                $0.hostId == hostId && $0.review.reviewId == reviewId
            }
            let target = existingPending.map(PlanReviewTarget.init(pendingItem:))
                ?? PlanReviewTarget(hostId: hostId, reviewId: reviewId)
            routeToHostTarget(
                hostId: hostId,
                destination: .planReview(target),
                originalLink: link,
                appStore: appStore,
                navigationPath: &navigationPath
            )

        case let .session(hostId, sessionId):
            pendingLink = nil
            let key = SessionKey(hostId: hostId, sessionId: sessionId)
            routeToHostTarget(
                hostId: hostId,
                destination: .chat(key),
                originalLink: link,
                appStore: appStore,
                navigationPath: &navigationPath
            )
        }
    }

    /// 从离线提示中触发重连并再次尝试进入目标页。
    func retryOfflinePrompt(appStore: AppStore, navigationPath: inout NavigationPath) {
        guard let prompt = offlinePrompt else { return }
        offlinePrompt = nil
        let hostId = prompt.hostId
        let destination = prompt.destination
        Task {
            await appStore.reconnectHost(hostId: hostId)
        }
        navigate(to: destination, navigationPath: &navigationPath)
    }

    private func routeToHostTarget(
        hostId: String,
        destination: AppRoute,
        originalLink: PipiDeepLink,
        appStore: AppStore,
        navigationPath: inout NavigationPath
    ) {
        guard let host = appStore.hosts.first(where: { $0.hostId == hostId }) else {
            appStore.lastAlertMessage = "未找到对应的已配对主机，请确认已扫码配对后重试。"
            return
        }

        let status = appStore.runtimeByHostId[hostId]
        if let state = status?.connectionState {
            switch state {
            case let .hostOffline(lastSeenAt: lastSeenAt):
                offlinePrompt = DeepLinkOfflinePrompt(
                    hostId: hostId,
                    hostName: host.hostName,
                    lastSeenAt: lastSeenAt ?? host.lastSeenAt,
                    destination: destination,
                    originalLink: originalLink
                )
                return
            case .unauthorized:
                appStore.lastAlertMessage = "主机 \(host.hostName) 认证已失效，请前往主机管理重新扫码配对。"
                return
            case .connected, .connecting, .reconnecting, .disconnected:
                break
            }
        }

        navigate(to: destination, navigationPath: &navigationPath)
    }

    private func navigate(to destination: AppRoute, navigationPath: inout NavigationPath) {
        navigationPath = NavigationPath()
        navigationPath.append(destination)
    }
}
