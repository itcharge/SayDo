import CoreFoundation
import Foundation

public struct HTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]

    public init(statusCode: Int, headers: [String: String] = [:]) {
        self.statusCode = statusCode
        self.headers = headers.reduce(into: [String: String]()) { result, pair in
            result[pair.key.lowercased()] = pair.value
        }
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPResponse)
}

/// 流式响应句柄：状态码/响应头先回来，正文按数据块异步到达。
public struct HTTPStreamResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let chunks: AsyncThrowingStream<Data, Error>

    public init(
        statusCode: Int,
        headers: [String: String] = [:],
        chunks: AsyncThrowingStream<Data, Error>
    ) {
        self.statusCode = statusCode
        self.headers = headers.reduce(into: [String: String]()) { result, pair in
            result[pair.key.lowercased()] = pair.value
        }
        self.chunks = chunks
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

/// 可选的流式传输能力；未实现它的传输回退到一次性 `send`（由 `OpenAICompatibleClient` 自动退化为非流式）。
public protocol HTTPStreamingTransport: HTTPTransport {
    func openStream(_ request: URLRequest) async throws -> HTTPStreamResponse
}

/// 默认网络传输：不使用 Cookie、不落缓存，只按请求超时；不配置 ATS 例外。
public final class URLSessionHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession

    public init(timeout: TimeInterval) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 5
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let keyString = key as? String, let valueString = value as? String {
                headers[keyString] = valueString
            }
        }
        return (data, HTTPResponse(statusCode: http.statusCode, headers: headers))
    }
}

extension URLSessionHTTPTransport: HTTPStreamingTransport {
    public func openStream(_ request: URLRequest) async throws -> HTTPStreamResponse {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let keyString = key as? String, let valueString = value as? String {
                headers[keyString] = valueString
            }
        }
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                do {
                    var buffer = Data()
                    buffer.reserveCapacity(4096)
                    for try await byte in bytes {
                        buffer.append(byte)
                        if buffer.count >= 4096 {
                            continuation.yield(buffer)
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !buffer.isEmpty {
                        continuation.yield(buffer)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
        return HTTPStreamResponse(statusCode: http.statusCode, headers: headers, chunks: chunks)
    }
}

/// OpenAI 兼容 Chat Completions 适配器。DeepSeek-Flash 使用此实现，换模型只换配置或适配器。
public actor OpenAICompatibleClient: ModelClient {
    private let profile: ModelProfile
    private let keyStore: any APIKeyStore
    private let transport: any HTTPTransport
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    /// 某些中转网关不认识 DeepSeek 的 thinking 字段，成功降级后本实例记住它。
    private var thinkingFallbackDisabled = false
    /// 某些网关/模型不支持严格 `json_schema` 输出，降级为 `json_object` 后本实例记住它。
    private var jsonSchemaFallbackDisabled = false

    public init(
        profile: ModelProfile,
        keyStore: any APIKeyStore,
        transport: (any HTTPTransport)? = nil,
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            guard seconds > 0 else { return }
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) {
        self.profile = profile
        self.keyStore = keyStore
        self.transport = transport ?? URLSessionHTTPTransport(timeout: profile.limits.timeout)
        self.sleeper = sleeper
    }

    public func complete(_ request: CompletionRequest) async throws -> CompletionReply {
        try Self.throwIfCancelled()

        guard let rawKey = try keyStore.apiKey(for: profile.keychainAccount)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawKey.isEmpty else {
            throw ModelClientError.missingAPIKey(account: profile.keychainAccount)
        }

        let endpoint = try endpointURL()
        var retriesUsed = 0
        var didRetryWithoutThinking = false
        var didRetryWithoutSchema = false
        DiagnosticLog.info(
            "model",
            "request endpoint=\(endpoint.absoluteString) model=\(profile.modelID) image=\(request.image != nil) imageBytes=\(request.image?.jpegData.count ?? 0) maxTokens=\(request.maxOutputTokens) json=\(request.requiresJSONObject && (profile.capabilities.jsonObjectMode || usesJSONSchema(request))) schema=\(usesJSONSchema(request)) thinking=\(profile.thinkingParameter == .deepSeekDisabledV1 && profile.reasoning == .off && !thinkingFallbackDisabled)"
        )

        while true {
            try Self.throwIfCancelled()

            let includeThinking = profile.thinkingParameter == .deepSeekDisabledV1
                && profile.reasoning == .off
                && !thinkingFallbackDisabled
            let body = try makeBody(request, includeThinking: includeThinking)

            var urlRequest = URLRequest(
                url: endpoint,
                cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                timeoutInterval: profile.limits.timeout
            )
            urlRequest.httpMethod = "POST"
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
            urlRequest.setValue("Bearer \(rawKey)", forHTTPHeaderField: "Authorization")
            urlRequest.httpBody = body

            let data: Data
            let response: HTTPResponse
            do {
                (data, response) = try await transport.send(urlRequest)
            } catch is CancellationError {
                DiagnosticLog.warn("model", "请求已取消")
                throw ModelClientError.cancelled
            } catch let error as URLError {
                let mapped = Self.mapURLError(error)
                DiagnosticLog.error("model", "网络错误 code=\(error.code.rawValue)：\(mapped.localizedDescription)")
                throw mapped
            } catch {
                if Task.isCancelled {
                    throw ModelClientError.cancelled
                }
                DiagnosticLog.error("model", "传输层错误：\(type(of: error))")
                throw ModelClientError.network("传输层错误（\(type(of: error))）")
            }

            try Self.throwIfCancelled()
            let snippet = Self.sanitizeSnippet(data)
            DiagnosticLog.info(
                "model",
                "response status=\(response.statusCode) bytes=\(data.count) retriesUsed=\(retriesUsed) thinking=\(includeThinking) message=\"\(Self.sanitizeSnippet(data, limit: 160))\""
            )

            switch response.statusCode {
            case 200..<300:
                return try Self.parseReply(data)

            case 400 where usesJSONSchema(request) && !didRetryWithoutSchema && Self.mentionsSchemaField(snippet):
                // 网关/模型不支持严格 json_schema：降级为 json_object（若支持）重试一次。
                DiagnosticLog.warn("model", "网关不支持 response_format: json_schema，降级后重试一次")
                jsonSchemaFallbackDisabled = true
                didRetryWithoutSchema = true
                continue

            case 400 where includeThinking && !didRetryWithoutThinking && Self.mentionsThinkingField(snippet):
                // 仅对该客户端实例降级一次：去掉 thinking 字段重试，不放弃 JSON 输出约束。
                DiagnosticLog.warn("model", "网关不识别 thinking 字段，去掉该字段重试一次")
                thinkingFallbackDisabled = true
                didRetryWithoutThinking = true
                continue

            case 401, 403:
                DiagnosticLog.error("model", "鉴权失败 status=\(response.statusCode)")
                throw ModelClientError.unauthorized(status: response.statusCode)

            case 429:
                let retryAfter = Self.retryAfterSeconds(response.header("retry-after"))
                guard retriesUsed < profile.limits.maxRetries,
                      let delay = retryDelay(retryIndex: retriesUsed, retryAfter: retryAfter) else {
                    DiagnosticLog.warn("model", "限流 429，不再重试 retryAfter=\(retryAfter.map { String($0) } ?? "nil")")
                    throw ModelClientError.rateLimited(retryAfter: retryAfter)
                }
                DiagnosticLog.warn("model", "限流 429，\(delay)s 后重试 retryUsed=\(retriesUsed)/\(profile.limits.maxRetries)")
                retriesUsed += 1
                try await pause(delay)
                continue

            case 500...599:
                guard retriesUsed < profile.limits.maxRetries,
                      let delay = retryDelay(retryIndex: retriesUsed, retryAfter: nil) else {
                    DiagnosticLog.warn("model", "服务错误 \(response.statusCode)，不再重试")
                    throw ModelClientError.server(status: response.statusCode, message: snippet)
                }
                DiagnosticLog.warn("model", "服务错误 \(response.statusCode)，\(delay)s 后重试 retryUsed=\(retriesUsed)/\(profile.limits.maxRetries)")
                retriesUsed += 1
                try await pause(delay)
                continue

            default:
                throw ModelClientError.invalidRequest(status: response.statusCode, message: snippet)
            }
        }
    }

    /// 流式补全：请求体带 `stream: true`，按 SSE 增量回调正文；传输不支持流式时自动回退一次性 `complete`。
    public func completeStreaming(
        _ request: CompletionRequest,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> CompletionReply {
        guard let streamingTransport = transport as? any HTTPStreamingTransport else {
            let reply = try await complete(request)
            await onDelta(reply.content)
            return reply
        }
        try Self.throwIfCancelled()

        guard let rawKey = try keyStore.apiKey(for: profile.keychainAccount)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawKey.isEmpty else {
            throw ModelClientError.missingAPIKey(account: profile.keychainAccount)
        }

        let endpoint = try endpointURL()
        let includeThinking = profile.thinkingParameter == .deepSeekDisabledV1
            && profile.reasoning == .off
            && !thinkingFallbackDisabled
        let body = try makeStreamingBody(request, includeThinking: includeThinking)
        var urlRequest = URLRequest(
            url: endpoint,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: profile.limits.timeout
        )
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.setValue("Bearer \(rawKey)", forHTTPHeaderField: "Authorization")
        urlRequest.httpBody = body

        DiagnosticLog.info(
            "model",
            "stream request endpoint=\(endpoint.absoluteString) model=\(profile.modelID) image=\(request.image != nil) maxTokens=\(request.maxOutputTokens) json=\(request.requiresJSONObject && (profile.capabilities.jsonObjectMode || usesJSONSchema(request))) schema=\(usesJSONSchema(request)) thinking=\(includeThinking)"
        )

        let streamResponse: HTTPStreamResponse
        do {
            streamResponse = try await streamingTransport.openStream(urlRequest)
        } catch is CancellationError {
            throw ModelClientError.cancelled
        } catch let error as URLError {
            let mapped = Self.mapURLError(error)
            DiagnosticLog.error("model", "stream 网络错误 code=\(error.code.rawValue)：\(mapped.localizedDescription)")
            throw mapped
        } catch {
            if Task.isCancelled { throw ModelClientError.cancelled }
            DiagnosticLog.error("model", "stream 传输层错误：\(type(of: error))")
            throw ModelClientError.network("传输层错误（\(type(of: error))）")
        }

        try Self.throwIfCancelled()
        let statusCode = streamResponse.statusCode
        guard (200..<300).contains(statusCode) else {
            // 非 2xx 交回非流式路径，复用它已有的鉴权/限流/思考字段降级与重试逻辑。
            DiagnosticLog.warn("model", "stream status=\(statusCode)，回退非流式请求")
            let reply = try await complete(request)
            await onDelta(reply.content)
            return reply
        }

        var state = SSEStreamState()
        var buffer = Data()
        var rawBody = Data()

        do {
            for try await chunk in streamResponse.chunks {
                try Self.throwIfCancelled()
                buffer.append(chunk)
                rawBody.append(chunk)
                while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<newlineIndex)
                    buffer.removeSubrange(buffer.startIndex...newlineIndex)
                    if let delta = try Self.consumeSSELine(lineData, state: &state) {
                        await onDelta(delta)
                    }
                }
            }
            if !buffer.isEmpty, let delta = try Self.consumeSSELine(buffer, state: &state) {
                await onDelta(delta)
            }
        } catch is CancellationError {
            throw ModelClientError.cancelled
        } catch let error as ModelClientError {
            throw error
        } catch let error as URLError {
            throw Self.mapURLError(error)
        } catch {
            if Task.isCancelled { throw ModelClientError.cancelled }
            throw ModelClientError.network("流式读取失败（\(type(of: error))）")
        }

        try Self.throwIfCancelled()

        if !state.sawSSE {
            // 网关忽略 stream，直接返回普通 JSON 响应。
            let reply = try Self.parseReply(rawBody)
            await onDelta(reply.content)
            return reply
        }

        guard !state.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ModelClientError.emptyResponse
        }
        DiagnosticLog.info(
            "model",
            "stream done chars=\(state.content.count) usage=\(state.usage?.totalTokens ?? 0) finish=\(state.finishReason ?? "nil")"
        )
        return CompletionReply(content: state.content, usage: state.usage, finishReason: state.finishReason)
    }

    /// 解析一行 SSE `data:` 负载并更新累积状态；返回本次新增正文片段（没有新文本时为 nil）。
    private static func consumeSSELine(_ lineData: Data, state: inout SSEStreamState) throws -> String? {
        guard let line = String(data: lineData, encoding: .utf8) else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return nil }
        state.sawSSE = true
        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload.isEmpty || payload == "[DONE]" { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
            // 单行内容异常时忽略；最终以拼接后的完整文本由计划解码器严格校验。
            return nil
        }
        if let errorObject = object["error"] as? [String: Any] {
            let message = sanitizeSnippet(errorObject["message"] as? String ?? "")
            throw ModelClientError.invalidResponse(message.isEmpty ? "流式响应返回 error 字段" : message)
        }
        if let chunkUsage = parseUsage(object["usage"]) {
            state.usage = chunkUsage
        }
        guard let choices = object["choices"] as? [Any],
              let first = choices.first as? [String: Any] else {
            return nil
        }
        if let reason = first["finish_reason"] as? String {
            state.finishReason = reason
        }
        guard let deltaObject = first["delta"] as? [String: Any],
              let delta = extractDeltaContent(deltaObject["content"]),
              !delta.isEmpty else {
            return nil
        }
        state.content += delta
        return delta
    }

    // MARK: - Endpoint

    private func endpointURL() throws -> URL {
        guard var components = URLComponents(url: profile.baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil else {
            throw ModelClientError.invalidBaseURL
        }

        switch scheme {
        case "https":
            break
        case "http":
            let isLoopback = host == "localhost" || host == "127.0.0.1" || host == "::1"
            guard profile.dataBoundary == .local, isLoopback else {
                throw ModelClientError.invalidBaseURL
            }
        default:
            throw ModelClientError.invalidBaseURL
        }

        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fullPath: String
        if basePath.isEmpty {
            fullPath = "/chat/completions"
        } else if basePath.hasSuffix("chat/completions") {
            fullPath = "/" + basePath
        } else {
            fullPath = "/" + basePath + "/chat/completions"
        }

        components.scheme = scheme
        components.host = host
        components.path = fullPath
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw ModelClientError.invalidBaseURL
        }
        return url
    }

    // MARK: - Request body

    private func makeBody(_ request: CompletionRequest, includeThinking: Bool) throws -> Data {
        let userContent: Any
        if let image = request.image {
            let imageObject: [String: Any] = [
                "url": "data:image/jpeg;base64,\(image.jpegData.base64EncodedString())",
                "detail": image.detail,
            ]
            userContent = [
                ["type": "text", "text": request.userText],
                ["type": "image_url", "image_url": imageObject],
            ] as [[String: Any]]
        } else {
            userContent = request.userText
        }

        let messages: [[String: Any]] = [
            ["role": "system", "content": request.system],
            ["role": "user", "content": userContent],
        ]

        var body: [String: Any] = [
            "model": profile.modelID,
            "messages": messages,
            "max_tokens": request.maxOutputTokens,
        ]
        if let temperature = request.temperature {
            body["temperature"] = temperature
        }
        if request.requiresJSONObject {
            if usesJSONSchema(request),
               let rawSchema = request.responseJSONSchema,
               let schemaData = rawSchema.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: schemaData),
               let schemaObject = parsed as? [String: Any] {
                body["response_format"] = [
                    "type": "json_schema",
                    "json_schema": [
                        "name": request.responseSchemaName,
                        "strict": true,
                        "schema": schemaObject,
                    ] as [String: Any],
                ]
            } else if profile.capabilities.jsonObjectMode {
                body["response_format"] = ["type": "json_object"]
            }
        }
        if includeThinking {
            body["thinking"] = ["type": "disabled"]
        }

        return try JSONSerialization.data(
            withJSONObject: body,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }

    private func makeStreamingBody(_ request: CompletionRequest, includeThinking: Bool) throws -> Data {
        let base = try makeBody(request, includeThinking: includeThinking)
        guard var object = try JSONSerialization.jsonObject(with: base) as? [String: Any] else {
            throw ModelClientError.invalidRequest(status: 0, message: "无法构造流式请求体")
        }
        object["stream"] = true
        return try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }

    // MARK: - Retry helpers

    private func retryDelay(retryIndex: Int, retryAfter: Double?) -> TimeInterval? {
        if let retryAfter, retryAfter > 3.0 {
            // 长等待不阻塞任务，直接把限流信息交给用户。
            return nil
        }
        let exponential = profile.limits.retryBaseDelay * pow(2.0, Double(retryIndex))
        let jitterRange = profile.limits.retryJitter
        let jitter = jitterRange > 0 ? Double.random(in: 0...jitterRange) : 0
        return max(exponential + jitter, retryAfter ?? 0)
    }

    private func pause(_ seconds: TimeInterval) async throws {
        do {
            try await sleeper(seconds)
        } catch is CancellationError {
            throw ModelClientError.cancelled
        } catch let error as URLError where error.code == .cancelled {
            throw ModelClientError.cancelled
        } catch {
            if Task.isCancelled {
                throw ModelClientError.cancelled
            }
            throw ModelClientError.network("重试等待失败")
        }
        try Self.throwIfCancelled()
    }

    // MARK: - Response parsing

    private static func parseReply(_ data: Data) throws -> CompletionReply {
        guard let parsed = try? JSONSerialization.jsonObject(with: data),
              let root = parsed as? [String: Any] else {
            throw ModelClientError.invalidResponse("响应不是 JSON 对象")
        }

        if let errorObject = root["error"] as? [String: Any] {
            let message = sanitizeSnippet(errorObject["message"] as? String ?? "")
            throw ModelClientError.invalidResponse(message.isEmpty ? "服务返回 error 字段" : message)
        }

        guard let choices = root["choices"] as? [Any],
              let first = choices.first as? [String: Any],
              let message = first["message"] as? [String: Any] else {
            throw ModelClientError.invalidResponse("缺少 choices[0].message")
        }

        let content = try extractContent(message["content"])
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ModelClientError.emptyResponse
        }

        let usage = parseUsage(root["usage"])
        let finishReason = first["finish_reason"] as? String
        return CompletionReply(content: content, usage: usage, finishReason: finishReason)
    }

    private static func extractDeltaContent(_ value: Any?) -> String? {
        if value == nil || value is NSNull {
            return nil
        }
        if let string = value as? String {
            return string
        }
        if let parts = value as? [Any] {
            var collected = ""
            for part in parts {
                guard let dictionary = part as? [String: Any] else { continue }
                if let text = dictionary["text"] as? String {
                    collected += text
                }
            }
            return collected
        }
        return nil
    }

    private static func extractContent(_ value: Any?) throws -> String {
        if let string = value as? String {
            return string
        }
        if let parts = value as? [Any] {
            var collected = ""
            var sawTextPart = false
            for part in parts {
                guard let dictionary = part as? [String: Any] else { continue }
                if let text = dictionary["text"] as? String {
                    collected += text
                    sawTextPart = true
                }
            }
            if sawTextPart {
                return collected
            }
        }
        throw ModelClientError.invalidResponse("message.content 缺失或类型不支持")
    }

    private static func parseUsage(_ value: Any?) -> TokenUsage? {
        guard let dictionary = value as? [String: Any] else { return nil }
        func intValue(_ key: String) -> Int? {
            guard let number = dictionary[key] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else {
                return nil
            }
            return number.intValue
        }
        guard let prompt = intValue("prompt_tokens"),
              let completion = intValue("completion_tokens"),
              let total = intValue("total_tokens") else {
            return nil
        }
        return TokenUsage(promptTokens: prompt, completionTokens: completion, totalTokens: total)
    }

    private static func mentionsThinkingField(_ text: String) -> Bool {
        text.lowercased().contains("thinking")
    }

    private static func mentionsSchemaField(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("json_schema")
            || lowered.contains("response_format")
            || lowered.contains("schema")
    }

    /// 本次请求是否走严格 JSON Schema（调用方要求 JSON、配置支持、请求带 schema 且没有被降级）。
    private func usesJSONSchema(_ request: CompletionRequest) -> Bool {
        request.requiresJSONObject
            && profile.capabilities.jsonSchemaMode
            && request.responseJSONSchema != nil
            && !jsonSchemaFallbackDisabled
    }

    private static func retryAfterSeconds(_ header: String?) -> Double? {
        guard let header = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              let value = Double(header),
              value.isFinite,
              value >= 0 else {
            return nil
        }
        return value
    }

    /// 错误信息只保留短摘要，去掉换行和控制字符，避免把大段响应或提示词带进 UI/日志。
    private static func sanitizeSnippet(_ data: Data, limit: Int = 240) -> String {
        if let parsed = try? JSONSerialization.jsonObject(with: data) {
            if let root = parsed as? [String: Any] {
                if let errorObject = root["error"] as? [String: Any], let message = errorObject["message"] as? String {
                    return sanitizeSnippet(message, limit: limit)
                }
                if let message = root["error"] as? String {
                    return sanitizeSnippet(message, limit: limit)
                }
                if let message = root["message"] as? String {
                    return sanitizeSnippet(message, limit: limit)
                }
            }
            // 是合法 JSON 但没有可读 message，不把整段结构化正文塞进错误提示。
            if !(parsed is String) {
                return ""
            }
        }
        guard let text = String(data: data, encoding: .utf8) else { return "" }
        return sanitizeSnippet(text, limit: limit)
    }

    private static func sanitizeSnippet(_ text: String, limit: Int = 240) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(collapsed.prefix(limit))
    }

    private static func mapURLError(_ error: URLError) -> ModelClientError {
        switch error.code {
        case .timedOut:
            return .timedOut
        case .cancelled:
            return .cancelled
        default:
            return .network("网络连接失败（URLError \(error.code.rawValue)）")
        }
    }

    private static func throwIfCancelled() throws {
        if Task.isCancelled {
            throw ModelClientError.cancelled
        }
    }
}

/// 流式响应解析过程中的可变累积状态。
private struct SSEStreamState {
    var content = ""
    var usage: TokenUsage?
    var finishReason: String?
    var sawSSE = false
}
