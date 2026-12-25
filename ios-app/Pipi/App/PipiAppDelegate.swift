import Foundation
import OSLog
import PipiProtocol
import UIKit
import UserNotifications

/// 主线程 APNs 回调与冷启动缓冲桥接（避免 AppDelegate 早于 SwiftUI `AppStore.bootstrap()` 丢失 Token 或点击通知）。
@MainActor
final class APNsBridge {
    static let shared = APNsBridge()

    private var bufferedDeviceTokenHex: String?
    private var bufferedRegistrationError: String?
    private var bufferedDeepLinkURL: URL?

    private var onDeviceToken: ((String) -> Void)?
    private var onRegistrationError: ((String) -> Void)?
    private var onDeepLinkURL: ((URL) -> Void)?

    private init() {}

    func attach(
        onDeviceToken: @escaping (String) -> Void,
        onRegistrationError: @escaping (String) -> Void,
        onDeepLinkURL: @escaping (URL) -> Void
    ) {
        self.onDeviceToken = onDeviceToken
        self.onRegistrationError = onRegistrationError
        self.onDeepLinkURL = onDeepLinkURL

        if let token = bufferedDeviceTokenHex {
            bufferedDeviceTokenHex = nil
            onDeviceToken(token)
        }
        if let err = bufferedRegistrationError {
            bufferedRegistrationError = nil
            onRegistrationError(err)
        }
        if let url = bufferedDeepLinkURL {
            bufferedDeepLinkURL = nil
            onDeepLinkURL(url)
        }
    }

    func receiveDeviceToken(_ tokenHex: String) {
        if let onDeviceToken {
            onDeviceToken(tokenHex)
        } else {
            bufferedDeviceTokenHex = tokenHex
        }
    }

    func receiveRegistrationError(_ message: String) {
        if let onRegistrationError {
            onRegistrationError(message)
        } else {
            bufferedRegistrationError = message
        }
    }

    func receiveDeepLinkURL(_ url: URL) {
        if let onDeepLinkURL {
            onDeepLinkURL(url)
        } else {
            bufferedDeepLinkURL = url
        }
    }
}

/// iOS 系统级 `UIApplicationDelegate` 与 `UNUserNotificationCenterDelegate`（仅处理 APNs 令牌与通知点击路由）。
final class PipiAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private static let logger = Logger(subsystem: PipiProtocolConstants.bundleID, category: "APNs")

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        registerNotificationCategories(on: center)
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let hexToken = deviceToken.map { String(format: "%02x", $0) }.joined()
        Self.logger.info("received APNs device token (length: \(hexToken.count) hex chars)")
        Task { @MainActor in
            APNsBridge.shared.receiveDeviceToken(hexToken)
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        let message = error.localizedDescription
        Self.logger.error("APNs registration failed: \(message, privacy: .public)")
        Task { @MainActor in
            APNsBridge.shared.receiveRegistrationError(message)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        guard let url = Self.extractDeepLinkURL(from: userInfo) else { return }
        await MainActor.run {
            APNsBridge.shared.receiveDeepLinkURL(url)
        }
    }

    /// 注册通知类别（严格遵守 `ADR-05`：不提供高危的锁屏免解锁盲审 Action，点击通知均经解锁进入 App 原生页）。
    private func registerNotificationCategories(on center: UNUserNotificationCenter) {
        let categories: Set<UNNotificationCategory> = [
            UNNotificationCategory(
                identifier: APNsCategory.planReview.rawValue,
                actions: [],
                intentIdentifiers: [],
                options: []
            ),
            UNNotificationCategory(
                identifier: APNsCategory.uiConfirm.rawValue,
                actions: [],
                intentIdentifiers: [],
                options: []
            ),
            UNNotificationCategory(
                identifier: APNsCategory.taskDone.rawValue,
                actions: [],
                intentIdentifiers: [],
                options: []
            ),
        ]
        center.setNotificationCategories(categories)
    }

    /// 从 APNs `userInfo.pipi` 提取 `pipi://` DeepLink URL（优先读取 `deepLink`，缺省按字段兜底构造）。
    private nonisolated static func extractDeepLinkURL(from userInfo: [AnyHashable: Any]) -> URL? {
        guard let pipiDict = userInfo["pipi"] as? [String: Any] else { return nil }
        if let rawLink = pipiDict["deepLink"] as? String,
           let url = URL(string: rawLink),
           url.scheme?.lowercased() == "pipi" {
            return url
        }
        guard let hostId = pipiDict["hostId"] as? String, !hostId.isEmpty else { return nil }
        if let reviewId = pipiDict["reviewId"] as? String, !reviewId.isEmpty {
            return URL(string: "pipi://review/\(hostId)/\(reviewId)")
        }
        if let sessionId = pipiDict["sessionId"] as? String, !sessionId.isEmpty {
            return URL(string: "pipi://session/\(hostId)/\(sessionId)")
        }
        return nil
    }
}
