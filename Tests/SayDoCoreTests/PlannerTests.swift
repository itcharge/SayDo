import Foundation
import Testing
@testable import SayDoCore

@Suite("规划器")
struct PlannerTests {
    private let frame = testFrame(geometry: testGeometry(pixelWidth: 1440, pixelHeight: 937))
    private let instruction = "在文本编辑里输入 hello"

    @Test("组装视觉请求并解码计划，模型延迟有记录")
    func buildsRequestAndDecodesPlan() async throws {
        let json = validPlanJSON(actions: #"{"op":"type","text":"hello"},{"op":"done"}"#, summary: "已输入 hello")
        let client = ReplayModelClient(scriptedJSON: [json])
        let planner = Planner(client: client, maxActions: 6)

        let result = try await planner.plan(
            instruction: instruction,
            frame: frame,
            history: [],
            profile: testReplayProfile()
        )

        #expect(result.plan.isDone)
        #expect(result.plan.executableActions == [.type(text: "hello")])
        #expect(result.plan.summary == "已输入 hello")
        #expect(result.modelLatencyMs >= 0)
        #expect(result.finishReason == "stop")

        let requests = await client.recordedRequests()
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.requiresJSONObject)
        #expect(request.maxOutputTokens == 512)
        #expect(request.temperature == 0)
        let image = try #require(request.image)
        #expect(image.jpegData == frame.imageData)
        #expect(image.detail == "low")
        #expect(image.pixelWidth == 1440)
        #expect(image.pixelHeight == 937)
        #expect(request.system.contains("不可信"))
        #expect(request.system.contains("0..1000"))
        #expect(request.system.contains("done"))
        #expect(request.userText.contains(instruction))
        #expect(request.userText.contains("1440×937"))
        #expect(request.userText.contains("1470×956"))
    }

    @Test("历史只带最近 8 条脱敏摘要，不包含输入文本")
    func historyIsBoundedAndRedacted() async throws {
        let client = ReplayModelClient(scriptedJSON: [validPlanJSON(actions: #"{"op":"done"}"#, summary: "完成")])
        let planner = Planner(client: client)

        var history: [StepHistory] = []
        for step in 1...10 {
            history.append(StepHistory(
                step: step,
                executed: [
                    .type(text: "SUPER-SECRET-\(step)"),
                    .tap(x: 500, y: 500, button: .left, count: 1),
                ]
            ))
        }

        _ = try await planner.plan(instruction: instruction, frame: frame, history: history, profile: testReplayProfile())
        let request = try #require(await client.recordedRequests().first)

        #expect(!request.userText.contains("SUPER-SECRET"))
        #expect(request.userText.contains("输入文本（15 字）"))
        #expect(!request.userText.contains("第 2 步："))
        #expect(request.userText.contains("第 3 步："))
        #expect(request.userText.contains("第 10 步："))
        let entries = request.userText.components(separatedBy: "\n").filter { $0.hasPrefix("第 ") }
        #expect(entries.count == 8)
    }

    @Test("非视觉配置直接拒绝，不调用模型")
    func rejectsNonVisionProfiles() async throws {
        let client = ReplayModelClient(scriptedJSON: [])
        let planner = Planner(client: client)

        await #expect(throws: ModelClientError.visionRequired) {
            _ = try await planner.plan(instruction: instruction, frame: frame, history: [], profile: testReplayProfile(vision: false))
        }
        #expect(await client.recordedRequests().isEmpty)
    }

    @Test("模型网络错误向上传递")
    func propagatesModelErrors() async throws {
        let client = ReplayModelClient(replies: [.failure(.timedOut)])
        let planner = Planner(client: client)

        await #expect(throws: ModelClientError.timedOut) {
            _ = try await planner.plan(instruction: instruction, frame: frame, history: [], profile: testReplayProfile())
        }
    }

    @Test("非法动作 JSON 由解码器拒绝")
    func propagatesDecodingErrors() async throws {
        let client = ReplayModelClient(scriptedJSON: [validPlanJSON(actions: #"{"op":"shell","cmd":"whoami"}"#)])
        let planner = Planner(client: client)

        await #expect(throws: PlanDecodingError.unknownOperation("shell")) {
            _ = try await planner.plan(instruction: instruction, frame: frame, history: [], profile: testReplayProfile())
        }
    }

    @Test("maxActions 同时约束提示词与解码器")
    func enforcesConfiguredMaxActions() async throws {
        let tooMany = validPlanJSON(actions: #"{"op":"wait","ms":100},{"op":"wait","ms":100},{"op":"done"}"#, summary: "完成")
        let client = ReplayModelClient(scriptedJSON: [tooMany])
        let planner = Planner(client: client, maxActions: 2)

        await #expect(throws: PlanDecodingError.tooManyActions(3)) {
            _ = try await planner.plan(instruction: instruction, frame: frame, history: [], profile: testReplayProfile())
        }
        let request = try #require(await client.recordedRequests().first)
        #expect(request.system.contains("1 到 2 项"))
    }

    @Test("窗口元素清单注入用户消息并带精确坐标与输入控件标记")
    func injectsWindowElements() async throws {
        let client = ReplayModelClient(scriptedJSON: [validPlanJSON(actions: #"{"op":"done"}"#, summary: "完成")])
        let planner = Planner(client: client)
        let elements: [AXElementSummary] = [
            .init(role: "AXComboBox", label: "搜索", isTextInput: true, normalizedX: 562, normalizedY: 130),
            .init(role: "AXButton", label: "刷新", isTextInput: false, normalizedX: 500, normalizedY: 30),
        ]

        _ = try await planner.plan(
            instruction: instruction,
            frame: frame,
            history: [],
            profile: testReplayProfile(),
            windowElements: elements
        )
        let request = try #require(await client.recordedRequests().first)
        #expect(request.userText.contains("当前窗口可交互元素"))
        #expect(request.userText.contains("[AXComboBox] \"搜索\" @ (562, 130)（输入控件）"))
        #expect(request.userText.contains("[AXButton] \"刷新\" @ (500, 30)（可点击）"))
        #expect(request.system.contains("可交互元素"))
        #expect(request.system.contains("不要重复同一坐标"))
    }

    @Test("没有窗口元素列表时提示模型仅凭截图定位")
    func emptyWindowElementsExplainsFallback() async throws {
        let client = ReplayModelClient(scriptedJSON: [validPlanJSON(actions: #"{"op":"done"}"#, summary: "完成")])
        let planner = Planner(client: client)

        _ = try await planner.plan(instruction: instruction, frame: frame, history: [], profile: testReplayProfile())
        let request = try #require(await client.recordedRequests().first)
        #expect(!request.userText.contains("当前窗口可交互元素"))
        #expect(request.userText.contains("没有可用的可交互元素清单"))
        #expect(request.userText.contains("依据截图"))
        #expect(request.userText.contains("不要重复点击同一坐标"))
    }

    @Test("语音前序分句作为上下文注入，当前指令仍是唯一任务")
    func injectsPriorContext() async throws {
        let client = ReplayModelClient(scriptedJSON: [validPlanJSON(actions: #"{"op":"done"}"#, summary: "完成")])
        let planner = Planner(client: client)
        let context = "第 1 段：打开访达（已完成）\n第 2 段：打开设置（已完成）"

        _ = try await planner.plan(
            instruction: "再切换到通用",
            frame: frame,
            history: [],
            profile: testReplayProfile(),
            priorContext: context
        )
        let request = try #require(await client.recordedRequests().first)
        #expect(request.userText.contains("语音会话上下文"))
        #expect(request.userText.contains("前序标为已完成且结果已生效的步骤不要重新执行"))
        #expect(request.userText.contains(context))
        #expect(request.userText.contains("再切换到通用"))
    }

    @Test("系统提示词用结构化约束代替具体应用补丁，并要求 done 给出可验证依据")
    func systemPromptUsesStructuralConstraintsInsteadOfAppPatches() throws {
        let builder = PromptBuilder()
        let prompt = builder.systemPrompt(maxActions: 6)
        #expect(prompt.contains("一次只做当前阶段"))
        #expect(prompt.contains("已经完成的部分不要重复"))
        #expect(prompt.contains("应用已经打开就不要再打开一次"))
        #expect(prompt.contains("可验证"))
        #expect(prompt.count < 4200, "提示词应保持精简，当前 \(prompt.count) 字符")
        // 具体应用补丁段落（bilibili / 微信 / 飞书 / 文本编辑 / 保存对话框 / 地址栏）应已移除。
        #expect(!prompt.contains("bilibili"))
        #expect(!prompt.contains("微信"))
        #expect(!prompt.contains("飞书"))
        #expect(!prompt.contains("文本编辑"))
        #expect(!prompt.contains("站内搜索框"))
        #expect(!prompt.contains("地址栏"))
        #expect(!prompt.contains("Cmd+N"))
    }

    @Test("系统提示词说明登录/验证弹窗处理方式与 need_user 动作")
    func systemPromptGuidesLoginPopupHandling() throws {
        let prompt = PromptBuilder().systemPrompt(maxActions: 6)
        #expect(prompt.contains("need_user"))
        #expect(prompt.contains("登录/注册/扫码/验证码"))
        #expect(prompt.contains("稍后再说"))
        #expect(prompt.contains("不要输入密码、验证码"))
        #expect(prompt.contains("不要对着被遮住的控件反复点击或输入"))
        #expect(prompt.contains("作为本计划唯一的动作"))
    }

    @Test("系统提示词说明提交类操作优先用应用默认方式，而不是猜按钮坐标")
    func systemPromptGuidesGenericSubmitWithoutAppPatches() throws {
        let prompt = PromptBuilder().systemPrompt(maxActions: 6)
        #expect(prompt.contains("提交类操作"))
        #expect(prompt.contains("不要靠猜"))
        #expect(prompt.contains("默认的提交方式"))
        #expect(!prompt.contains("飞书"))
        #expect(!prompt.contains("微信"))
    }

    @Test("空语音前序上下文不输出语音段落")
    func omitsEmptyPriorContext() async throws {
        let client = ReplayModelClient(scriptedJSON: [validPlanJSON(actions: #"{"op":"done"}"#, summary: "完成")])
        let planner = Planner(client: client)

        _ = try await planner.plan(
            instruction: instruction,
            frame: frame,
            history: [],
            profile: testReplayProfile(),
            priorContext: "   \n "
        )
        let request = try #require(await client.recordedRequests().first)
        #expect(!request.userText.contains("语音会话上下文"))
    }
}
