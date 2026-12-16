import Foundation
import Testing
@testable import SayDoCore

private actor EventRecorder {
    private(set) var events: [PlanActionEvent] = []

    func record(_ event: PlanActionEvent) {
        events.append(event)
    }

    func recorded() -> [PlanActionEvent] { events }
    func count() -> Int { events.count }
}

/// 先吐出能解出第一个动作的片段，然后挂起；用于验证安全门评估确实发生在模型生成完成之前。
private actor PausingStreamingClient: ModelClient {
    let firstChunk: String
    let restChunk: String
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var started = false
    private(set) var streamingCalls = 0
    private(set) var completeCalls = 0

    init(firstChunk: String, restChunk: String) {
        self.firstChunk = firstChunk
        self.restChunk = restChunk
    }

    func complete(_ request: CompletionRequest) async throws -> CompletionReply {
        completeCalls += 1
        throw ModelClientError.invalidResponse("不应走非流式路径")
    }

    func completeStreaming(
        _ request: CompletionRequest,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> CompletionReply {
        streamingCalls += 1
        await onDelta(firstChunk)
        started = true
        startedContinuation?.resume()
        startedContinuation = nil
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
        await onDelta(restChunk)
        return CompletionReply(content: firstChunk + restChunk, finishReason: "stop")
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { continuation in
            startedContinuation = continuation
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }

    func counts() -> (streaming: Int, complete: Int) { (streamingCalls, completeCalls) }
}

@Suite("流式逐行计划")
struct StreamingPlanTests {
    private let frame = testFrame(geometry: testGeometry(pixelWidth: 1440, pixelHeight: 937))

    @Test("跨增量片段逐个解出动作，支持嵌套数组与字符串中的括号")
    func parserEmitsActionsAcrossChunks() async {
        let parser = PlanActionStreamParser(maxActions: 6)
        let pieces = [
            #"{"version":1,"note":"点菜单","#,
            #""actions":[{"op":"tap","x":100,"y":200},{"op":"menu","path":["文件","#,
            #""导出","PDF"]},{"op":"type","text":"含 } 和 ] 的文本"},{"op":"do"#,
            #"ne"}],"summary":"完成"}"#,
        ]

        var events: [PlanActionEvent] = []
        for piece in pieces {
            events.append(contentsOf: await parser.append(piece))
        }

        #expect(events.map(\.index) == [0, 1, 2, 3])
        #expect(events.map(\.action)[0] == .tap(x: 100, y: 200, button: .left, count: 1))
        #expect(events.map(\.action)[1] == .menu(path: ["文件", "导出", "PDF"]))
        #expect(events.map(\.action)[2] == .type(text: "含 } 和 ] 的文本"))
        #expect(events.map(\.action)[3] == .done)
    }

    @Test("actions 键被切片时仍能识别，note 中的普通 actions 字样不误判")
    func parserFindsSplitActionsKey() async {
        let parser = PlanActionStreamParser(maxActions: 4)
        let full = #"{"version":1,"note":"说明：actions 是数组，tap 是动作","risk":0,"act"# + #"ions":[{"op":"wait","ms":120}],"summary":null}"#
        var events: [PlanActionEvent] = []
        for character in full {
            events.append(contentsOf: await parser.append(String(character)))
        }
        #expect(events.map(\.action) == [.wait(ms: 120)])
        #expect(events.map(\.index) == [0])
    }

    @Test("出现非法动作时停止提前解出，由完整解码器统一报错")
    func parserStopsOnInvalidAction() async {
        let parser = PlanActionStreamParser(maxActions: 4)
        let first = await parser.append(#"{"version":1,"actions":[{"op":"shell","cmd":"whoami"},"#)
        let second = await parser.append(#"{"op":"tap","x":1,"y":2}]}"#)
        #expect(first.isEmpty)
        #expect(second.isEmpty)
    }

    @Test("超过 maxActions 后不再提前解出")
    func parserHonorsMaxActions() async {
        let parser = PlanActionStreamParser(maxActions: 2)
        let events = await parser.append(#"{"version":1,"actions":[{"op":"wait","ms":80},{"op":"wait","ms":90},{"op":"wait","ms":100}]}"#)
        #expect(events.count == 2)
        #expect(events.map(\.action) == [.wait(ms: 80), .wait(ms: 90)])
    }

    @Test("支持流式的配置边接收边回调动作，最终仍完整解码与校验")
    func plannerStreamsActionsBeforeCompletion() async throws {
        var profile = testReplayProfile()
        profile.capabilities.streaming = true
        let json = validPlanJSON(actions: #"{"op":"type","text":"hello"},{"op":"done"}"#, summary: "已输入 hello")
        let client = ChunkedReplayModelClient(scriptedJSON: [json], chunkSize: 11)
        let planner = Planner(client: client, maxActions: 6)
        let recorder = EventRecorder()

        let result = try await planner.plan(
            instruction: "在文本编辑里输入 hello",
            frame: frame,
            history: [],
            profile: profile,
            onAction: { event in
                await recorder.record(event)
            }
        )

        #expect(result.plan.isDone)
        #expect(result.plan.summary == "已输入 hello")
        let events = await recorder.recorded()
        #expect(events.map(\.index) == [0, 1])
        #expect(events.map(\.action) == [.type(text: "hello"), .done])
        #expect(await client.recordedRequests().count == 1)
    }

    @Test("安全门预评估可以发生在模型仍在生成时（不必等完整回复）")
    func plannerCallbackRunsWhileModelStillStreaming() async throws {
        var profile = testReplayProfile()
        profile.capabilities.streaming = true
        let firstChunk = #"{"version":1,"actions":[{"op":"tap","x":500,"y":320},"#
        let restChunk = #"{"op":"done"}],"summary":"完成"}"#
        let client = PausingStreamingClient(firstChunk: firstChunk, restChunk: restChunk)
        let planner = Planner(client: client, maxActions: 4)
        let recorder = EventRecorder()

        let task = Task {
            try await planner.plan(
                instruction: "点一下确定",
                frame: frame,
                history: [],
                profile: profile,
                onAction: { event in
                    await recorder.record(event)
                }
            )
        }

        await client.waitUntilStarted()
        let eventsWhileStreaming = await recorder.recorded()
        #expect(eventsWhileStreaming.map(\.action) == [.tap(x: 500, y: 320, button: .left, count: 1)])
        #expect(eventsWhileStreaming.map(\.index) == [0])

        await client.release()
        let result = try await task.value
        #expect(result.plan.isDone)
        let events = await recorder.recorded()
        #expect(events.count == 2)
        #expect(events.last?.action == .done)
        #expect(await client.counts().streaming == 1)
        #expect(await client.counts().complete == 0)
    }

    @Test("未开启流式能力时走一次性 complete，不触发动作预回调")
    func plannerFallsBackWhenStreamingDisabled() async throws {
        let json = validPlanJSON(actions: #"{"op":"wait","ms":100},{"op":"done"}"#, summary: "完成")
        let client = ChunkedReplayModelClient(scriptedJSON: [json], chunkSize: 7)
        let planner = Planner(client: client, maxActions: 4)
        let recorder = EventRecorder()

        let result = try await planner.plan(
            instruction: "等一会",
            frame: frame,
            history: [],
            profile: testReplayProfile(),
            onAction: { event in
                await recorder.record(event)
            }
        )

        #expect(result.plan.isDone)
        #expect(await recorder.count() == 0)
        #expect(await client.recordedRequests().count == 1)
    }

    @Test("流式过程中出现非法动作时最终仍抛解码错误")
    func plannerThrowsWhenStreamedActionInvalid() async {
        var profile = testReplayProfile()
        profile.capabilities.streaming = true
        let invalid = validPlanJSON(actions: #"{"op":"shell","cmd":"whoami"},{"op":"done"}"#, summary: "完成")
        let client = ChunkedReplayModelClient(scriptedJSON: [invalid], chunkSize: 9)
        let planner = Planner(client: client, maxActions: 4)
        let recorder = EventRecorder()

        await #expect(throws: PlanDecodingError.unknownOperation("shell")) {
            _ = try await planner.plan(
                instruction: "打开终端",
                frame: frame,
                history: [],
                profile: profile,
                onAction: { event in
                    await recorder.record(event)
                }
            )
        }
        #expect(await recorder.count() == 0)
    }
}
