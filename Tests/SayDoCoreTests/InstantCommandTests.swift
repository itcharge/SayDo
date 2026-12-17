import Foundation
import Testing
@testable import SayDoCore

@Suite("本地命令快路径")
struct InstantCommandTests {
    private let matcher = InstantCommandMatcher()
    private let decoder = PlanDecoder()

    private func actions(_ instruction: String) throws -> [PlannedAction] {
        let json = try #require(matcher.planJSON(forInstruction: instruction), "应命中本地命令：\(instruction)")
        return try decoder.decode(json).actions
    }

    @Test("打开应用：中英文常见说法在本地直接生成 open 计划")
    func matchesOpenApp() throws {
        #expect(try actions("打开 Safari") == [.openApp(name: "Safari"), .done])
        #expect(try actions("打开微信。") == [.openApp(name: "微信"), .done])
        #expect(try actions("open Safari") == [.openApp(name: "Safari"), .done])
        #expect(try actions("启动 访达") == [.openApp(name: "访达"), .done])
        #expect(try actions("切换到 com.apple.TextEdit") == [.openApp(name: "com.apple.TextEdit"), .done])
    }

    @Test("ASR 同音与旧系统名归一：计算机→计算器、系统偏好设置→系统设置、文本编辑器→文本编辑")
    func normalizesCommonAppAliases() throws {
        #expect(try actions("打开计算机") == [.openApp(name: "计算器"), .done])
        #expect(try actions("打开系统偏好设置") == [.openApp(name: "系统设置"), .done])
        #expect(try actions("打开文本编辑器") == [.openApp(name: "文本编辑"), .done])
    }

    @Test("按键与滚动：常见短语映射为 key / scroll 计划")
    func matchesKeyAndScroll() throws {
        #expect(try actions("按回车") == [.key(combo: "return"), .done])
        #expect(try actions("回车") == [.key(combo: "return"), .done])
        #expect(try actions("press enter") == [.key(combo: "return"), .done])
        #expect(try actions("按 esc") == [.key(combo: "escape"), .done])
        #expect(try actions("向下滚动") == [.scroll(x: 500, y: 500, dx: 0, dy: -3), .done])
        #expect(try actions("把页面往下滚") == [.scroll(x: 500, y: 500, dx: 0, dy: -3), .done])
        #expect(try actions("scroll up") == [.scroll(x: 500, y: 500, dx: 0, dy: 3), .done])
    }

    @Test("复合指令、长句、含特殊字符的应用名和普通任务不匹配本地命令")
    func rejectsCompoundAndComplexInstructions() {
        #expect(matcher.planJSON(forInstruction: "打开 Safari 并搜索天气") == nil)
        #expect(matcher.planJSON(forInstruction: "打开 Safari然后帮我订机票") == nil)
        #expect(matcher.planJSON(forInstruction: "open safari and search") == nil)
        #expect(matcher.planJSON(forInstruction: "帮我写一封邮件给张三") == nil)
        #expect(matcher.planJSON(forInstruction: "回车发送这条消息") == nil)
        #expect(matcher.planJSON(forInstruction: "向下滚动到底部") == nil)
        #expect(matcher.planJSON(forInstruction: "") == nil)
        #expect(matcher.planJSON(forInstruction: "打开 ") == nil)
        #expect(matcher.planJSON(forInstruction: #"打开 "Safari""#) == nil)
        #expect(matcher.planJSON(forInstruction: "打开 /Applications/Safari.app") == nil)
    }

    @Test("从模型请求的用户文本里提取任务指令并命中本地命令")
    func extractsInstructionFromPrompt() {
        let prompt = PromptBuilder().userText(instruction: "打开 Safari", frame: testFrame(), history: [])
        #expect(matcher.instruction(fromUserText: prompt) == "打开 Safari")
        #expect(matcher.planJSON(forUserText: prompt)?.contains("\"op\":\"open\"") == true)
        #expect(matcher.planJSON(forUserText: "没有任务块") == nil)
    }

    @Test("本地命中时不调用底层模型；未命中时正常转发")
    func localFirstClientBypassesModelWhenMatched() async throws {
        let inner = ReplayModelClient(scriptedJSON: [validPlanJSON(actions: #"{"op":"done"}"#, summary: "模型完成")])
        let client = LocalFirstModelClient(inner: inner, matcher: matcher)
        let builder = PromptBuilder()
        let localRequest = CompletionRequest(
            system: "s",
            userText: builder.userText(instruction: "打开 Safari", frame: testFrame(), history: []),
            image: nil,
            requiresJSONObject: true,
            maxOutputTokens: 256
        )
        let localReply = try await client.complete(localRequest)
        #expect(localReply.finishReason == "local")
        #expect(try decoder.decode(localReply.content).actions == [.openApp(name: "Safari"), .done])
        #expect(await inner.remainingCount() == 1, "命中本地命令时不应消耗底层模型")

        let modelRequest = CompletionRequest(
            system: "s",
            userText: builder.userText(instruction: "帮我写一封邮件", frame: testFrame(), history: []),
            image: nil,
            requiresJSONObject: true,
            maxOutputTokens: 256
        )
        let forwarded = try await client.complete(modelRequest)
        #expect(forwarded.finishReason == "stop")
        #expect(await inner.remainingCount() == 0)
    }

    @Test("LoopEngine 闭环：本地命令不需要模型即可完成")
    func loopEngineCompletesLocalCommandWithoutModel() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1), testFrame(sequence: 2)])
        let executor = RecordingExecutor()
        let inner = ReplayModelClient(scriptedJSON: [])
        let client = LocalFirstModelClient(inner: inner, matcher: matcher)
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-local-scroll",
            instruction: "向下滚动",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 4),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已向下滚动"))
        #expect(await executor.recordedActions() == [.scroll(x: 500, y: 500, dx: 0, dy: -3)])
        #expect(await inner.remainingCount() == 0, "底层模型不应被调用")
        #expect(outcome.planCount == 1)
    }
}
