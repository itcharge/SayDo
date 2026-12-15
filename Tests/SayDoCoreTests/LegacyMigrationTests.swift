import Foundation
import Testing
@testable import SayDoCore

@Suite("旧版本设置迁移")
struct LegacyMigrationTests {
    @Test("旧 sayclick.* 配置复制到 saydo.*，且不覆盖新键已有值")
    func settingsCopied() {
        let suiteName = "saydo.migration.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("openAI", forKey: "saydo.voice.engine.v1")
        let old: [String: Any] = [
            "sayclick.voice.engine.v1": "xfyun",
            "sayclick.voice.streaming.v1": false,
            "sayclick.xfyun.appId.v1": "test-app-id",
            "sayclick.profiles.v1": Data("{\"keychainAccount\":\"sayclick.profile.ABC\"}".utf8),
            "sayclick.openai.voice.model.v1": "gpt-6.3-astra",
            "unrelated.key": "keep-out",
        ]
        LegacySettingsMigration.apply(oldDomain: old, to: defaults)

        #expect(defaults.string(forKey: "saydo.voice.engine.v1") == "openAI")
        #expect(defaults.object(forKey: "saydo.voice.streaming.v1") != nil)
        #expect(defaults.bool(forKey: "saydo.voice.streaming.v1") == false)
        #expect(defaults.string(forKey: "saydo.xfyun.appId.v1") == "test-app-id")
        #expect(defaults.string(forKey: "saydo.openai.voice.model.v1") == "gpt-6.3-astra")
        let data = defaults.data(forKey: "saydo.profiles.v1") ?? Data()
        #expect(String(data: data, encoding: .utf8)?.contains("saydo.profile.ABC") == true)
        #expect(defaults.object(forKey: "unrelated.key") == nil)
    }

    @Test("钥匙串旧账号前缀迁移，其余账号保持不变")
    func keychainAccountRename() {
        #expect(LegacyKeychainMigration.migratedAccount("sayclick.profile.ABC") == "saydo.profile.ABC")
        #expect(LegacyKeychainMigration.migratedAccount("deepseek-flash") == "deepseek-flash")
        #expect(LegacyKeychainMigration.migratedAccount("xfyun.apiKey") == "xfyun.apiKey")
        #expect(LegacyKeychainMigration.migratedAccount("openai.voice.apiKey") == "openai.voice.apiKey")
    }
}
