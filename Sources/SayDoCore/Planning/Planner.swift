import Foundation

public struct PlannerResult: Sendable, Equatable {
    public let plan: ProposedPlan
    public let usage: TokenUsage?
    public let finishReason: String?
    /// 仅保留在内存中供当次任务调试；不写入日志或磁盘。
    public let rawContent: String
    public let modelLatencyMs: Double

    public init(
        plan: ProposedPlan,
        usage: TokenUsage?,
        finishReason: String?,
        rawContent: String,
        modelLatencyMs: Double
    ) {
        self.plan = plan
        self.usage = usage
        self.finishReason = finishReason
        self.rawContent = rawContent
        self.modelLatencyMs = modelLatencyMs
    }
}

/// 把任务、屏幕快照与历史组装成模型请求，并把回复解码成受限计划。
public struct Planner: Sendable {
    public let maxActions: Int
    private let client: any ModelClient
    private let decoder: PlanDecoder
    private let promptBuilder: PromptBuilder

    public init(client: any ModelClient, maxActions: Int = 6) {
        let clamped = max(1, min(12, maxActions))
        self.maxActions = clamped
        self.client = client
        self.decoder = PlanDecoder(maxActions: clamped)
        self.promptBuilder = PromptBuilder()
    }

    public func plan(
        instruction: String,
        frame: FrameSnapshot,
        history: [StepHistory],
        profile: ModelProfile,
        windowElements: [AXElementSummary] = [],
        priorContext: String = ""
    ) async throws -> PlannerResult {
        guard profile.capabilities.vision else {
            throw ModelClientError.visionRequired
        }

        let request = CompletionRequest(
            system: promptBuilder.systemPrompt(maxActions: maxActions),
            userText: promptBuilder.userText(
                instruction: instruction,
                frame: frame,
                history: history,
                windowElements: windowElements,
                priorContext: priorContext
            ),
            image: ImagePayload(
                jpegData: frame.imageData,
                pixelWidth: frame.pixelWidth,
                pixelHeight: frame.pixelHeight,
                detail: profile.imagePolicy.detail.rawValue
            ),
            requiresJSONObject: true,
            maxOutputTokens: profile.limits.maxOutputTokens,
            temperature: 0
        )

        let started = ProcessInfo.processInfo.systemUptime
        let reply = try await client.complete(request)
        let latencyMs = max(0, (ProcessInfo.processInfo.systemUptime - started) * 1000)
        let plan = try decoder.decode(reply.content)

        return PlannerResult(
            plan: plan,
            usage: reply.usage,
            finishReason: reply.finishReason,
            rawContent: reply.content,
            modelLatencyMs: latencyMs
        )
    }
}
