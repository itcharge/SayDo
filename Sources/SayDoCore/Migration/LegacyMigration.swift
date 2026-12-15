import Foundation
import Security

/// 应用由 SayClick 更名为 SayDo 后的一次性设置迁移：
/// Bundle ID 变化会切换到新的偏好设置域，这里把旧域中 `sayclick.*` 的配置复制到新的 `saydo.*` 键。
public enum LegacySettingsMigration {
    public static let oldBundleIdentifier = "com.sayclick.mac"
    public static let oldKeyPrefix = "sayclick."
    public static let newKeyPrefix = "saydo."
    public static let completionFlagKey = "saydo.migration.fromSayClick.settings.v1"

    /// 启动时调用：只执行一次，避免用户之后删除的配置又从旧域被还原。
    public static func migrateIfNeeded(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: completionFlagKey) else { return }
        let oldDomain = defaults.persistentDomain(forName: oldBundleIdentifier)
        apply(oldDomain: oldDomain, to: defaults)
        defaults.set(true, forKey: completionFlagKey)
    }

    public static func apply(oldDomain: [String: Any]?, to defaults: UserDefaults) {
        guard let oldDomain, !oldDomain.isEmpty else { return }
        var count = 0
        for (key, value) in oldDomain where key.hasPrefix(oldKeyPrefix) {
            let newKey = newKeyPrefix + key.dropFirst(oldKeyPrefix.count)
            guard defaults.object(forKey: newKey) == nil else { continue }
            defaults.set(migratedValue(value), forKey: newKey)
            count += 1
        }
        if count > 0 {
            DiagnosticLog.info("migrate", "settings copied from legacy domain keys=\(count)")
        }
    }

    private static func migratedValue(_ value: Any) -> Any {
        guard let data = value as? Data,
              let string = String(data: data, encoding: .utf8),
              string.contains("sayclick.profile.") else {
            return value
        }
        let replaced = string.replacingOccurrences(of: "sayclick.profile.", with: "saydo.profile.")
        return replaced.data(using: .utf8) ?? value
    }
}

/// 应用更名后把旧钥匙串 Service（旧 Bundle ID）下的条目复制到新 Service，避免已保存的 API Key 丢失。
public enum LegacyKeychainMigration {
    public static let oldService = "com.sayclick.mac"
    public static let newService = "com.saydo.mac"
    public static let completionFlagKey = "saydo.migration.fromSayClick.keychain.v1"

    /// 在后台队列执行迁移（旧条目可能触发系统钥匙串授权弹窗，不能阻塞主线程）。
    /// 返回 nil 表示读取旧 Service 失败，调用方不要写入完成标记以便下次重试。
    @MainActor
    public static func migrateAsync() async -> Int? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                let copied = migrate()
                continuation.resume(returning: copied)
            }
        }
    }

    /// 返回成功复制到新 Service 的条目数量；读取旧 Service 出错时返回 nil（下次启动重试）。
    /// 旧条目保留，便于回退旧版本。
    public static func migrate() -> Int? {
        let listQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: oldService,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
            KeychainAPIKeyStore.noInteractionQueryKey: KeychainAPIKeyStore.noInteractionQueryValue,
        ]
        var listResult: CFTypeRef?
        let listStatus = SecItemCopyMatching(listQuery as CFDictionary, &listResult)
        if listStatus == errSecItemNotFound { return 0 }
        guard listStatus == errSecSuccess, let items = listResult as? [[String: Any]] else {
            DiagnosticLog.info("migrate", "legacy keychain list status=\(listStatus)")
            return nil
        }

        var copied = 0
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String else { continue }
            let newAccount = migratedAccount(account)
            let existsQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: newService,
                kSecAttrAccount as String: newAccount,
                kSecMatchLimit as String: kSecMatchLimitOne,
                KeychainAPIKeyStore.noInteractionQueryKey: KeychainAPIKeyStore.noInteractionQueryValue,
            ]
            if SecItemCopyMatching(existsQuery as CFDictionary, nil) == errSecSuccess { continue }

            let dataQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: oldService,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                // 迁移在启动阶段执行，绝不弹出钥匙串授权对话框阻塞启动；
                // 若旧条目需要交互才能读取，则本次跳过，下次启动再试。
                KeychainAPIKeyStore.noInteractionQueryKey: KeychainAPIKeyStore.noInteractionQueryValue,
            ]
            var dataResult: CFTypeRef?
            let dataStatus = SecItemCopyMatching(dataQuery as CFDictionary, &dataResult)
            guard dataStatus == errSecSuccess, let data = dataResult as? Data else {
                DiagnosticLog.info("migrate", "legacy keychain item read status=\(dataStatus)")
                continue
            }

            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: newService,
                kSecAttrAccount as String: newAccount,
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            ]
            if SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess {
                copied += 1
            }
        }
        return copied
    }

    /// 自定义模型配置的钥匙串账号前缀同步改名。
    public static func migratedAccount(_ account: String) -> String {
        let oldPrefix = "sayclick.profile."
        guard account.hasPrefix(oldPrefix) else { return account }
        return "saydo.profile." + account.dropFirst(oldPrefix.count)
    }
}
