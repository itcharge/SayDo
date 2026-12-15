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
            return "该密钥来源是只读的，无法保存到其中。"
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
        var names: [String] = []
        if account == ModelProfile.deepSeekFlashID {
            names.append("DEEPSEEK_API_KEY")
        }
        names.append("SAYDO_API_KEY_\(sanitized)")
        return names
    }
}

/// 先读 Keychain，再回退环境变量；写入和删除只作用于 Keychain。
public struct CompositeAPIKeyStore: APIKeyStore, Sendable {
    public let primary: any APIKeyStore
    public let fallback: (any APIKeyStore)?

    public init(primary: any APIKeyStore, fallback: (any APIKeyStore)? = nil) {
        self.primary = primary
        self.fallback = fallback
    }

    public func apiKey(for account: String) throws -> String? {
        if let value = try primary.apiKey(for: account), !value.isEmpty {
            return value
        }
        if let fallback, let value = try fallback.apiKey(for: account), !value.isEmpty {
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
