import CoreGraphics
import Foundation
import Testing
@testable import SayDoCore

@Suite("控件编号引用")
struct TargetReferenceTests {
    private let decoder = PlanDecoder()

    private func element(_ label: String, role: String = "AXButton", x: Int, y: Int) -> AXElementSummary {
        AXElementSummary(role: role, label: label, isTextInput: false, normalizedX: x, normalizedY: y)
    }

    // MARK: 解码

    @Test("tap 支持 target 编号，默认左键单击；button/count 可覆盖")
    func decodesTargetTap() throws {
        let plan = try decoder.decode(validPlanJSON(actions: #"{"op":"tap","target":12}"#))
        #expect(plan.actions == [.tapTarget(index: 12, button: .left, count: 1)])

        let rightDouble = try decoder.decode(validPlanJSON(actions: #"{"op":"tap","target":3,"button":"right","count":2}"#))
        #expect(rightDouble.actions == [.tapTarget(index: 3, button: .right, count: 2)])
    }

    @Test("target 越界、非整数或类型错误被拒绝；没有 target 时仍要求 x/y")
    func rejectsInvalidTarget() {
        for actions in [
            #"{"op":"tap","target":0}"#,
            #"{"op":"tap","target":1000}"#,
            #"{"op":"tap","target":1.5}"#,
            #"{"op":"tap","target":"12"}"#,
            #"{"op":"tap","target":true}"#,
            #"{"op":"tap","button":"left"}"#,
        ] {
            #expect(throws: PlanDecodingError.self, "应拒绝：\(actions)") {
                _ = try decoder.decode(validPlanJSON(actions: actions))
            }
        }
    }

    @Test("target 优先于 x/y；只有 x/y 的旧写法继续可用")
    func targetTakesPrecedenceOverCoordinates() throws {
        let both = try decoder.decode(validPlanJSON(actions: #"{"op":"tap","target":5,"x":10,"y":20}"#))
        #expect(both.actions == [.tapTarget(index: 5, button: .left, count: 1)])

        let coords = try decoder.decode(validPlanJSON(actions: #"{"op":"tap","x":10,"y":20}"#))
        #expect(coords.actions == [.tap(x: 10, y: 20, button: .left, count: 1)])
    }

    // MARK: 策略与本地影响

    @Test("控件编号引用的结构校验：编号范围与点击次数")
    func policyValidatesTargetTap() {
        let policy = PolicyEngine()
        let ok = policy.review(
            plan: ProposedPlan(actions: [.tapTarget(index: 3, button: .left, count: 1), .done], summary: "完成"),
            instruction: "点击第三个控件",
            requestedMode: .auto
        )
        #expect(ok.isAllowed)
        #expect(ok.actions[0].risk == .l1)
        #expect(!ok.requiresApproval)

        let badIndex = policy.review(
            plan: ProposedPlan(actions: [.tapTarget(index: 0, button: .left, count: 1), .done], summary: "完成"),
            instruction: "点击",
            requestedMode: .auto
        )
        #expect(!badIndex.isAllowed)
        #expect(badIndex.blockMessage.contains("控件编号"))

        let badCount = policy.review(
            plan: ProposedPlan(actions: [.tapTarget(index: 1, button: .left, count: 3), .done], summary: "完成"),
            instruction: "点击",
            requestedMode: .auto
        )
        #expect(!badCount.isAllowed)
    }

    @Test("编号引用直接按元素清单命中危险控件，不需要坐标容差")
    func impactMatchesTargetByIndex() {
        let evaluator = ImpactEvaluator()
        let context = PolicyContext(elements: [
            element("取消", x: 100, y: 100),
            element("发送", x: 900, y: 900),
            element("删除", x: 500, y: 500),
        ])
        let send = evaluator.match(for: .tapTarget(index: 2, button: .left, count: 1), context: context)
        #expect(send.kind == .send)
        #expect(send.label == "发送")

        let delete = evaluator.match(for: .tapTarget(index: 3, button: .left, count: 1), context: context)
        #expect(delete.kind == .delete)

        let missing = evaluator.match(for: .tapTarget(index: 9, button: .left, count: 1), context: context)
        #expect(missing.kind == .none)
        #expect(missing.label == nil)
    }

    // MARK: 提示词

    @Test("元素清单带编号，系统提示引导优先使用 target")
    func promptNumbersElementsAndGuidesTargets() {
        let builder = PromptBuilder()
        let text = builder.userText(
            instruction: "在页面里搜索",
            frame: testFrame(),
            history: [],
            windowElements: [
                element("搜索", role: "AXComboBox", x: 562, y: 130),
                element("发送", x: 500, y: 300),
            ]
        )
        #expect(text.contains("#1 [AXComboBox] \"搜索\" @ (562, 130)"))
        #expect(text.contains("#2 [AXButton] \"发送\" @ (500, 300)"))
        #expect(text.contains("\"target\":"))

        let prompt = builder.systemPrompt(maxActions: 6)
        #expect(prompt.contains("\"target\":12"))
        #expect(prompt.contains("target 必须是清单里实际存在的编号"))
    }
}

@Suite("控件编号引用闭环")
struct TargetReferenceLoopTests {
    private let instruction = "在页面里搜索"

    private let elements = [
        AXElementSummary(role: "AXComboBox", label: "搜索", isTextInput: true, normalizedX: 562, normalizedY: 130),
        AXElementSummary(role: "AXButton", label: "发送", isTextInput: false, normalizedX: 500, normalizedY: 300),
    ]

    @Test("模型用 target 点击：循环层按元素清单解析成真实坐标并执行")
    func targetTapResolvesToElementCoordinates() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1), testFrame(sequence: 2)])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover()
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","target":1}"#),
            validPlanJSON(actions: #"{"op":"done"}"#, summary: "已点击搜索框"),
        ])
        let engine = LoopEngine(
            frameSource: frames,
            executor: executor,
            elementProvider: StaticWindowElementProvider(list: elements)
        )

        let outcome = await engine.run(
            runID: "run-target-ok",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 4),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已点击搜索框"))
        #expect(await executor.recordedActions() == [.tap(x: 562, y: 130, button: .left, count: 1)])
        #expect(await approver.requestedCount() == 0)
    }

    @Test("target 指向「发送」按钮：本地影响评估命中，先请求确认再解析执行")
    func targetTapOnDangerousElementRequiresApproval() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1), testFrame(sequence: 2)])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","target":2}"#, risk: 0),
            validPlanJSON(actions: #"{"op":"done"}"#, summary: "已发送"),
        ])
        let engine = LoopEngine(
            frameSource: frames,
            executor: executor,
            elementProvider: StaticWindowElementProvider(list: elements),
            appProvider: StaticFrontmostAppProvider(bundleID: "com.tencent.xinWeChat")
        )

        let outcome = await engine.run(
            runID: "run-target-send",
            instruction: "发送消息",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 4),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已发送"))
        #expect(await approver.requestedCount() == 1)
        let requests = await approver.recordedRequests()
        #expect(requests[0].presentation.approvalSummaries == ["点击控件 #2"])
        #expect(await executor.recordedActions() == [.tap(x: 500, y: 300, button: .left, count: 1)])
    }

    @Test("target 编号不存在：不执行任何事件，把原因作为可恢复失败反馈给模型")
    func missingTargetFeedsBackWithoutExecuting() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1), testFrame(sequence: 2)])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover()
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","target":9}"#),
            validPlanJSON(actions: #"{"op":"done"}"#, summary: "改完了"),
        ])
        let engine = LoopEngine(
            frameSource: frames,
            executor: executor,
            elementProvider: StaticWindowElementProvider(list: elements)
        )

        let outcome = await engine.run(
            runID: "run-target-missing",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 4),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "改完了"))
        #expect(await executor.recordedActions().isEmpty)
        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        #expect(requests[1].userText.contains("控件编号 #9 不存在"))
        #expect(requests[1].userText.contains("共 2 项"))
    }
}
