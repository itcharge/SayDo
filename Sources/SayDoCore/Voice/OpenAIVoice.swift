import Foundation

/// OpenAI 语音直连大模型配置：API Key + 模型 + Base URL。
public struct OpenAIVoiceConfig: Equatable, Sendable {
    public static let defaultModel = "gpt-6.3-astra"
    public static let defaultBaseURL = "https://api.openai.com/v1"

    public var apiKey: String
    public var model: String
    public var baseURL: String

    public init(
        apiKey: String = "",
        model: String = OpenAIVoiceConfig.defaultModel,
        baseURL: String = OpenAIVoiceConfig.defaultBaseURL
    ) {
        self.apiKey = apiKey
        self.model = model
        self.baseURL = baseURL
    }

    public var trimmed: OpenAIVoiceConfig {
        OpenAIVoiceConfig(
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            model: model.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    public var isComplete: Bool {
        let value = trimmed
        return !value.apiKey.isEmpty && !value.model.isEmpty && value.responsesEndpoint != nil
    }

    public var missingFieldTitles: [String] {
        let value = trimmed
        var missing: [String] = []
        if value.apiKey.isEmpty { missing.append("API Key") }
        if value.model.isEmpty { missing.append("模型") }
        if value.responsesEndpoint == nil { missing.append("Base URL") }
        return missing
    }

    /// Responses API 端点：`<baseURL>/responses`，自动处理末尾斜杠。
    public var responsesEndpoint: URL? {
        let base = trimmed.baseURL
        guard !base.isEmpty, var components = URLComponents(string: base),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty else {
            return nil
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path + "/responses"
        return components.url
    }
}

/// OpenAI 语音配置读写接口。默认实现把 API Key 存钥匙串，模型与 Base URL 存偏好设置。
public protocol OpenAIVoiceConfigStore: Sendable {
    func load() throws -> OpenAIVoiceConfig
    func save(_ config: OpenAIVoiceConfig) throws
    func clear() throws
}

public struct KeychainOpenAIVoiceConfigStore: OpenAIVoiceConfigStore, @unchecked Sendable {
    public static let apiKeyAccount = "openai.voice.apiKey"
    public static let modelDefaultsKey = "saydo.openai.voice.model.v1"
    public static let baseURLDefaultsKey = "saydo.openai.voice.baseURL.v1"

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

    public func load() throws -> OpenAIVoiceConfig {
        let model = defaults.string(forKey: Self.modelDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let baseURL = defaults.string(forKey: Self.baseURLDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let apiKey: String
        if let value = environmentValue(["SAYDO_OPENAI_API_KEY", "OPENAI_API_KEY"]) {
            apiKey = value
        } else {
            apiKey = try keyStore.apiKey(for: Self.apiKeyAccount) ?? ""
        }
        return OpenAIVoiceConfig(
            apiKey: apiKey,
            model: model.isEmpty ? OpenAIVoiceConfig.defaultModel : model,
            baseURL: baseURL.isEmpty ? OpenAIVoiceConfig.defaultBaseURL : baseURL
        )
    }

    public func save(_ config: OpenAIVoiceConfig) throws {
        let value = config.trimmed
        guard !value.apiKey.isEmpty else { throw APIKeyStoreError.emptyKey }
        guard value.responsesEndpoint != nil else { throw APIKeyStoreError.invalidData }
        try keyStore.saveAPIKey(value.apiKey, for: Self.apiKeyAccount)
        defaults.set(value.model.isEmpty ? OpenAIVoiceConfig.defaultModel : value.model, forKey: Self.modelDefaultsKey)
        defaults.set(value.baseURL, forKey: Self.baseURLDefaultsKey)
    }

    public func clear() throws {
        defaults.removeObject(forKey: Self.modelDefaultsKey)
        defaults.removeObject(forKey: Self.baseURLDefaultsKey)
        try keyStore.deleteAPIKey(for: Self.apiKeyAccount)
    }
}

/// 构造 OpenAI Responses API 请求并解析返回文本。
public enum OpenAIVoiceRequest {
    /// 要求模型把语音整理成可直接执行的指令正文。
    public static func instruction(locale: Locale) -> String {
        let languageHint: String
        let code = locale.language.languageCode?.identifier.lowercased() ?? "zh"
        if code == "en" {
            languageHint = "用户说英文时输出英文指令；用户说中文时输出简体中文指令。"
        } else {
            languageHint = "使用与用户说话相同的语言：中文使用简体中文，英文使用英文。"
        }
        return """
        你是语音指令整理器。用户用语音说了一段要在这台电脑上执行的任务，下面是他的整段录音。请把录音里的话整理成一条清晰、可直接执行的电脑操作指令。

        要求：
        1. \(languageHint)
        2. 保留所有关键信息：应用名、文件名、网址、数字、金额、地点、时间、操作步骤与先后顺序。
        3. 去掉口头语、语气词、重复、停顿和“呃、那个”等填充词，可以补全必要的标点。
        4. 不要添加用户没有说过的要求或操作，不要回答问题，不要解释。
        5. 只输出整理后的指令正文，不要输出引号、前缀、列表符号、标题或 Markdown。
        """
    }

    public static func payload(
        config: OpenAIVoiceConfig,
        pcm: Data,
        sampleRate: Int = 16_000,
        locale: Locale
    ) -> Data? {
        let base64 = pcm.base64EncodedString()
        let payload: [String: Any] = [
            "model": config.trimmed.model,
            "store": false,
            "input": [
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "input_audio",
                            "audio_url": "data:audio/pcm;base64,\(base64)",
                            "format": [
                                "type": "audio/pcm",
                                "sample_rate": sampleRate,
                            ],
                        ],
                        [
                            "type": "input_text",
                            "text": instruction(locale: locale),
                        ],
                    ],
                ],
            ],
        ]
        guard JSONSerialization.isValidJSONObject(payload) else { return nil }
        return try? JSONSerialization.data(withJSONObject: payload)
    }

    public static func urlRequest(
        config: OpenAIVoiceConfig,
        pcm: Data,
        sampleRate: Int = 16_000,
        locale: Locale,
        timeout: TimeInterval = 20
    ) -> URLRequest? {
        let value = config.trimmed
        guard value.isComplete,
              let endpoint = value.responsesEndpoint,
              let body = payload(config: value, pcm: pcm, sampleRate: sampleRate, locale: locale) else {
            return nil
        }
        var request = URLRequest(url: endpoint, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(value.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    /// 提取 Responses API 返回的文本：优先顶层 `output_text`（若存在），否则拼接 `output[].content[].text`。
    public static func outputText(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let text = object["output_text"] as? String, !text.isEmpty {
            return text
        }
        guard let outputs = object["output"] as? [[String: Any]] else { return nil }
        var pieces: [String] = []
        for output in outputs {
            guard let contents = output["content"] as? [[String: Any]] else { continue }
            for content in contents {
                if let text = content["text"] as? String, !text.isEmpty {
                    pieces.append(text)
                }
            }
        }
        let joined = pieces.joined()
        return joined.isEmpty ? nil : joined
    }

    /// 从错误响应 JSON 中取出 `error.message`。
    public static func errorMessage(from data: Data?) -> String? {
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let error = object["error"] as? [String: Any] {
            if let message = error["message"] as? String, !message.isEmpty { return message }
            if let code = error["code"] as? String, !code.isEmpty { return code }
        }
        if let message = object["message"] as? String, !message.isEmpty { return message }
        return nil
    }

    /// 把 HTTP 状态码与响应体映射为面向用户的错误。
    public static func mapError(status: Int, data: Data?, fallback: String) -> VoiceEngineError {
        let detail = errorMessage(from: data)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let reason = detail.isEmpty ? fallback : detail
        switch status {
        case 401, 403:
            return .openAIAuthFailed("HTTP \(status)")
        case 429:
            return .openAIServiceFailed(status: status, reason: detail.isEmpty ? "请求过于频繁或额度不足" : detail)
        case 400...499:
            return .openAIServiceFailed(status: status, reason: reason)
        default:
            return .openAIServiceFailed(status: status, reason: reason)
        }
    }
}
