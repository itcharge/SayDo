import Foundation
import Security

public enum APIKeyStoreError: Error, Equatable, LocalizedError, Sendable {
    case emptyKey
    case keychain(status: Int32, operation: String)
    case invalidData
    case readOnly

    public var errorDescription: String? {
        switch self {
        case .emptyKey:
            return "API Key 不能为空。"
        case .keychain(let status, let operation):
            return "钥匙串\(operation)失败（错误码 \(status)）。"
        case .invalidData:
            return "钥匙串中的 API Key 数据无效。"
        case .readOnly:
            return "当前密钥来自环境变量（只读），无法保存到钥匙串；请修改环境变量或关闭 SAYDO_USE_ENV_KEYS。"
        }
    }
}

public protocol APIKeyStore: Sendable {
    func apiKey(for account: String) throws -> String?
    func saveAPIKey(_ key: String, for account: String) throws
    func deleteAPIKey(for account: String) throws
}

/// 正式存储：macOS 登录钥匙串中的通用密码条目，Service 绑定应用 Bundle ID。
public struct KeychainAPIKeyStore: APIKeyStore, Sendable {
    public let service: String

    public init(service: String = "com.saydo.mac") {
        self.service = service
    }

    /// 非交互读取标志：请求系统不要为读取密钥弹出钥匙串授权对话框，
    /// 需要交互授权时直接失败而不是阻塞调用线程（例如启动阶段刷新密钥状态）。
    /// 注：`kSecUseAuthenticationUIFail` 常量在新 SDK 中已标记废弃，这里直接使用其底层字符串值
    /// （"u_AuthUIF." 末尾的点是系统常量的一部分，不能省）。
    static let noInteractionQueryKey: String = kSecUseAuthenticationUI as String
    static let noInteractionQueryValue: String = "u_AuthUIF."

    public func apiKey(for account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            Self.noInteractionQueryKey: Self.noInteractionQueryValue,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw APIKeyStoreError.keychain(status: status, operation: "读取")
        }
        guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw APIKeyStoreError.invalidData
        }
        return value
    }

    public func saveAPIKey(_ key: String, for account: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw APIKeyStoreError.emptyKey }
        guard let data = trimmed.data(using: .utf8) else {
            throw APIKeyStoreError.invalidData
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw APIKeyStoreError.keychain(status: updateStatus, operation: "更新")
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw APIKeyStoreError.keychain(status: addStatus, operation: "保存")
        }
    }

    public func deleteAPIKey(for account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw APIKeyStoreError.keychain(status: status, operation: "删除")
        }
    }
}

/// 开发期只读回退：DEEPSEEK_API_KEY 等环境变量。不参与写入。
public struct EnvironmentAPIKeyStore: APIKeyStore, Sendable {
    public let values: [String: String]

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.values = environment
    }

    public func apiKey(for account: String) throws -> String? {
        for name in Self.environmentNames(for: account) {
            if let value = values[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    public func saveAPIKey(_ key: String, for account: String) throws {
        throw APIKeyStoreError.readOnly
    }

    public func deleteAPIKey(for account: String) throws {
        throw APIKeyStoreError.readOnly
    }

    public static func environmentNames(for account: String) -> [String] {
        let sanitized = String(account.uppercased().map { character -> Character in
            if character.isASCII, character.isLetter || character.isNumber {
                return character
            }
            return "_"
        })
        switch account {
        case ModelProfile.deepSeekFlashID:
            return ["DEEPSEEK_API_KEY", "SAYDO_API_KEY_\(sanitized)"]
        case "xfyun.apiKey":
            return ["SAYDO_XFYUN_API_KEY", "XFYUN_API_KEY", "SAYDO_API_KEY_\(sanitized)"]
        case "xfyun.apiSecret":
            return ["SAYDO_XFYUN_API_SECRET", "XFYUN_API_SECRET", "SAYDO_API_KEY_\(sanitized)"]
        case "openai.voice.apiKey":
            return ["SAYDO_OPENAI_API_KEY", "OPENAI_API_KEY", "SAYDO_API_KEY_\(sanitized)"]
        default:
            return ["SAYDO_API_KEY_\(sanitized)"]
        }
    }
}

/// 密钥存储工厂：统一决定钥匙串与环境变量的优先级。
/// - 默认：环境变量优先（只要对应变量非空就不读取钥匙串，避免重建后弹登录钥匙串密码框）；
///   未设置环境变量时照常读取钥匙串。
/// - `SAYDO_USE_ENV_KEYS=1/true/yes`：完全禁用钥匙串（只读环境变量），测试/真机验证推荐。
public enum APIKeyStoreFactory {
    public static let environmentOnlyFlag = "SAYDO_USE_ENV_KEYS"

    public static func isEnvironmentOnly(_ environment: [String: String]) -> Bool {
        guard let raw = environment[environmentOnlyFlag]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() else {
            return false
        }
        return raw == "1" || raw == "true" || raw == "yes"
    }

    public static func make(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        keychain: any APIKeyStore = KeychainAPIKeyStore()
    ) -> any APIKeyStore {
        let environmentStore = EnvironmentAPIKeyStore(environment: environment)
        if isEnvironmentOnly(environment) {
            return environmentStore
        }
        return CompositeAPIKeyStore(
            primary: keychain,
            fallback: environmentStore,
            preferFallback: true
        )
    }
}

/// 先读 Keychain，再回退环境变量；写入和删除只作用于 Keychain。
public struct CompositeAPIKeyStore: APIKeyStore, Sendable {
    public let primary: any APIKeyStore
    public let fallback: (any APIKeyStore)?
    /// 为 true 时优先读取 fallback（环境变量）；fallback 未命中时完全不触碰 primary（钥匙串）。
    public let preferFallback: Bool

    public init(
        primary: any APIKeyStore,
        fallback: (any APIKeyStore)? = nil,
        preferFallback: Bool = false
    ) {
        self.primary = primary
        self.fallback = fallback
        self.preferFallback = preferFallback
    }

    private func fallbackValue(for account: String) -> String? {
        guard let fallback,
              let value = try? fallback.apiKey(for: account),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    public func apiKey(for account: String) throws -> String? {
        if preferFallback, let value = fallbackValue(for: account) {
            return value
        }
        do {
            if let value = try primary.apiKey(for: account), !value.isEmpty {
                return value
            }
        } catch {
            // 钥匙串被锁定、未授权或交互被拒绝时不阻塞调用方，继续尝试环境变量兜底。
            if let value = fallbackValue(for: account) {
                return value
            }
            throw error
        }
        if let value = fallbackValue(for: account) {
            return value
        }
        return nil
    }

    public func saveAPIKey(_ key: String, for account: String) throws {
        try primary.saveAPIKey(key, for: account)
    }

    public func deleteAPIKey(for account: String) throws {
        try primary.deleteAPIKey(for: account)
    }
}
