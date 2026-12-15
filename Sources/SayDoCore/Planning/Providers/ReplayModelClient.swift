import Foundation

/// 离线回放模型：只用脚本化回复驱动闭环测试或 UI 演示，不访问网络、不需要 API Key。
public actor ReplayModelClient: ModelClient {
    public static let noopPlanJSON = """
    {"version":1,"note":"离线回放：不向桌面注入任何操作","actions":[{"op":"done"}],"summary":"离线回放完成，未向桌面发送任何操作。"}
    """

    private var queue: [Result<CompletionReply, ModelClientError>]
    private var recorded: [CompletionRequest] = []

    public init(scriptedJSON: [String] = [ReplayModelClient.noopPlanJSON]) {
        self.queue = scriptedJSON.map { .success(CompletionReply(content: $0, finishReason: "stop")) }
    }

    public init(replies: [Result<CompletionReply, ModelClientError>]) {
        self.queue = replies
    }

    public func complete(_ request: CompletionRequest) async throws -> CompletionReply {
        try Task.checkCancellation()
        recorded.append(request)
        guard !queue.isEmpty else {
            throw ModelClientError.invalidResponse("回放脚本已用完")
        }
        let next = queue.removeFirst()
        try Task.checkCancellation()
        return try next.get()
    }

    public func recordedRequests() -> [CompletionRequest] {
        recorded
    }

    public func remainingCount() -> Int {
        queue.count
    }
}
