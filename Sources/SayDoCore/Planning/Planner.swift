import Foundation

public struct PlannerResult: Sendable, Equatable {
    public let plan: ProposedPlan
    public let usage: TokenUsage?
    public let finishReason: String?
    /// 仅保留在内存中供当次任务调试；不写入日志或磁盘。
    public let rawContent: String
    public let modelLatencyMs: Double
    /// 本次规划请求的流式埋点（耗时与字符数）；旧调用方构造时可不传。
    public let streamMetrics: PlanStreamMetrics?

    public init(
        plan: ProposedPlan,
        usage: TokenUsage?,
        finishReason: String?,
        rawContent: String,
        modelLatencyMs: Double,
        streamMetrics: PlanStreamMetrics? = nil
    ) {
        self.plan = plan
        self.usage = usage
        self.finishReason = finishReason
        self.rawContent = rawContent
        self.modelLatencyMs = modelLatencyMs
        self.streamMetrics = streamMetrics
    }
}

/// 把任务、屏幕快照与历史组装成模型请求，并把回复解码成受限计划。
public struct Planner: Sendable {
    public let maxActions: Int
    private let client: any ModelClient
    private let decoder: PlanDecoder
    private let promptBuilder: PromptBuilder
    private let uptime: @Sendable () -> TimeInterval

    public init(
        client: any ModelClient,
        maxActions: Int = 6,
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        let clamped = max(1, min(12, maxActions))
        self.maxActions = clamped
        self.client = client
        self.decoder = PlanDecoder(maxActions: clamped)
        self.promptBuilder = PromptBuilder()
        self.uptime = uptime
    }

    public func plan(
        instruction: String,
        frame: FrameSnapshot,
        history: [StepHistory],
        profile: ModelProfile,
        windowElements: [AXElementSummary] = [],
        priorContext: String = "",
        onAction: (@Sendable (PlanActionEvent) async -> Void)? = nil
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
            temperature: 0,
            responseJSONSchema: PlanJSONSchema.jsonString(maxActions: maxActions),
            responseSchemaName: PlanJSONSchema.schemaName
        )

        let started = uptime()
        let metricsCollector = PlanStreamMetricsCollector(startedAt: started)
        let streamingEnabled = onAction != nil && profile.capabilities.streaming
        let reply: CompletionReply
        if let onAction, streamingEnabled {
            // 流式模式：动作对象一收全就提前解出并回调（供并行安全门预评估）；
            // 完整回复返回后仍由 PlanDecoder 严格校验整份计划，校验前不执行任何动作。
            let parser = PlanActionStreamParser(maxActions: maxActions)
            reply = try await client.completeStreaming(request) { delta in
                let deltaAt = uptime()
                await metricsCollector.recordDelta(at: deltaAt, chars: delta.count)
                let events = await parser.append(delta)
                if !events.isEmpty {
                    let actionAt = uptime()
                    await metricsCollector.recordActions(events, at: actionAt)
                    for event in events {
                        await onAction(event)
                    }
                }
            }
        } else {
            reply = try await client.complete(request)
        }
        let replyEnd = uptime()
        let metrics = await metricsCollector.finish(
            at: replyEnd,
            replyChars: reply.content.count,
            streamingEnabled: streamingEnabled
        )
        let latencyMs = max(0, (replyEnd - started) * 1000)
        let plan = try decoder.decode(reply.content)

        return PlannerResult(
            plan: plan,
            usage: reply.usage,
            finishReason: reply.finishReason,
            rawContent: reply.content,
            modelLatencyMs: latencyMs,
            streamMetrics: metrics
        )
    }
}
