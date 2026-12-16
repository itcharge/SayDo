import Foundation
import Testing
@testable import SayDoCore

private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(_ value: TimeInterval) {
        self.current = value
    }

    func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func set(_ value: TimeInterval) {
        lock.lock()
        current = value
        lock.unlock()
    }
}

private actor TimedModelClient: ModelClient {
    struct TimedChunk: Sendable {
        let at: TimeInterval
        let text: String
    }

    private let clock: ManualClock
    private let content: String
    private let chunks: [TimedChunk]
    private let completeAt: TimeInterval
    private let streamEndAt: TimeInterval

    init(
        clock: ManualClock,
        content: String,
        chunks: [TimedChunk] = [],
        completeAt: TimeInterval = 0,
        streamEndAt: TimeInterval = 0
    ) {
        self.clock = clock
        self.content = content
        self.chunks = chunks
        self.completeAt = completeAt
        self.streamEndAt = streamEndAt
    }

    func complete(_ request: CompletionRequest) async throws -> CompletionReply {
        clock.set(completeAt)
        return CompletionReply(content: content, finishReason: "stop")
    }

    func completeStreaming(
        _ request: CompletionRequest,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> CompletionReply {
        for chunk in chunks {
            clock.set(chunk.at)
            await onDelta(chunk.text)
        }
        clock.set(streamEndAt)
        return CompletionReply(content: content, finishReason: "stop")
    }
}

@Suite("流式埋点")
struct StreamingMetricsTests {
    private let frame = testFrame(geometry: testGeometry(pixelWidth: 1440, pixelHeight: 937))

    @Test("流式埋点按时间点记录首个 delta、首个动作、最后动作与回复结束的差值")
    func recordsStreamingTimings() async throws {
        let clock = ManualClock(10.0)
        let chunk1 = #"{"version":1,"actions":[{"op":"wait","ms":100},"#
        let chunk2 = #"{"op":"tap","x":10,"y":20},"#
        let chunk3 = #"{"op":"done"}],"summary":"完成"}"#
        let content = chunk1 + chunk2 + chunk3
        let client = TimedModelClient(
            clock: clock,
            content: content,
            chunks: [
                .init(at: 10.010, text: chunk1),
                .init(at: 10.050, text: chunk2),
                .init(at: 10.080, text: chunk3),
            ],
            streamEndAt: 10.120
        )
        var profile = testReplayProfile()
        profile.capabilities.streaming = true
        let planner = Planner(client: client, maxActions: 4, uptime: { clock.now() })

        let result = try await planner.plan(
            instruction: "等一会再点一下",
            frame: frame,
            history: [],
            profile: profile,
            onAction: { _ in }
        )

        let metrics = try #require(result.streamMetrics)
        #expect(metrics.streamingEnabled)
        #expect(abs(metrics.requestMs - 120) < 0.01)
        #expect(abs((metrics.firstDeltaMs ?? -1) - 10) < 0.01)
        #expect(abs((metrics.firstActionMs ?? -1) - 10) < 0.01)
        #expect(abs((metrics.lastActionMs ?? -1) - 80) < 0.01)
        #expect(abs((metrics.firstActionToReplyEndMs ?? -1) - 110) < 0.01)
        #expect(abs((metrics.lastActionToReplyEndMs ?? -1) - 40) < 0.01)
        #expect(metrics.streamedActionCount == 3)
        #expect(metrics.deltaCount == 3)
        #expect(metrics.replyChars == content.count)
        #expect(metrics.charsAfterFirstAction == content.count - chunk1.count)
        #expect(metrics.logFields.contains("firstActionToReplyEndMs=110.0"))
        #expect(metrics.logFields.contains("streamingEnabled=1"))
    }

    @Test("非流式请求只记录总耗时与字符数，动作相关时间点为空")
    func recordsNonStreamingMetrics() async throws {
        let clock = ManualClock(10.0)
        let content = validPlanJSON(actions: #"{"op":"wait","ms":100},{"op":"done"}"#, summary: "完成")
        let client = TimedModelClient(
            clock: clock,
            content: content,
            completeAt: 10.025,
            streamEndAt: 10.025
        )
        let planner = Planner(client: client, maxActions: 4, uptime: { clock.now() })

        let result = try await planner.plan(
            instruction: "等一会",
            frame: frame,
            history: [],
            profile: testReplayProfile()
        )

        let metrics = try #require(result.streamMetrics)
        #expect(!metrics.streamingEnabled)
        #expect(abs(metrics.requestMs - 25) < 0.01)
        #expect(metrics.firstDeltaMs == nil)
        #expect(metrics.firstActionMs == nil)
        #expect(metrics.lastActionMs == nil)
        #expect(metrics.firstActionToReplyEndMs == nil)
        #expect(metrics.lastActionToReplyEndMs == nil)
        #expect(metrics.charsAfterFirstAction == nil)
        #expect(metrics.streamedActionCount == 0)
        #expect(metrics.deltaCount == 0)
        #expect(metrics.replyChars == content.count)
        #expect(metrics.logFields.contains("streamingEnabled=0"))
    }
}
