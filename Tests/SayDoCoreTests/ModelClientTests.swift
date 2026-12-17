import Foundation
import Testing
@testable import SayDoCore

private actor DelayRecorder {
    private(set) var delays: [TimeInterval] = []

    func record(_ delay: TimeInterval) {
        delays.append(delay)
    }

    func recorded() -> [TimeInterval] { delays }
}

@Suite("OpenAI 兼容客户端")
struct ModelClientTests {
    private let request = CompletionRequest(
        system: "system prompt",
        userText: "用户任务：打开访达",
        image: ImagePayload(jpegData: Data([0xFF, 0xD8, 0x01, 0x02]), pixelWidth: 100, pixelHeight: 50, detail: "high"),
        requiresJSONObject: true,
        maxOutputTokens: 512,
        temperature: 0
    )

    private func okBody(_ content: String, usage: Bool = true) -> String {
        var root: [String: Any] = [
            "choices": [
                [
                    "message": ["role": "assistant", "content": content],
                    "finish_reason": "stop",
                ],
            ],
        ]
        if usage {
            root["usage"] = ["prompt_tokens": 11, "completion_tokens": 22, "total_tokens": 33]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: root),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    private func makeClient(
        profile: ModelProfile? = nil,
        keyStore: any APIKeyStore = InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key-a"]),
        steps: [StubStep],
        delays: DelayRecorder? = nil
    ) -> OpenAICompatibleClient {
        let transport = StubHTTPTransport(steps: steps)
        return OpenAICompatibleClient(
            profile: profile ?? testDeepSeekProfile(),
            keyStore: keyStore,
            transport: transport,
            sleeper: { seconds in
                if let delays {
                    await delays.record(seconds)
                }
            }
        )
    }

    @Test("DeepSeek 请求体包含图像、JSON 约束与关闭思考字段")
    func buildsDeepSeekRequest() async throws {
        let stub = StubHTTPTransport(steps: [.response(status: 200, body: okBody("{\"version\":1,\"actions\":[{\"op\":\"done\"}],\"summary\":\"ok\"}"))])
        let client = OpenAICompatibleClient(
            profile: testDeepSeekProfile(),
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key-a"]),
            transport: stub,
            sleeper: { _ in }
        )

        let reply = try await client.complete(request)

        #expect(reply.content.contains("\"op\":\"done\""))
        #expect(reply.finishReason == "stop")
        #expect(reply.usage == TokenUsage(promptTokens: 11, completionTokens: 22, totalTokens: 33))

        let requests = stub.requests()
        #expect(requests.count == 1)
        let urlRequest = try #require(requests.first)
        #expect(urlRequest.url?.absoluteString == "https://api.deepseek.com/chat/completions")
        #expect(urlRequest.httpMethod == "POST")
        #expect(urlRequest.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-api-key-a")
        #expect(urlRequest.value(forHTTPHeaderField: "Content-Type") == "application/json")

        let body = try jsonObject(from: urlRequest.httpBody)
        #expect(body["model"] as? String == "deepseek-flash")
        #expect(body["max_tokens"] as? Int == 512)
        #expect(body["temperature"] as? Int == 0)
        #expect((body["response_format"] as? [String: Any])?["type"] as? String == "json_object")
        #expect((body["thinking"] as? [String: Any])?["type"] as? String == "disabled")

        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        #expect(messages[0]["role"] as? String == "system")
        #expect(messages[1]["role"] as? String == "user")
        let content = try #require(messages[1]["content"] as? [[String: Any]])
        #expect(content.first?["type"] as? String == "text")
        let imagePart = try #require(content.first { $0["type"] as? String == "image_url" })
        let imageURL = try #require(imagePart["image_url"] as? [String: Any])
        #expect((imageURL["url"] as? String)?.hasPrefix("data:image/jpeg;base64,") == true)
        #expect(imageURL["detail"] as? String == "high")

        // 密钥只在 Authorization 头里，不写入请求正文。
        let bodyText = String(data: urlRequest.httpBody ?? Data(), encoding: .utf8) ?? ""
        #expect(!bodyText.contains("fixture-api-key-a"))
    }

    @Test("Base URL 带 /v1 时拼接为 /v1/chat/completions；无图时用纯文本内容")
    func respectsBasePathAndTextOnlyRequest() async throws {
        var profile = testDeepSeekProfile()
        profile.baseURL = ModelProfile.builtInURL("https://api.deepseek.com/v1")
        let stub = StubHTTPTransport(steps: [.response(status: 200, body: okBody("{}"))])
        let client = OpenAICompatibleClient(
            profile: profile,
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: stub,
            sleeper: { _ in }
        )

        let textOnly = CompletionRequest(
            system: "s",
            userText: "hello",
            image: nil,
            requiresJSONObject: false,
            maxOutputTokens: 100,
            temperature: nil
        )
        _ = try await client.complete(textOnly)

        let urlRequest = try #require(stub.requests().first)
        #expect(urlRequest.url?.absoluteString == "https://api.deepseek.com/v1/chat/completions")
        let body = try jsonObject(from: urlRequest.httpBody)
        #expect(body["response_format"] == nil)
        #expect(body["temperature"] == nil)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages[1]["content"] as? String == "hello")
    }

    @Test("云端 HTTP 被拒绝，本地回环 HTTP 被允许")
    func enforcesTransportSecurity() async throws {
        var insecure = testDeepSeekProfile()
        insecure.baseURL = ModelProfile.builtInURL("http://api.deepseek.com")
        let insecureStub = StubHTTPTransport(steps: [.response(status: 200, body: okBody("{}"))])
        let insecureClient = OpenAICompatibleClient(
            profile: insecure,
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: insecureStub
        )
        await #expect(throws: ModelClientError.invalidBaseURL) {
            _ = try await insecureClient.complete(request)
        }
        #expect(insecureStub.requestCount() == 0)

        var local = testDeepSeekProfile()
        local.baseURL = ModelProfile.builtInURL("http://127.0.0.1:8080/v1")
        local.dataBoundary = .local
        local.thinkingParameter = .none
        let localStub = StubHTTPTransport(steps: [.response(status: 200, body: okBody("{}"))])
        let localClient = OpenAICompatibleClient(
            profile: local,
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: localStub
        )
        _ = try await localClient.complete(request)
        let localRequest = try #require(localStub.requests().first)
        #expect(localRequest.url?.absoluteString == "http://127.0.0.1:8080/v1/chat/completions")
        let localBody = try jsonObject(from: localRequest.httpBody)
        #expect(localBody["thinking"] == nil)
    }

    @Test("缺少 API Key 时不发请求")
    func missingKeyDoesNotSendRequest() async {
        let stub = StubHTTPTransport(steps: [.response(status: 200, body: okBody("{}"))])
        let client = OpenAICompatibleClient(
            profile: testDeepSeekProfile(),
            keyStore: InMemoryAPIKeyStore(),
            transport: stub
        )
        await #expect(throws: ModelClientError.missingAPIKey(account: "deepseek-flash")) {
            _ = try await client.complete(request)
        }
        #expect(stub.requestCount() == 0)
    }

    @Test("401 不重试，错误信息不包含密钥")
    func unauthorizedDoesNotRetry() async throws {
        let stub = StubHTTPTransport(steps: [
            .response(status: 401, body: "{\"error\":{\"message\":\"bad key\"}}"),
            .response(status: 200, body: okBody("{}")),
        ])
        let client = OpenAICompatibleClient(
            profile: testDeepSeekProfile(),
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key-b"]),
            transport: stub
        )
        do {
            _ = try await client.complete(request)
            Issue.record("应当抛出鉴权错误")
        } catch let error as ModelClientError {
            #expect(error == .unauthorized(status: 401))
            #expect(error.localizedDescription.contains("fixture-api-key-b") == false)
            #expect(error.localizedDescription.contains("bad key") == false)
        }
        #expect(stub.requestCount() == 1)
    }

    @Test("网关不认 thinking 字段时去掉它重试一次，并记住降级")
    func fallsBackWhenGatewayRejectsThinkingField() async throws {
        let stub = StubHTTPTransport(steps: [
            .response(status: 400, body: "{\"error\":{\"message\":\"Unrecognized request argument: thinking\"}}"),
            .response(status: 200, body: okBody("{}")),
            .response(status: 200, body: okBody("{}")),
        ])
        let client = OpenAICompatibleClient(
            profile: testDeepSeekProfile(),
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: stub,
            sleeper: { _ in }
        )

        _ = try await client.complete(request)
        #expect(stub.requestCount() == 2)
        let first = try jsonObject(from: stub.requests()[0].httpBody)
        let second = try jsonObject(from: stub.requests()[1].httpBody)
        #expect(first["thinking"] != nil)
        #expect(second["thinking"] == nil)
        #expect((second["response_format"] as? [String: Any])?["type"] as? String == "json_object")

        _ = try await client.complete(request)
        #expect(stub.requestCount() == 3)
        let third = try jsonObject(from: stub.requests()[2].httpBody)
        #expect(third["thinking"] == nil)
    }

    @Test("两次都因 thinking 返回 400 时停止重试")
    func thinkingFallbackOnlyOnce() async throws {
        let stub = StubHTTPTransport(steps: [
            .response(status: 400, body: "{\"error\":{\"message\":\"unknown field thinking\"}}"),
            .response(status: 400, body: "{\"error\":{\"message\":\"unknown field thinking\"}}"),
        ])
        let client = OpenAICompatibleClient(
            profile: testDeepSeekProfile(),
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: stub,
            sleeper: { _ in }
        )
        do {
            _ = try await client.complete(request)
            Issue.record("应当抛出请求被拒绝")
        } catch let error as ModelClientError {
            if case .invalidRequest(let status, let message) = error {
                #expect(status == 400)
                #expect(message.contains("thinking"))
            } else {
                Issue.record("错误类型不符：\(error)")
            }
        }
        #expect(stub.requestCount() == 2)
    }

    @Test("400 与 thinking 无关时不降级重试")
    func unrelatedBadRequestDoesNotRetry() async throws {
        let stub = StubHTTPTransport(steps: [
            .response(status: 400, body: "{\"error\":{\"message\":\"model not found\"}}"),
            .response(status: 200, body: okBody("{}")),
        ])
        let client = OpenAICompatibleClient(
            profile: testDeepSeekProfile(),
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: stub,
            sleeper: { _ in }
        )
        await #expect(throws: ModelClientError.invalidRequest(status: 400, message: "model not found")) {
            _ = try await client.complete(request)
        }
        #expect(stub.requestCount() == 1)
    }

    @Test("5xx 重试一次并按配置退避，仍失败则返回服务错误")
    func retriesServerErrors() async throws {
        let delays = DelayRecorder()
        var profile = testDeepSeekProfile(maxRetries: 1, retryBaseDelay: 0.25, retryJitter: 0)
        profile.thinkingParameter = .none
        let stub = StubHTTPTransport(steps: [
            .response(status: 500, body: "{\"error\":{\"message\":\"temporary\"}}"),
            .response(status: 200, body: okBody("{}")),
        ])
        let client = OpenAICompatibleClient(
            profile: profile,
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: stub,
            sleeper: { seconds in await delays.record(seconds) }
        )
        _ = try await client.complete(request)
        let recordedDelays = await delays.recorded()
        #expect(recordedDelays == [0.25])
        #expect(stub.requestCount() == 2)

        let failingStub = StubHTTPTransport(steps: [
            .response(status: 503, body: "unavailable"),
            .response(status: 502, body: "bad gateway"),
        ])
        let failingClient = OpenAICompatibleClient(
            profile: profile,
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: failingStub,
            sleeper: { _ in }
        )
        do {
            _ = try await failingClient.complete(request)
            Issue.record("应当抛出服务错误")
        } catch let error as ModelClientError {
            #expect(error == .server(status: 502, message: "bad gateway"))
        }
        #expect(failingStub.requestCount() == 2)
    }

    @Test("429：短等待可重试一次，长 Retry-After 直接交给用户")
    func handlesRateLimits() async throws {
        var profile = testDeepSeekProfile(maxRetries: 1, retryBaseDelay: 0.1, retryJitter: 0)
        profile.thinkingParameter = .none

        let shortStub = StubHTTPTransport(steps: [
            .response(status: 429, body: "slow down", headers: ["Retry-After": "0.5"]),
            .response(status: 200, body: okBody("{}")),
        ])
        let delays = DelayRecorder()
        let shortClient = OpenAICompatibleClient(
            profile: profile,
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: shortStub,
            sleeper: { seconds in await delays.record(seconds) }
        )
        _ = try await shortClient.complete(request)
        let shortDelays = await delays.recorded()
        #expect(shortStub.requestCount() == 2)
        #expect(shortDelays == [0.5])

        let longStub = StubHTTPTransport(steps: [
            .response(status: 429, body: "slow down", headers: ["Retry-After": "30"]),
            .response(status: 200, body: okBody("{}")),
        ])
        let longClient = OpenAICompatibleClient(
            profile: profile,
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: longStub,
            sleeper: { _ in }
        )
        await #expect(throws: ModelClientError.rateLimited(retryAfter: 30)) {
            _ = try await longClient.complete(request)
        }
        #expect(longStub.requestCount() == 1)
    }

    @Test("网络错误、超时与取消有稳定分类")
    func mapsTransportFailures() async throws {
        let timeoutClient = makeClient(steps: [.fail(.timedOut), .response(status: 200, body: okBody("{}"))])
        await #expect(throws: ModelClientError.timedOut) {
            _ = try await timeoutClient.complete(request)
        }

        let offlineClient = makeClient(steps: [.fail(.notConnectedToInternet)])
        do {
            _ = try await offlineClient.complete(request)
            Issue.record("应当抛出网络错误")
        } catch let error as ModelClientError {
            if case .network(let detail) = error {
                #expect(detail.contains("URLError"))
            } else {
                Issue.record("错误类型不符：\(error)")
            }
        }

        let cancelledClient = makeClient(steps: [.cancel])
        await #expect(throws: ModelClientError.cancelled) {
            _ = try await cancelledClient.complete(request)
        }

        // 重试等待期间被取消也映射为 cancelled。
        var profile = testDeepSeekProfile(maxRetries: 1, retryBaseDelay: 1, retryJitter: 0)
        profile.thinkingParameter = .none
        let cancelDuringSleep = OpenAICompatibleClient(
            profile: profile,
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: StubHTTPTransport(steps: [.response(status: 500, body: "boom")]),
            sleeper: { _ in throw CancellationError() }
        )
        await #expect(throws: ModelClientError.cancelled) {
            _ = try await cancelDuringSleep.complete(request)
        }
    }

    @Test("响应解析：内容数组、空内容、错误对象与缺失字段")
    func parsesAndRejectsReplies() async throws {
        let partsBody = "{\"choices\":[{\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"a\\\":\"},{\"type\":\"text\",\"text\":\"1}\"}]}}]}"
        let partsClient = makeClient(steps: [.response(status: 200, body: partsBody)])
        let partsReply = try await partsClient.complete(request)
        #expect(partsReply.content == "{\"a\":1}")
        #expect(partsReply.usage == nil)

        let emptyClient = makeClient(steps: [.response(status: 200, body: okBody("   "))])
        await #expect(throws: ModelClientError.emptyResponse) {
            _ = try await emptyClient.complete(request)
        }

        let errorBody = "{\"error\":{\"message\":\"quota exceeded\"}}"
        let errorClient = makeClient(steps: [.response(status: 200, body: errorBody)])
        do {
            _ = try await errorClient.complete(request)
            Issue.record("应当抛出响应错误")
        } catch let error as ModelClientError {
            if case .invalidResponse(let detail) = error {
                #expect(detail.contains("quota exceeded"))
            } else {
                Issue.record("错误类型不符：\(error)")
            }
        }

        let missingChoices = makeClient(steps: [.response(status: 200, body: "{\"id\":\"x\"}")])
        do {
            _ = try await missingChoices.complete(request)
            Issue.record("应当抛出解析错误")
        } catch let error as ModelClientError {
            if case .invalidResponse(let detail) = error {
                #expect(detail.contains("choices"))
            } else {
                Issue.record("错误类型不符：\(error)")
            }
        }

        let nonJSON = makeClient(steps: [.response(status: 200, body: "<html>oops</html>")])
        do {
            _ = try await nonJSON.complete(request)
            Issue.record("应当抛出解析错误")
        } catch let error as ModelClientError {
            if case .invalidResponse = error {
                // 预期
            } else {
                Issue.record("错误类型不符：\(error)")
            }
        }
    }

    @Test("服务错误摘要被截断，避免把大段正文带入界面")
    func truncatesErrorSnippet() async throws {
        var profile = testDeepSeekProfile(maxRetries: 0)
        profile.thinkingParameter = .none
        let longBody = String(repeating: "x", count: 500)
        let stub = StubHTTPTransport(steps: [.response(status: 500, body: longBody)])
        let client = OpenAICompatibleClient(
            profile: profile,
            keyStore: InMemoryAPIKeyStore(["deepseek-flash": "fixture-api-key"]),
            transport: stub,
            sleeper: { _ in }
        )
        do {
            _ = try await client.complete(request)
            Issue.record("应当抛出服务错误")
        } catch let error as ModelClientError {
            if case .server(let status, let message) = error {
                #expect(status == 500)
                #expect(message.count == 240)
            } else {
                Issue.record("错误类型不符：\(error)")
            }
        }
    }
}

@Suite("API Key 存储")
struct APIKeyStoreTests {
    @Test("环境变量回退按账户生成变量名")
    func environmentNames() {
        #expect(EnvironmentAPIKeyStore.environmentNames(for: "deepseek-flash") == [
            "DEEPSEEK_API_KEY", "SAYDO_API_KEY_DEEPSEEK_FLASH",
        ])
        #expect(EnvironmentAPIKeyStore.environmentNames(for: "saydo.profile.ABC") == [
            "SAYDO_API_KEY_SAYDO_PROFILE_ABC",
        ])
        #expect(EnvironmentAPIKeyStore.environmentNames(for: "xfyun.apiKey") == [
            "SAYDO_XFYUN_API_KEY", "XFYUN_API_KEY", "SAYDO_API_KEY_XFYUN_APIKEY",
        ])
        #expect(EnvironmentAPIKeyStore.environmentNames(for: "xfyun.apiSecret") == [
            "SAYDO_XFYUN_API_SECRET", "XFYUN_API_SECRET", "SAYDO_API_KEY_XFYUN_APISECRET",
        ])
        #expect(EnvironmentAPIKeyStore.environmentNames(for: "openai.voice.apiKey") == [
            "SAYDO_OPENAI_API_KEY", "OPENAI_API_KEY", "SAYDO_API_KEY_OPENAI_VOICE_APIKEY",
        ])
    }

    @Test("环境变量优先：设置后不读取钥匙串")
    func compositePrefersEnvironment() throws {
        let primary = InMemoryAPIKeyStore(["deepseek-flash": "chain-key"])
        let environment = EnvironmentAPIKeyStore(environment: ["DEEPSEEK_API_KEY": "env-key"])
        let store = CompositeAPIKeyStore(primary: primary, fallback: environment, preferFallback: true)
        #expect(try store.apiKey(for: "deepseek-flash") == "env-key")
        #expect(primary.readCount() == 0)
    }

    @Test("钥匙串读取失败时回退环境变量")
    func compositeFallsBackWhenKeychainFails() throws {
        struct FailingStore: APIKeyStore {
            func apiKey(for account: String) throws -> String? {
                throw APIKeyStoreError.keychain(status: -25308, operation: "读取")
            }
            func saveAPIKey(_ key: String, for account: String) throws {}
            func deleteAPIKey(for account: String) throws {}
        }
        let store = CompositeAPIKeyStore(
            primary: FailingStore(),
            fallback: EnvironmentAPIKeyStore(environment: ["DEEPSEEK_API_KEY": "env-key"])
        )
        #expect(try store.apiKey(for: "deepseek-flash") == "env-key")
    }

    @Test("工厂：环境变量存在时优先，SAYDO_USE_ENV_KEYS=1 时完全不访问钥匙串")
    func factoryPrefersEnvironmentAndSupportsEnvOnlyMode() throws {
        let primary = InMemoryAPIKeyStore(["deepseek-flash": "chain-key"])
        let envFirst = APIKeyStoreFactory.make(environment: ["DEEPSEEK_API_KEY": "env-key"], keychain: primary)
        #expect(try envFirst.apiKey(for: "deepseek-flash") == "env-key")
        #expect(primary.readCount() == 0)

        let chainOnly = APIKeyStoreFactory.make(environment: [:], keychain: primary)
        #expect(try chainOnly.apiKey(for: "deepseek-flash") == "chain-key")

        let envOnlyKeychain = InMemoryAPIKeyStore(["deepseek-flash": "chain-key"])
        let envOnly = APIKeyStoreFactory.make(
            environment: ["SAYDO_USE_ENV_KEYS": "1", "DEEPSEEK_API_KEY": "env-key"],
            keychain: envOnlyKeychain
        )
        #expect(try envOnly.apiKey(for: "deepseek-flash") == "env-key")
        #expect(envOnlyKeychain.readCount() == 0)
        #expect(throws: APIKeyStoreError.readOnly) {
            try envOnly.saveAPIKey("x", for: "deepseek-flash")
        }
        #expect(APIKeyStoreFactory.isEnvironmentOnly(["SAYDO_USE_ENV_KEYS": "TRUE"]))
        #expect(!APIKeyStoreFactory.isEnvironmentOnly(["SAYDO_USE_ENV_KEYS": "0"]))
    }

    @Test("组合存储：Keychain 优先，环境变量兜底，写入只进 Keychain")
    func compositeStoreBehavior() throws {
        let primary = InMemoryAPIKeyStore()
        let environment = EnvironmentAPIKeyStore(environment: ["DEEPSEEK_API_KEY": "  env-key  "])
        let store = CompositeAPIKeyStore(primary: primary, fallback: environment)

        #expect(try store.apiKey(for: "deepseek-flash") == "env-key")

        try store.saveAPIKey("  keychain-key \n", for: "deepseek-flash")
        #expect(try primary.apiKey(for: "deepseek-flash") == "keychain-key")
        #expect(try store.apiKey(for: "deepseek-flash") == "keychain-key")

        try store.deleteAPIKey(for: "deepseek-flash")
        #expect(try store.apiKey(for: "deepseek-flash") == "env-key")
    }

    @Test("环境变量存储只读，空 Key 不允许保存")
    func readOnlyEnvironmentStore() {
        let environment = EnvironmentAPIKeyStore(environment: [:])
        #expect(throws: APIKeyStoreError.readOnly) {
            try environment.saveAPIKey("x", for: "deepseek-flash")
        }
        let primary = InMemoryAPIKeyStore()
        #expect(throws: APIKeyStoreError.emptyKey) {
            try primary.saveAPIKey("   \n", for: "deepseek-flash")
        }
    }
}
