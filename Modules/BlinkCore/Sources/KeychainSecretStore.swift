import Foundation
import Security

/// 敏感凭证安全存储协议（用于将 API Key 与偏好设置彻底隔离，并便于测试替换）。
public protocol SecretStoring: Sendable {
    func saveAPIKey(_ apiKey: String, account: String) throws
    func loadAPIKey(account: String) throws -> String?
    func deleteAPIKey(account: String) throws
}

/// Keychain 访问错误（严禁包含任何密钥明文）。
public enum KeychainSecretStoreError: LocalizedError, Equatable, Sendable {
    case encodingFailed
    case unexpectedData
    case osStatus(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "failed to encode secret data"
        case .unexpectedData:
            return "keychain returned unexpected secret payload"
        case let .osStatus(status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "keychain operation failed (\(status)): \(message)"
            }
            return "keychain operation failed with status \(status)"
        }
    }
}

/// 基于 macOS `Security.framework` 的 Keychain 密钥存储。
/// 所有 API Key 仅保存在系统钥匙串，严禁写入 `UserDefaults` 或在日志中输出明文。
public struct KeychainSecretStore: SecretStoring, Sendable {
    /// 默认 Keychain 服务名。
    public static let defaultService = "dev.blink.app.secrets"
    /// OpenAI 兼容端点 API Key 默认账号名。
    public static let openAIAPIKeyAccount = "openai.compatible.apiKey"
    /// 云端 Decisions API Key 默认账号名。
    public static let decisionsAPIKeyAccount = "decisions.api.key"

    public let service: String

    public init(service: String = KeychainSecretStore.defaultService) {
        self.service = service
    }

    /// 保存或更新指定账号的 API Key；当传入空字符串或纯空白时自动删除对应条目。
    public func saveAPIKey(_ apiKey: String, account: String = KeychainSecretStore.openAIAPIKeyAccount) throws {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try deleteAPIKey(account: account)
            return
        }

        guard let encoded = trimmed.data(using: .utf8) else {
            throw KeychainSecretStoreError.encodingFailed
        }

        let baseQuery = makeBaseQuery(account: account)
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = encoded

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }

        if addStatus == errSecDuplicateItem {
            let attributesToUpdate: [String: Any] = [
                kSecValueData as String: encoded,
            ]
            var updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributesToUpdate as CFDictionary)
            if updateStatus == errSecItemNotFound, let fallbackQuery = makeDefaultKeychainSearchQuery(from: baseQuery) {
                updateStatus = SecItemUpdate(fallbackQuery as CFDictionary, attributesToUpdate as CFDictionary)
            }
            guard updateStatus == errSecSuccess else {
                BlinkLog.app.error("failed to update keychain secret for account \(account, privacy: .public), status: \(updateStatus)")
                throw KeychainSecretStoreError.osStatus(updateStatus)
            }
            return
        }

        BlinkLog.app.error("failed to store keychain secret for account \(account, privacy: .public), status: \(addStatus)")
        throw KeychainSecretStoreError.osStatus(addStatus)
    }

    /// 读取指定账号的 API Key；条目不存在时返回 `nil`。
    public func loadAPIKey(account: String = KeychainSecretStore.openAIAPIKeyAccount) throws -> String? {
        let baseQuery = makeBaseQuery(account: account)
        var query = baseQuery
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound, var fallbackQuery = makeDefaultKeychainSearchQuery(from: baseQuery) {
            fallbackQuery[kSecReturnData as String] = kCFBooleanTrue
            fallbackQuery[kSecMatchLimit as String] = kSecMatchLimitOne
            status = SecItemCopyMatching(fallbackQuery as CFDictionary, &result)
        }
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            BlinkLog.app.error("failed to load keychain secret for account \(account, privacy: .public), status: \(status)")
            throw KeychainSecretStoreError.osStatus(status)
        }
        guard let data = result as? Data, let secret = String(data: data, encoding: .utf8) else {
            throw KeychainSecretStoreError.unexpectedData
        }
        return secret
    }

    /// 删除指定账号的 API Key；条目不存在时视为成功。
    public func deleteAPIKey(account: String = KeychainSecretStore.openAIAPIKeyAccount) throws {
        let baseQuery = makeBaseQuery(account: account)
        var status = SecItemDelete(baseQuery as CFDictionary)
        if status == errSecItemNotFound, let fallbackQuery = makeDefaultKeychainSearchQuery(from: baseQuery) {
            status = SecItemDelete(fallbackQuery as CFDictionary)
        }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            BlinkLog.app.error("failed to delete keychain secret for account \(account, privacy: .public), status: \(status)")
            throw KeychainSecretStoreError.osStatus(status)
        }
    }

    private func makeBaseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// 当宿主机钥匙串搜索列表异常缺失默认登录钥匙串时，显式回退至默认钥匙串进行检索与更新。
    private func makeDefaultKeychainSearchQuery(from baseQuery: [String: Any]) -> [String: Any]? {
        guard let defaultKeychain = (self as any DefaultKeychainResolving).resolveDefaultKeychain() else {
            return nil
        }
        var query = baseQuery
        query[kSecMatchSearchList as String] = [defaultKeychain]
        return query
    }
}

private protocol DefaultKeychainResolving {
    func resolveDefaultKeychain() -> SecKeychain?
}

extension KeychainSecretStore: DefaultKeychainResolving {
    @available(macOS, deprecated: 10.10)
    fileprivate func resolveDefaultKeychain() -> SecKeychain? {
        var defaultKeychain: SecKeychain?
        guard SecKeychainCopyDefault(&defaultKeychain) == errSecSuccess else {
            return nil
        }
        return defaultKeychain
    }
}
