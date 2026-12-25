import Dispatch
import Foundation
import OSLog
import PipiProtocol
import UIKit
import UserNotifications

/// 在 Swift 6 严格并发模式下，将非 `@Sendable` 的 UIKit / UserNotifications 回调安全交接至主线程执行。
private final class MainThreadCallbackBox: @unchecked Sendable {
    private let action: () -> Void

    init(_ action: @escaping () -> Void) {
        self.action = action
    }

    @MainActor
    func invoke() {
        action()
    }
}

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
        _: UIApplication,
        didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        registerNotificationCategories(on: center)
        return true
    }

    func application(
        _: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let hexToken = deviceToken.map { String(format: "%02x", $0) }.joined()
        Self.logger.info("received APNs device token (length: \(hexToken.count) hex chars)")
        Task { @MainActor in
            APNsBridge.shared.receiveDeviceToken(hexToken)
        }
    }

    func application(
        _: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        let message = error.localizedDescription
        Self.logger.error("APNs registration failed: \(message, privacy: .public)")
        Task { @MainActor in
            APNsBridge.shared.receiveRegistrationError(message)
        }
    }

    /// 前台展示通知：使用同步 `withCompletionHandler` 签名，避免 Swift `nonisolated async` 桥接 thunk
    /// 在协作线程池回调 `completionHandler` 触发 UIKit 主线程断言崩溃。
    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent _: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let options: UNNotificationPresentationOptions = [.banner, .sound, .list]
        if Thread.isMainThread {
            completionHandler(options)
        } else {
            let box = MainThreadCallbackBox { completionHandler(options) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    box.invoke()
                }
            }
        }
    }

    /// 通知点击回调：严格在主线程投递 DeepLink 并调用系统 `completionHandler()`。
    /// 说明：UIKit 会在 `completionHandler()` 内执行状态恢复快照（`_updateSnapshotAndStateRestorationWithAction:`），
    /// 若使用 `nonisolated ... async` 签名，Swift 运行时会在后台协作线程触发 `completionHandler()` 导致 `SIGABRT`。
    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let url = Self.extractDeepLinkURL(from: response.notification.request.content.userInfo)
        Self.logger.info(
            "didReceive notification response (hasDeepLink: \(url != nil, privacy: .public), mainThread: \(Thread.isMainThread, privacy: .public))"
        )
        if Thread.isMainThread {
            if let url {
                MainActor.assumeIsolated {
                    APNsBridge.shared.receiveDeepLinkURL(url)
                }
            }
            completionHandler()
        } else {
            let box = MainThreadCallbackBox(completionHandler)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let url {
                        APNsBridge.shared.receiveDeepLinkURL(url)
                    }
                    box.invoke()
                }
            }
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
