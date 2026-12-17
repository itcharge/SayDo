import Foundation
import Testing
@testable import SayDoCore

@Suite("OpenAIVoice")
struct OpenAIVoiceTests {
    // MARK: - 配置

    @Test("默认配置与端点拼接")
    func configDefaultsAndEndpoint() throws {
        let config = OpenAIVoiceConfig()
        #expect(config.model == "gpt-6.3-astra")
        #expect(config.baseURL == "https://api.openai.com/v1")
        #expect(!config.isComplete)
        #expect(config.missingFieldTitles == ["API Key"])

        let withKey = OpenAIVoiceConfig(apiKey: " fixture-key ", model: " gpt-6.3-astra ", baseURL: " https://api.openai.com/v1/ ").trimmed
        #expect(withKey.isComplete)
        #expect(withKey.apiKey == "fixture-key")
        let endpoint = try #require(withKey.responsesEndpoint)
        #expect(endpoint.absoluteString == "https://api.openai.com/v1/responses")

        let proxy = OpenAIVoiceConfig(apiKey: "sk", model: "m", baseURL: "https://proxy.example.com/custom/v1/")
        #expect(proxy.responsesEndpoint?.absoluteString == "https://proxy.example.com/custom/v1/responses")

        let invalid = OpenAIVoiceConfig(apiKey: "sk", model: "m", baseURL: "ftp://bad")
        #expect(!invalid.isComplete)
        #expect(invalid.responsesEndpoint == nil)
    }

    @Test("配置存储读写与清除")
    func configStoreRoundtrip() throws {
        let store = InMemoryAPIKeyStore()
        let suiteName = "saydo.openai.voice.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let configStore = KeychainOpenAIVoiceConfigStore(keyStore: store, defaults: defaults)

        let initial = try configStore.load()
        #expect(initial.apiKey.isEmpty)
        #expect(initial.model == OpenAIVoiceConfig.defaultModel)
        #expect(initial.baseURL == OpenAIVoiceConfig.defaultBaseURL)

        let config = OpenAIVoiceConfig(apiKey: "fixture-key-abc", model: "gpt-test", baseURL: "https://api.openai.com/v1")
        try configStore.save(config)
        #expect(try configStore.load() == config)

        try configStore.clear()
        let cleared = try configStore.load()
        #expect(cleared.apiKey.isEmpty)
        #expect(cleared.model == OpenAIVoiceConfig.defaultModel)
    }

    @Test("环境变量可提供 OpenAI 语音密钥且不读取钥匙串")
    func configStoreReadsEnvironment() throws {
        let store = InMemoryAPIKeyStore()
        let suiteName = "saydo.openai.voice.env.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let configStore = KeychainOpenAIVoiceConfigStore(
            keyStore: store,
            defaults: defaults,
            environment: ["OPENAI_API_KEY": "env-key"]
        )
        let config = try configStore.load()
        #expect(config.apiKey == "env-key")
        #expect(store.readCount() == 0)
    }

    @Test("缺少 API Key 时拒绝写入")
    func configStoreRejectsEmptyKey() {
        let store = InMemoryAPIKeyStore()
        let suiteName = "saydo.openai.voice.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let configStore = KeychainOpenAIVoiceConfigStore(keyStore: store, defaults: defaults)
        #expect(throws: APIKeyStoreError.self) {
            try configStore.save(OpenAIVoiceConfig(apiKey: "", model: "gpt-6.3-astra"))
        }
    }

    // MARK: - 请求构造

    @Test("请求体包含模型、input_audio、PCM 格式与指令文本")
    func payloadShape() throws {
        let config = OpenAIVoiceConfig(apiKey: "fixture-key")
        let pcm = Data([0x01, 0x02, 0x03, 0x04])
        let body = try #require(OpenAIVoiceRequest.payload(config: config, pcm: pcm, sampleRate: 16_000, locale: Locale(identifier: "zh-CN")))
        let root = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(root["model"] as? String == "gpt-6.3-astra")
        #expect(root["store"] as? Bool == false)

        let input = try #require(root["input"] as? [[String: Any]])
        #expect(input.count == 1)
        #expect(input[0]["role"] as? String == "user")
        let content = try #require(input[0]["content"] as? [[String: Any]])
        #expect(content.count == 2)

        let audio = content[0]
        #expect(audio["type"] as? String == "input_audio")
        #expect(audio["audio_url"] as? String == "data:audio/pcm;base64,\(pcm.base64EncodedString())")
        let format = try #require(audio["format"] as? [String: Any])
        #expect(format["type"] as? String == "audio/pcm")
        #expect(format["sample_rate"] as? Int == 16_000)

        let text = content[1]
        #expect(text["type"] as? String == "input_text")
        let instruction = try #require(text["text"] as? String)
        #expect(instruction.contains("语音指令"))
        #expect(instruction.contains("简体中文"))
    }

    @Test("英文语音语言提示输出英文指令")
    func instructionEnglish() {
        let zh = OpenAIVoiceRequest.instruction(locale: Locale(identifier: "zh-CN"))
        let en = OpenAIVoiceRequest.instruction(locale: Locale(identifier: "en-US"))
        #expect(zh != en)
        #expect(en.contains("英文"))
    }

    @Test("URLRequest 使用 Bearer 鉴权并指向 /responses")
    func urlRequestShape() throws {
        let config = OpenAIVoiceConfig(apiKey: " fixture-live-key ")
        let request = try #require(OpenAIVoiceRequest.urlRequest(config: config, pcm: Data(repeating: 0, count: 32), locale: Locale(identifier: "zh-CN")))
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-live-key")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.httpBody != nil)

        // 缺少 API Key 或 Base URL 不合法时不构造请求。
        #expect(OpenAIVoiceRequest.urlRequest(config: OpenAIVoiceConfig(), pcm: Data([0]), locale: Locale(identifier: "zh-CN")) == nil)
        #expect(OpenAIVoiceRequest.urlRequest(config: OpenAIVoiceConfig(apiKey: "sk", baseURL: ""), pcm: Data([0]), locale: Locale(identifier: "zh-CN")) == nil)
    }

    // MARK: - 响应解析

    @Test("从 output 数组提取返回文本")
    func parseOutputArray() throws {
        let json = """
        {
          "id": "resp_1",
          "object": "response",
          "status": "completed",
          "output": [
            {"type": "reasoning", "summary": []},
            {"type": "message", "role": "assistant", "content": [
              {"type": "output_text", "text": "打开浏览器，访问 example.com。"}
            ]}
          ]
        }
        """
        let text = OpenAIVoiceRequest.outputText(from: Data(json.utf8))
        #expect(text == "打开浏览器，访问 example.com。")
    }

    @Test("优先使用顶层 output_text 并拼接多段 content")
    func parseOutputTextVariants() throws {
        let top = """
        {"output_text": "直接返回的指令", "output": [{"content": [{"text": "旧文本"}]}]}
        """
        #expect(OpenAIVoiceRequest.outputText(from: Data(top.utf8)) == "直接返回的指令")

        let multi = """
        {"output": [{"content": [{"text": "打开"}, {"text": "微信"}]}]}
        """
        #expect(OpenAIVoiceRequest.outputText(from: Data(multi.utf8)) == "打开微信")

        #expect(OpenAIVoiceRequest.outputText(from: Data("{}".utf8)) == nil)
        #expect(OpenAIVoiceRequest.outputText(from: Data("not json".utf8)) == nil)
    }

    @Test("错误响应提取与状态码映射")
    func errorMapping() {
        let body = Data("""
        {"error": {"message": "Incorrect API key provided", "type": "invalid_request_error", "code": "invalid_api_key"}}
        """.utf8)
        #expect(OpenAIVoiceRequest.errorMessage(from: body) == "Incorrect API key provided")

        let unauthorized = OpenAIVoiceRequest.mapError(status: 401, data: body, fallback: "HTTP 401")
        guard case .openAIAuthFailed(let reason) = unauthorized else {
            Issue.record("401 应映射为 openAIAuthFailed")
            return
        }
        #expect(reason.contains("401"))

        let rateLimited = OpenAIVoiceRequest.mapError(status: 429, data: nil, fallback: "HTTP 429")
        guard case .openAIServiceFailed(let status, let message) = rateLimited else {
            Issue.record("429 应映射为 openAIServiceFailed")
            return
        }
        #expect(status == 429)
        #expect(message.contains("频繁"))

        let badRequest = OpenAIVoiceRequest.mapError(status: 400, data: body, fallback: "HTTP 400")
        guard case .openAIServiceFailed(let status2, let message2) = badRequest else {
            Issue.record("400 应映射为 openAIServiceFailed")
            return
        }
        #expect(status2 == 400)
        #expect(message2 == "Incorrect API key provided")
    }

    // MARK: - 引擎与权限

    @Test("OpenAI 引擎错误文案面向用户")
    func errorDescriptions() {
        #expect(VoiceEngineError.openAINotConfigured.errorDescription?.contains("尚未配置") == true)
        #expect(VoiceEngineError.openAIAuthFailed("HTTP 401").errorDescription?.contains("鉴权失败") == true)
        let service = VoiceEngineError.openAIServiceFailed(status: 429, reason: "限流").errorDescription ?? ""
        #expect(service.contains("429"))
        #expect(service.contains("限流"))
        #expect(VoiceEngineError.openAINetworkFailed("offline").errorDescription?.contains("连接失败") == true)
    }

    @Test("语音输入只需麦克风权限")
    func permissionForEngines() {
        let micOnly = PermissionsSnapshot(
            accessibility: .granted,
            screenRecording: .granted,
            microphone: .granted
        )
        #expect(micOnly.isReadyForVoice)

        let none = PermissionsSnapshot(
            accessibility: .granted,
            screenRecording: .granted,
            microphone: .denied
        )
        #expect(!none.isReadyForVoice)
    }

    @Test("引擎偏好序列化与展示标题")
    func enginePreference() {
        #expect(VoiceEnginePreference.allCases.count == 2)
        #expect(VoiceEnginePreference.defaultPreference == .xfyun)
        #expect(VoiceEnginePreference.xfyun.rawValue == "xfyun")
        #expect(VoiceEnginePreference.openAI.rawValue == "openAI")
        #expect(VoiceEnginePreference(rawValue: "openAI") == .openAI)
        #expect(VoiceEnginePreference(rawValue: "system") == nil)
        #expect(VoiceEnginePreference.openAI.title.contains("OpenAI"))
        #expect(VoiceEnginePreference.openAI.explanation.contains("整段"))
    }

    @Test("结束聆听后的等待时长可按引擎调整")
    func finalGraceAdjustable() {
        var state = VoiceInteractionState()
        state.setFinalGraceMs(20_000)
        #expect(state.tuning.finalGraceMs == 20_000)

        let effects = state.beginListening(nowMs: 0)
        #expect(effects.isEmpty)
        state.setFinalGraceMs(500)
        #expect(state.tuning.finalGraceMs == 20_000)
    }
}
