import Foundation
import Security

public struct ModelCapabilities: Codable, Sendable, Equatable {
    public var vision: Bool
    public var jsonObjectMode: Bool
    /// 支持严格 JSON Schema 输出（response_format: json_schema, strict: true）。
    /// 不支持该字段的模型/网关可关闭，自动退回 json_object。
    public var jsonSchemaMode: Bool
    /// 预留能力位：当前阶段不依赖流式输出。
    public var streaming: Bool
    /// 预留能力位：为未来原生音视频流式模型选型。
    public var audioStreaming: Bool

    public init(
        vision: Bool = true,
        jsonObjectMode: Bool = true,
        jsonSchemaMode: Bool = false,
        streaming: Bool = false,
        audioStreaming: Bool = false
    ) {
        self.vision = vision
        self.jsonObjectMode = jsonObjectMode
        self.jsonSchemaMode = jsonSchemaMode
        self.streaming = streaming
        self.audioStreaming = audioStreaming
    }

    private enum CodingKeys: String, CodingKey {
        case vision, jsonObjectMode, jsonSchemaMode, streaming, audioStreaming
    }

    /// 兼容旧版本保存的配置：新增的 jsonSchemaMode 缺失时按 false 处理。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.vision = try container.decodeIfPresent(Bool.self, forKey: .vision) ?? true
        self.jsonObjectMode = try container.decodeIfPresent(Bool.self, forKey: .jsonObjectMode) ?? true
        self.jsonSchemaMode = try container.decodeIfPresent(Bool.self, forKey: .jsonSchemaMode) ?? false
        self.streaming = try container.decodeIfPresent(Bool.self, forKey: .streaming) ?? false
        self.audioStreaming = try container.decodeIfPresent(Bool.self, forKey: .audioStreaming) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(vision, forKey: .vision)
        try container.encode(jsonObjectMode, forKey: .jsonObjectMode)
        try container.encode(jsonSchemaMode, forKey: .jsonSchemaMode)
        try container.encode(streaming, forKey: .streaming)
        try container.encode(audioStreaming, forKey: .audioStreaming)
    }
}

public enum ImageDetail: String, Codable, Sendable {
    case low
    case high
}

public struct ImagePolicy: Codable, Sendable, Equatable {
    public var maxSide: Int
    public var jpegQuality: Double
    public var detail: ImageDetail

    public init(maxSide: Int = 1440, jpegQuality: Double = 0.72, detail: ImageDetail = .high) {
        self.maxSide = max(256, min(4096, maxSide))
        self.jpegQuality = max(0.3, min(0.95, jpegQuality))
        self.detail = detail
    }
}

public enum ReasoningMode: String, Codable, Sendable, CaseIterable {
    case providerDefault
    case off

    public var title: String {
        switch self {
        case .providerDefault: return "模型默认"
        case .off: return "关闭思考"
        }
    }
}

/// 不同厂商关闭思考的请求字段风格。只有原生适配器认识它，Planner 不关心。
public enum ThinkingParameter: String, Codable, Sendable, CaseIterable {
    case none
    case deepSeekDisabledV1

    public var title: String {
        switch self {
        case .none: return "不发送额外字段"
        case .deepSeekDisabledV1: return "DeepSeek：thinking.type = disabled"
        }
    }
}

public struct ModelLimits: Codable, Sendable, Equatable {
    public var timeout: TimeInterval
    public var maxOutputTokens: Int
    public var maxRetries: Int
    public var retryBaseDelay: TimeInterval
    public var retryJitter: TimeInterval

    public init(
        timeout: TimeInterval = 90,
        maxOutputTokens: Int = 1024,
        maxRetries: Int = 1,
        retryBaseDelay: TimeInterval = 0.4,
        retryJitter: TimeInterval = 0.2
    ) {
        self.timeout = max(5, timeout)
        self.maxOutputTokens = max(64, maxOutputTokens)
        self.maxRetries = max(0, min(3, maxRetries))
        self.retryBaseDelay = max(0, retryBaseDelay)
        self.retryJitter = max(0, retryJitter)
    }
}

public enum DataBoundary: String, Codable, Sendable {
    case cloud
    case local

    public var title: String {
        switch self {
        case .cloud: return "云端模型（截图会发给模型提供方）"
        case .local: return "本机模型（不离开这台电脑）"
        }
    }
}

public enum AdapterKind: String, Codable, Sendable {
    case openAICompatible
    case replay

    public var title: String {
        switch self {
        case .openAICompatible: return "OpenAI 兼容接口"
        case .replay: return "离线回放（测试）"
        }
    }
}

public struct ModelProfile: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var adapter: AdapterKind
    public var baseURL: URL
    public var modelID: String
    /// Keychain 引用名，不是 API Key 本身。
    public var keychainAccount: String
    public var capabilities: ModelCapabilities
    public var imagePolicy: ImagePolicy
    public var reasoning: ReasoningMode
    public var thinkingParameter: ThinkingParameter
    public var limits: ModelLimits
    public var dataBoundary: DataBoundary

    public init(
        id: String,
        title: String,
        adapter: AdapterKind,
        baseURL: URL,
        modelID: String,
        keychainAccount: String,
        capabilities: ModelCapabilities = ModelCapabilities(),
        imagePolicy: ImagePolicy = ImagePolicy(),
        reasoning: ReasoningMode = .providerDefault,
        thinkingParameter: ThinkingParameter = .none,
        limits: ModelLimits = ModelLimits(),
        dataBoundary: DataBoundary = .cloud
    ) {
        self.id = id
        self.title = title
        self.adapter = adapter
        self.baseURL = baseURL
        self.modelID = modelID
        self.keychainAccount = keychainAccount
        self.capabilities = capabilities
        self.imagePolicy = imagePolicy
        self.reasoning = reasoning
        self.thinkingParameter = thinkingParameter
        self.limits = limits
        self.dataBoundary = dataBoundary
    }
}
