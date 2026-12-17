import Foundation

/// 语音识别引擎选择。
public enum VoiceEnginePreference: String, CaseIterable, Codable, Sendable, Equatable {
    case xfyun
    case openAI

    /// 默认识别引擎：讯飞语音听写（流式版）。
    public static let defaultPreference: VoiceEnginePreference = .xfyun

    public var title: String {
        switch self {
        case .xfyun: return "讯飞语音听写"
        case .openAI: return "OpenAI 语音直连大模型"
        }
    }

    public var explanation: String {
        switch self {
        case .xfyun:
            return "科大讯飞语音听写（流式版），需要填写讯飞 AppID、APIKey 与 APISecret；音频实时发送到讯飞识别服务，不写入磁盘"
        case .openAI:
            return "结束聆听后把整段音频直接发给 OpenAI 多模态模型，由模型理解并整理成一条清晰的指令文本；需要填写 OpenAI API Key，整段执行而非边说边做"
        }
    }
}

/// 讯飞语音听写配置：AppID + APIKey + APISecret。
public struct XfyunConfig: Equatable, Sendable {
    public var appID: String
    public var apiKey: String
    public var apiSecret: String

    public init(appID: String = "", apiKey: String = "", apiSecret: String = "") {
        self.appID = appID
        self.apiKey = apiKey
        self.apiSecret = apiSecret
    }

    public var trimmed: XfyunConfig {
        XfyunConfig(
            appID: appID.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            apiSecret: apiSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    public var isComplete: Bool {
        let value = trimmed
        return !value.appID.isEmpty && !value.apiKey.isEmpty && !value.apiSecret.isEmpty
    }

    public var missingFieldTitles: [String] {
        let value = trimmed
        var missing: [String] = []
        if value.appID.isEmpty { missing.append("AppID") }
        if value.apiKey.isEmpty { missing.append("APIKey") }
        if value.apiSecret.isEmpty { missing.append("APISecret") }
        return missing
    }
}

/// 讯飞配置的读写接口。默认实现把 AppID 存在偏好设置，APIKey / APISecret 存在钥匙串。
public protocol XfyunConfigStore: Sendable {
    func load() throws -> XfyunConfig
    func save(_ config: XfyunConfig) throws
    func clear() throws
}

public struct KeychainXfyunConfigStore: XfyunConfigStore, @unchecked Sendable {
    public static let appIDDefaultsKey = "saydo.xfyun.appId.v1"
    public static let apiKeyAccount = "xfyun.apiKey"
    public static let apiSecretAccount = "xfyun.apiSecret"

    private let keyStore: any APIKeyStore
    private let defaults: UserDefaults
    private let environment: [String: String]

    public init(
        keyStore: any APIKeyStore = KeychainAPIKeyStore(),
        defaults: UserDefaults = .standard,
        environment: [String: String] = [:]
    ) {
        self.keyStore = keyStore
        self.defaults = defaults
        self.environment = environment
    }

    private func environmentValue(_ names: [String]) -> String? {
        for name in names {
            if let value = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
        }
        return nil
    }

    public func load() throws -> XfyunConfig {
        let appID = environmentValue(["SAYDO_XFYUN_APP_ID", "XFYUN_APP_ID"])
            ?? defaults.string(forKey: Self.appIDDefaultsKey)
            ?? ""
        let apiKey: String
        if let value = environmentValue(["SAYDO_XFYUN_API_KEY", "XFYUN_API_KEY"]) {
            apiKey = value
        } else {
            apiKey = try keyStore.apiKey(for: Self.apiKeyAccount) ?? ""
        }
        let apiSecret: String
        if let value = environmentValue(["SAYDO_XFYUN_API_SECRET", "XFYUN_API_SECRET"]) {
            apiSecret = value
        } else {
            apiSecret = try keyStore.apiKey(for: Self.apiSecretAccount) ?? ""
        }
        return XfyunConfig(appID: appID, apiKey: apiKey, apiSecret: apiSecret)
    }

    public func save(_ config: XfyunConfig) throws {
        let value = config.trimmed
        guard !value.apiKey.isEmpty, !value.apiSecret.isEmpty else {
            throw APIKeyStoreError.emptyKey
        }
        defaults.set(value.appID, forKey: Self.appIDDefaultsKey)
        try keyStore.saveAPIKey(value.apiKey, for: Self.apiKeyAccount)
        try keyStore.saveAPIKey(value.apiSecret, for: Self.apiSecretAccount)
    }

    public func clear() throws {
        defaults.removeObject(forKey: Self.appIDDefaultsKey)
        try keyStore.deleteAPIKey(for: Self.apiKeyAccount)
        try keyStore.deleteAPIKey(for: Self.apiSecretAccount)
    }
}
