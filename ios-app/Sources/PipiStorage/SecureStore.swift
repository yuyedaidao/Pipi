import Foundation
import OSLog
import PipiProtocol
import Security

/// 安全存储与本地持久化错误。
public enum PipiStorageError: Error, Sendable, Equatable, LocalizedError {
    case keychainFailure(status: Int32, operation: String)
    case encodingFailed(String)
    case decodingFailed(String)
    case hostNotFound(String)
    case simulatedFailure(String)

    public var errorDescription: String? {
        switch self {
        case let .keychainFailure(status, operation):
            return "Keychain \(operation) 失败 (OSStatus: \(status))"
        case let .encodingFailed(detail):
            return "本地存储编码失败: \(detail)"
        case let .decodingFailed(detail):
            return "本地存储解码失败: \(detail)"
        case let .hostNotFound(hostId):
            return "未找到已配对宿主机: \(hostId)"
        case let .simulatedFailure(detail):
            return "存储写入失败: \(detail)"
        }
    }
}

/// 敏感凭证与持久化 `epoch` 的底层安全键值存储协议。
public protocol SecureStore: Sendable {
    func read(account: String) async throws -> Data?
    func write(_ data: Data, account: String) async throws
    func delete(account: String) async throws
}

/// 基于 Apple Security Keychain 的生产实现。
///
/// 安全红线（`docs/ios-design.md §4.3`）：
/// - 全部条目强制绑定 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`；
/// - 强制设置 `kSecAttrSynchronizable = false`，永不同步至 iCloud 钥匙串。
public actor KeychainSecureStore: SecureStore {
    private static let logger = Logger(subsystem: PipiProtocolConstants.bundleID, category: "KeychainStore")

    public let service: String

    public init(service: String = "\(PipiProtocolConstants.bundleID).secure") {
        self.service = service
    }

    public func read(account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            Self.logger.error("keychain read failed for account \(account, privacy: .private) status=\(status)")
            throw PipiStorageError.keychainFailure(status: status, operation: "read")
        }
        return result as? Data
    }

    public func write(_ data: Data, account: String) throws {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            Self.logger.error("keychain update failed for account \(account, privacy: .private) status=\(updateStatus)")
            throw PipiStorageError.keychainFailure(status: updateStatus, operation: "update")
        }

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            Self.logger.error("keychain add failed for account \(account, privacy: .private) status=\(addStatus)")
            throw PipiStorageError.keychainFailure(status: addStatus, operation: "add")
        }
    }

    public func delete(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            Self.logger.error("keychain delete failed for account \(account, privacy: .private) status=\(status)")
            throw PipiStorageError.keychainFailure(status: status, operation: "delete")
        }
    }
}

/// 并发安全的内存版 `SecureStore`，用于 `swift test` 在 macOS/CI 环境零弹窗运行并支持写失败注入。
public actor InMemorySecureStore: SecureStore {
    private var storage: [String: Data] = [:]
    private var failNextWrite = false

    public init() {}

    public func setFailNextWrite(_ shouldFail: Bool) {
        failNextWrite = shouldFail
    }

    public func read(account: String) -> Data? {
        storage[account]
    }

    public func write(_ data: Data, account: String) throws {
        if failNextWrite {
            failNextWrite = false
            throw PipiStorageError.simulatedFailure("simulated secure store write failure")
        }
        storage[account] = data
    }

    public func delete(account: String) {
        storage.removeValue(forKey: account)
    }

    public func storedAccountKeys() -> Set<String> {
        Set(storage.keys)
    }
}
