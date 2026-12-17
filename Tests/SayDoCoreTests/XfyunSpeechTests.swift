import Foundation
import Testing
@testable import SayDoCore

@Suite("XfyunSpeech")
struct XfyunSpeechTests {
    // MARK: - 鉴权

    @Test("UTC RFC1123 日期格式")
    func rfc1123Date() {
        let date = Date(timeIntervalSince1970: 1_562_744_143)
        #expect(XfyunAuth.rfc1123Date(date) == "Wed, 10 Jul 2019 07:35:43 GMT")
    }

    @Test("HMAC-SHA256 签名与参考向量一致")
    func signatureMatchesReference() {
        let signature = XfyunAuth.signature(
            host: "iat-api.xfyun.cn",
            path: "/v2/iat",
            date: "Wed, 10 Jul 2019 07:35:43 GMT",
            apiSecret: "test-api-secret"
        )
        #expect(signature == "05GDvgTCnsBLyG2purDzLfjjqGsadCRcLHhNuGjGaHs=")
    }

    @Test("authorization 字符串与参考向量一致")
    func authorizationMatchesReference() {
        let origin = XfyunAuth.authorization(
            apiKey: "test-api-key",
            signature: "05GDvgTCnsBLyG2purDzLfjjqGsadCRcLHhNuGjGaHs="
        )
        let base64 = Data(origin.utf8).base64EncodedString()
        #expect(base64 == "YXBpX2tleT0idGVzdC1hcGkta2V5IiwgYWxnb3JpdGhtPSJobWFjLXNoYTI1NiIsIGhlYWRlcnM9Imhvc3QgZGF0ZSByZXF1ZXN0LWxpbmUiLCBzaWduYXR1cmU9IjA1R0R2Z1RDbnNCTHlHMnB1ckR6TGZqanFHc2FkQ1JjTEhoTnVHakdhSHM9Ig==")
    }

    @Test("生成带鉴权参数的 wss 地址")
    func signedURL() throws {
        let config = XfyunConfig(appID: "app-id", apiKey: "test-api-key", apiSecret: "test-api-secret")
        let date = Date(timeIntervalSince1970: 1_562_744_143)
        let url = try #require(XfyunAuth.signedURL(config: config, date: date))
        #expect(url.scheme == "wss")
        #expect(url.host == "iat-api.xfyun.cn")
        #expect(url.path == "/v2/iat")

        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = components.queryItems ?? []
        let values = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        #expect(values["host"] == "iat-api.xfyun.cn")
        #expect(values["date"] == "Wed, 10 Jul 2019 07:35:43 GMT")
        let auth = try #require(values["authorization"])
        let decoded = try #require(Data(base64Encoded: auth))
        let authText = try #require(String(data: decoded, encoding: .utf8))
        #expect(authText.hasPrefix("api_key=\"test-api-key\""))
        #expect(authText.contains("signature=\"05GDvgTCnsBLyG2purDzLfjjqGsadCRcLHhNuGjGaHs=\""))
        // 查询串里 base64 的 `=` 必须被百分号编码，避免被截断。
        #expect(components.percentEncodedQuery?.contains("%3D") == true)
    }

    @Test("缺少 APIKey 或 APISecret 时不生成地址")
    func signedURLRequiresCredentials() {
        #expect(XfyunAuth.signedURL(config: XfyunConfig(appID: "a", apiKey: "", apiSecret: "s")) == nil)
        #expect(XfyunAuth.signedURL(config: XfyunConfig(appID: "a", apiKey: "k", apiSecret: "")) == nil)
    }

    // MARK: - 语言与请求帧

    @Test("语音语言映射到讯飞参数")
    func optionsForLocale() {
        let zh = XfyunRequestOptions.forLocale(Locale(identifier: "zh-CN"))
        #expect(zh.language == "zh_cn")
        #expect(zh.accent == "mandarin")
        #expect(zh.dynamicCorrection)

        let en = XfyunRequestOptions.forLocale(Locale(identifier: "en-US"))
        #expect(en.language == "en_us")
        #expect(en.accent == nil)
        #expect(!en.dynamicCorrection)
    }

    @Test("首帧包含 common / business / data")
    func firstFrame() throws {
        let options = XfyunRequestOptions(language: "zh_cn", accent: "mandarin", dynamicCorrection: true)
        let text = try #require(XfyunFrame.first(appID: "app123", options: options, audioBase64: "AAAA"))
        let object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let common = try #require(object["common"] as? [String: Any])
        #expect(common["app_id"] as? String == "app123")
        let business = try #require(object["business"] as? [String: Any])
        #expect(business["language"] as? String == "zh_cn")
        #expect(business["accent"] as? String == "mandarin")
        #expect(business["domain"] as? String == "iat")
        #expect(business["dwa"] as? String == "wpgs")
        #expect(business["ptt"] as? Int == 1)
        #expect(business["eos"] as? Int == 10000)
        let data = try #require(object["data"] as? [String: Any])
        #expect(data["status"] as? Int == 0)
        #expect(data["format"] as? String == "audio/L16;rate=16000")
        #expect(data["encoding"] as? String == "raw")
        #expect(data["audio"] as? String == "AAAA")
    }

    @Test("英文首帧不带 accent / dwa")
    func firstFrameEnglish() throws {
        let options = XfyunRequestOptions(language: "en_us", accent: nil, dynamicCorrection: false)
        let text = try #require(XfyunFrame.first(appID: "app123", options: options, audioBase64: "AAAA"))
        let object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let business = try #require(object["business"] as? [String: Any])
        #expect(business["language"] as? String == "en_us")
        #expect(business["accent"] == nil)
        #expect(business["dwa"] == nil)
    }

    @Test("中间帧与结束帧格式")
    func continuationAndLastFrames() throws {
        let middle = try #require(JSONSerialization.jsonObject(with: Data(XfyunFrame.continuation(audioBase64: "BBBB").utf8)) as? [String: Any])
        let middleData = try #require(middle["data"] as? [String: Any])
        #expect(middleData["status"] as? Int == 1)
        #expect(middleData["audio"] as? String == "BBBB")
        #expect(middle["common"] == nil)

        let last = try #require(JSONSerialization.jsonObject(with: Data(XfyunFrame.last.utf8)) as? [String: Any])
        let lastData = try #require(last["data"] as? [String: Any])
        #expect(lastData["status"] as? Int == 2)
    }

    // MARK: - 分帧

    @Test("按 1280 字节切帧并保留余量")
    func chunker() {
        var chunker = XfyunAudioChunker()
        var chunks = chunker.feed(Data(repeating: 1, count: 1300))
        #expect(chunks.count == 1)
        #expect(chunks[0].count == 1280)
        #expect(chunker.pending.count == 20)
        let remainder = chunker.flush()
        #expect(remainder?.count == 20)
        #expect(chunker.pending.isEmpty)

        chunks = chunker.feed(Data(repeating: 2, count: XfyunAudioChunker.chunkSize * 2))
        #expect(chunks.count == 2)
        #expect(chunker.flush() == nil)
    }

    @Test("余量按 16bit 对齐丢弃奇数尾字节")
    func chunkerOddTail() {
        var chunker = XfyunAudioChunker()
        #expect(chunker.feed(Data(repeating: 3, count: 3)).isEmpty)
        #expect(chunker.flush()?.count == 2)
        #expect(chunker.flush() == nil)
    }

    // MARK: - 结果拼装

    private func decode(_ json: String) throws -> XfyunResponse {
        try JSONDecoder().decode(XfyunResponse.self, from: Data(json.utf8))
    }

    @Test("动态修正：apd 追加、rpl 按 rg 替换")
    func assemblerDynamicCorrection() throws {
        var assembler = XfyunResultAssembler()

        let r1 = try decode("""
        {"code":0,"data":{"status":1,"result":{"sn":1,"ls":false,"ws":[{"cw":[{"w":"今天"}]},{"cw":[{"w":"，"}]}]}}}
        """)
        var update = assembler.apply(r1)
        #expect(update.text == "今天，")
        #expect(!update.isFinal)

        let r2 = try decode("""
        {"code":0,"data":{"status":1,"result":{"sn":2,"pgs":"apd","rg":[1,1],"ws":[{"cw":[{"w":"天汽"}]}]}}}
        """)
        update = assembler.apply(r2)
        #expect(update.text == "今天，天汽")
        #expect(!update.isFinal)

        let r3 = try decode("""
        {"code":0,"data":{"status":1,"result":{"sn":3,"pgs":"rpl","rg":[2,2],"ws":[{"cw":[{"w":"天气"}]}]}}}
        """)
        update = assembler.apply(r3)
        #expect(update.text == "今天，天气")
        #expect(!update.isFinal)

        let r4 = try decode("""
        {"code":0,"data":{"status":2}}
        """)
        update = assembler.apply(r4)
        #expect(update.text == "今天，天气")
        #expect(update.isFinal)
    }

    @Test("ls 为 true 也视为最终结果")
    func assemblerLastSentenceFlag() throws {
        var assembler = XfyunResultAssembler()
        let r1 = try decode("""
        {"code":0,"data":{"status":1,"result":{"sn":1,"ls":false,"ws":[{"cw":[{"w":"打开"}]}]}}}
        """)
        #expect(!assembler.apply(r1).isFinal)
        let r2 = try decode("""
        {"code":0,"data":{"status":1,"result":{"sn":2,"ls":true,"pgs":"apd","rg":[1,1],"ws":[{"cw":[{"w":"微信"}]}]}}}
        """)
        let update = assembler.apply(r2)
        #expect(update.text == "打开微信")
        #expect(update.isFinal)
    }

    @Test("同一 sn 的结果会覆盖旧文本")
    func assemblerSameSN() throws {
        var assembler = XfyunResultAssembler()
        _ = assembler.apply(try decode("""
        {"code":0,"data":{"status":1,"result":{"sn":1,"ws":[{"cw":[{"w":"打开"}]}]}}}
        """))
        let update = assembler.apply(try decode("""
        {"code":0,"data":{"status":1,"result":{"sn":1,"ws":[{"cw":[{"w":"打开微信"}]}]}}}
        """))
        #expect(update.text == "打开微信")
    }

    // MARK: - 错误映射

    @Test("常见业务错误码给出中文原因")
    func errorMapper() {
        #expect(XfyunErrorMapper.reason(code: 10005, message: nil).contains("AppID"))
        #expect(XfyunErrorMapper.reason(code: 11203, message: nil).contains("过期"))
        #expect(XfyunErrorMapper.reason(code: 11200, message: nil).contains("授权"))
        #expect(XfyunErrorMapper.reason(code: 10163, message: nil).contains("参数"))
        #expect(XfyunErrorMapper.reason(code: 99999, message: "未知错误") == "未知错误")
        #expect(!XfyunErrorMapper.reason(code: 99999, message: nil).isEmpty)
    }

    @Test("讯飞错误文案面向用户且包含关键提示")
    func engineErrorDescriptions() {
        let notConfigured = VoiceEngineError.xfyunNotConfigured.errorDescription ?? ""
        #expect(notConfigured.contains("尚未配置"))
        #expect(notConfigured.contains("AppID"))
        let auth = VoiceEngineError.xfyunAuthFailed("签名不匹配").errorDescription ?? ""
        #expect(auth.contains("鉴权失败"))
        let service = VoiceEngineError.xfyunServiceFailed(code: 10005, reason: "未开通").errorDescription ?? ""
        #expect(service.contains("10005"))
        #expect(service.contains("未开通"))
        let network = VoiceEngineError.xfyunNetworkFailed("offline").errorDescription ?? ""
        #expect(network.contains("连接失败"))
    }

    // MARK: - 配置

    @Test("讯飞配置完整性检查")
    func configCompleteness() {
        let empty = XfyunConfig()
        #expect(!empty.isComplete)
        #expect(empty.missingFieldTitles == ["AppID", "APIKey", "APISecret"])

        let partial = XfyunConfig(appID: " app ", apiKey: " ", apiSecret: "secret").trimmed
        #expect(!partial.isComplete)
        #expect(partial.missingFieldTitles == ["APIKey"])

        let complete = XfyunConfig(appID: " app ", apiKey: " key ", apiSecret: " secret ").trimmed
        #expect(complete.isComplete)
        #expect(complete.appID == "app")
        #expect(complete.apiKey == "key")
        #expect(complete.apiSecret == "secret")
    }

    @Test("配置存储读写与清除")
    func configStoreRoundtrip() throws {
        let store = InMemoryAPIKeyStore()
        let suiteName = "saydo.xfyun.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let configStore = KeychainXfyunConfigStore(keyStore: store, defaults: defaults)

        let initial = try configStore.load()
        #expect(initial == XfyunConfig())

        let config = XfyunConfig(appID: "app-1", apiKey: "key-1", apiSecret: "secret-1")
        try configStore.save(config)
        #expect(try configStore.load() == config)

        try configStore.clear()
        #expect(try configStore.load() == XfyunConfig())
    }

    @Test("环境变量可提供讯飞配置且不读取钥匙串")
    func configStoreReadsEnvironment() throws {
        let store = InMemoryAPIKeyStore()
        let suiteName = "saydo.xfyun.env.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let environment = [
            "XFYUN_APP_ID": "env-app",
            "XFYUN_API_KEY": "env-key",
            "XFYUN_API_SECRET": "env-secret",
        ]
        let configStore = KeychainXfyunConfigStore(keyStore: store, defaults: defaults, environment: environment)
        #expect(try configStore.load() == XfyunConfig(appID: "env-app", apiKey: "env-key", apiSecret: "env-secret"))
        #expect(store.readCount() == 0)
    }

    @Test("不完整的配置拒绝写入")
    func configStoreRejectsIncomplete() {
        let store = InMemoryAPIKeyStore()
        let suiteName = "saydo.xfyun.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let configStore = KeychainXfyunConfigStore(keyStore: store, defaults: defaults)
        #expect(throws: APIKeyStoreError.self) {
            try configStore.save(XfyunConfig(appID: "app", apiKey: "", apiSecret: "secret"))
        }
    }
}
