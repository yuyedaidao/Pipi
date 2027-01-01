import Foundation
import PipiProtocol

/// 应用外观偏好（严格对齐 `docs/ios-design.md §2.2` 统一文案：跟随系统 / 浅色 / 深色）。
public enum AppearancePreference: String, Sendable, Codable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// 工具调用卡片默认展示状态。
public enum ToolCardDefaultState: String, Sendable, Codable, CaseIterable, Identifiable {
    case collapsed
    case expanded

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .collapsed: return "默认折叠"
        case .expanded: return "默认展开"
        }
    }
}

/// 会话运行中默认发送行为（`steer` 立即插话 / `follow_up` 排队追问，M2-03）。
public enum RunningSendMode: String, Sendable, Codable, CaseIterable, Identifiable {
    case steer
    case followUp = "follow_up"

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .steer: return "立即插话 (steer)"
        case .followUp: return "排队追问 (follow_up)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .steer: return "插话"
        case .followUp: return "排队"
        }
    }
}

/// 全局应用设置快照（对应独立 `Settings` 页面 6 大分组中的持久化项）。
public struct AppPreferences: Sendable, Codable, Equatable {
    public var appearance: AppearancePreference
    public var wrapCodeLines: Bool
    public var hapticsEnabled: Bool
    public var confirmBeforeApprove: Bool
    public var toolCardDefaultState: ToolCardDefaultState
    public var defaultPlanOnly: Bool
    public var runningSendMode: RunningSendMode
    public var deviceName: String
    public var appLockEnabled: Bool
    public var notifyPlanReview: Bool
    public var notifyUIRequest: Bool
    public var notifyTaskDone: Bool
    public var recentModelKeys: [String]
    public var recentSlashCommands: [String]

    public init(
        appearance: AppearancePreference = .system,
        wrapCodeLines: Bool = false,
        hapticsEnabled: Bool = true,
        confirmBeforeApprove: Bool = true,
        toolCardDefaultState: ToolCardDefaultState = .collapsed,
        defaultPlanOnly: Bool = true,
        runningSendMode: RunningSendMode = .steer,
        deviceName: String = "我的 iPhone",
        appLockEnabled: Bool = false,
        notifyPlanReview: Bool = true,
        notifyUIRequest: Bool = true,
        notifyTaskDone: Bool = true,
        recentModelKeys: [String] = [],
        recentSlashCommands: [String] = []
    ) {
        self.appearance = appearance
        self.wrapCodeLines = wrapCodeLines
        self.hapticsEnabled = hapticsEnabled
        self.confirmBeforeApprove = confirmBeforeApprove
        self.toolCardDefaultState = toolCardDefaultState
        self.defaultPlanOnly = defaultPlanOnly
        self.runningSendMode = runningSendMode
        self.deviceName = deviceName
        self.appLockEnabled = appLockEnabled
        self.notifyPlanReview = notifyPlanReview
        self.notifyUIRequest = notifyUIRequest
        self.notifyTaskDone = notifyTaskDone
        self.recentModelKeys = recentModelKeys
        self.recentSlashCommands = recentSlashCommands
    }

    private enum CodingKeys: String, CodingKey {
        case appearance
        case wrapCodeLines
        case hapticsEnabled
        case confirmBeforeApprove
        case toolCardDefaultState
        case defaultPlanOnly
        case runningSendMode
        case deviceName
        case appLockEnabled
        case notifyPlanReview
        case notifyUIRequest
        case notifyTaskDone
        case recentModelKeys
        case recentSlashCommands
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        appearance = try container.decodeIfPresent(AppearancePreference.self, forKey: .appearance) ?? .system
        wrapCodeLines = try container.decodeIfPresent(Bool.self, forKey: .wrapCodeLines) ?? false
        hapticsEnabled = try container.decodeIfPresent(Bool.self, forKey: .hapticsEnabled) ?? true
        confirmBeforeApprove = try container.decodeIfPresent(Bool.self, forKey: .confirmBeforeApprove) ?? true
        toolCardDefaultState = try container.decodeIfPresent(
            ToolCardDefaultState.self,
            forKey: .toolCardDefaultState
        ) ?? .collapsed
        defaultPlanOnly = try container.decodeIfPresent(Bool.self, forKey: .defaultPlanOnly) ?? true
        runningSendMode = try container.decodeIfPresent(RunningSendMode.self, forKey: .runningSendMode) ?? .steer
        deviceName = try container.decodeIfPresent(String.self, forKey: .deviceName) ?? "我的 iPhone"
        appLockEnabled = try container.decodeIfPresent(Bool.self, forKey: .appLockEnabled) ?? false
        notifyPlanReview = try container.decodeIfPresent(Bool.self, forKey: .notifyPlanReview) ?? true
        notifyUIRequest = try container.decodeIfPresent(Bool.self, forKey: .notifyUIRequest) ?? true
        notifyTaskDone = try container.decodeIfPresent(Bool.self, forKey: .notifyTaskDone) ?? true
        recentModelKeys = try container.decodeIfPresent([String].self, forKey: .recentModelKeys) ?? []
        recentSlashCommands = try container.decodeIfPresent([String].self, forKey: .recentSlashCommands) ?? []
    }
}

/// 偏好设置存储协议。
public protocol PreferencesStore: Sendable {
    func load() async -> AppPreferences
    func save(_ preferences: AppPreferences) async
}

/// 基于 `UserDefaults` 的非敏感设置持久化存储（仅保存 UI 偏好，绝不存密钥或 Token）。
public actor UserDefaultsPreferencesStore: PreferencesStore {
    private static let storageKey = "com.wyq.pipi.preferences.v1"

    private let suiteName: String?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    public func load() -> AppPreferences {
        let defaults = resolveDefaults()
        guard let data = defaults.data(forKey: Self.storageKey),
              let decoded = try? decoder.decode(AppPreferences.self, from: data)
        else {
            return AppPreferences()
        }
        return decoded
    }

    public func save(_ preferences: AppPreferences) {
        let defaults = resolveDefaults()
        if let data = try? encoder.encode(preferences) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    private func resolveDefaults() -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }
}

/// 内存版偏好设置存储（供单元测试与 SwiftUI `#Preview` 使用）。
public actor InMemoryPreferencesStore: PreferencesStore {
    private var current: AppPreferences

    public init(initial: AppPreferences = AppPreferences()) {
        current = initial
    }

    public func load() -> AppPreferences {
        current
    }

    public func save(_ preferences: AppPreferences) {
        current = preferences
    }
}
