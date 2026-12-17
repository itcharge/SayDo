import Foundation

public struct ImagePayload: Sendable, Equatable {
    public let jpegData: Data
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let detail: String

    public init(jpegData: Data, pixelWidth: Int, pixelHeight: Int, detail: String = "high") {
        self.jpegData = jpegData
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.detail = detail
    }
}

public struct CompletionRequest: Sendable, Equatable {
    public let system: String
    public let userText: String
    public let image: ImagePayload?
    public let requiresJSONObject: Bool
    public let maxOutputTokens: Int
    public let temperature: Double?
    /// 严格 JSON Schema（序列化后的 JSON 字符串）；模型配置开启 jsonSchemaMode 时随
    /// `response_format: {type: "json_schema", json_schema: {name, strict: true, schema}}` 发送。
    public let responseJSONSchema: String?
    public let responseSchemaName: String

    public init(
        system: String,
        userText: String,
        image: ImagePayload?,
        requiresJSONObject: Bool,
        maxOutputTokens: Int,
        temperature: Double? = 0,
        responseJSONSchema: String? = nil,
        responseSchemaName: String = "saydo_plan"
    ) {
        self.system = system
        self.userText = userText
        self.image = image
        self.requiresJSONObject = requiresJSONObject
        self.maxOutputTokens = maxOutputTokens
        self.temperature = temperature
        self.responseJSONSchema = responseJSONSchema
        self.responseSchemaName = responseSchemaName
    }
}

public struct TokenUsage: Codable, Sendable, Equatable {
    public let promptTokens: Int
    public let completionTokens: Int
    public let totalTokens: Int

    public init(promptTokens: Int, completionTokens: Int, totalTokens: Int) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.totalTokens = totalTokens
    }
}

public struct CompletionReply: Sendable, Equatable {
    public let content: String
    public let usage: TokenUsage?
    public let finishReason: String?

    public init(content: String, usage: TokenUsage? = nil, finishReason: String? = nil) {
        self.content = content
        self.usage = usage
        self.finishReason = finishReason
    }
}

/// 模型传输边界：只负责把一次补全请求送到某个模型并拿回文本，不参与动作策略。
public protocol ModelClient: Sendable {
    func complete(_ request: CompletionRequest) async throws -> CompletionReply
    /// 流式接收回复文本增量并返回完整回复；不支持流式的实现默认退化为一次性 `complete`。
    func completeStreaming(
        _ request: CompletionRequest,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> CompletionReply
}

public extension ModelClient {
    func completeStreaming(
        _ request: CompletionRequest,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> CompletionReply {
        let reply = try await complete(request)
        await onDelta(reply.content)
        return reply
    }
}

public enum ModelClientError: Error, Equatable, LocalizedError, Sendable {
    case missingAPIKey(account: String)
    case invalidBaseURL
    case unauthorized(status: Int)
    case invalidRequest(status: Int, message: String)
    case rateLimited(retryAfter: Double?)
    case server(status: Int, message: String)
    case network(String)
    case timedOut
    case cancelled
    case invalidResponse(String)
    case emptyResponse
    case visionRequired
    case adapterUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "尚未配置 API Key，请在设置中填写并保存到钥匙串。"
        case .invalidBaseURL:
            return "模型 Base URL 无效；云端模型必须使用 HTTPS。"
        case .unauthorized(let status):
            return "模型鉴权失败（HTTP \(status)），请检查 API Key 与模型配置。"
        case .invalidRequest(let status, let message):
            let suffix = message.isEmpty ? "" : "：\(message)"
            return "模型请求被拒绝（HTTP \(status)）\(suffix)"
        case .rateLimited(let retryAfter):
            if let retryAfter {
                return "模型请求被限流，请约 \(Int(retryAfter.rounded())) 秒后重试。"
            }
            return "模型请求被限流，请稍后重试。"
        case .server(let status, let message):
            let suffix = message.isEmpty ? "" : "：\(message)"
            return "模型服务暂时不可用（HTTP \(status)）\(suffix)"
        case .network(let detail):
            return "模型网络请求失败：\(detail)"
        case .timedOut:
            return "模型请求超时，可稍后重试或检查网络。"
        case .cancelled:
            return "模型请求已取消。"
        case .invalidResponse(let detail):
            return "模型返回格式无法解析：\(detail)"
        case .emptyResponse:
            return "模型返回了空内容。"
        case .visionRequired:
            return "当前模型配置不支持图像输入；当前阶段需要视觉模型，纯文本屏幕摘要将在后续阶段提供。"
        case .adapterUnavailable(let detail):
            return "模型适配器不可用：\(detail)"
        }
    }
}
