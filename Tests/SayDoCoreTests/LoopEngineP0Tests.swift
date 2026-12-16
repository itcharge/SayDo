import Foundation
import Testing
@testable import SayDoCore

private func p0Element(
    _ label: String,
    role: String = "AXButton",
    x: Int = 500,
    y: Int = 500,
    input: Bool = false
) -> AXElementSummary {
    AXElementSummary(
        role: role,
        label: label,
        isTextInput: input,
        normalizedX: x,
        normalizedY: y
    )
}

/// 按调用顺序返回不同元素清单：模拟“规划时”和“批准后复核时”界面已经变化。
private actor ScriptedElementProvider: WindowElementProviding {
    private var lists: [[AXElementSummary]]
    private(set) var callCount = 0

    init(_ lists: [[AXElementSummary]]) {
        self.lists = lists
    }

    func elements(using geometry: DisplayGeometry) async -> [AXElementSummary] {
        let index = callCount
        callCount += 1
        guard !lists.isEmpty else { return [] }
        return lists[min(index, lists.count - 1)]
    }

    func recordedCallCount() -> Int { callCount }
}

private struct StaticTextRecognizer: FrameTextRecognizing {
    let list: [AXElementSummary]

    func recognize(in frame: FrameSnapshot) async -> [AXElementSummary] { list }
}

private func doneJSON(_ summary: String) -> String {
    validPlanJSON(actions: #"{"op":"done"}"#, summary: summary)
}

@Suite("本地快速路径与目标复核（引擎集成）")
struct LoopEngineP0Tests {
    @Test("本地快速路径：点击唯一控件不调用模型，直接生成并执行元素点击")
    func localFastPathClickSkipsModel() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1)])
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [doneJSON("不应调用模型")])
        let provider = StaticWindowElementProvider(list: [p0Element("下载", x: 640, y: 720)])
        let engine = LoopEngine(frameSource: frames, executor: executor, elementProvider: provider)

        let outcome = await engine.run(
            runID: "run-local-click",
            instruction: "点击下载",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已点击「下载」。"))
        #expect(outcome.executedActions == 1)
        #expect(await client.recordedRequests().isEmpty, "本地快速路径命中时不应请求模型")
        #expect(await executor.recordedActions() == [
            .tap(x: 640, y: 720, button: .left, count: 1),
        ])
    }

    @Test("本地快速路径仍经过策略确认：点击「删除」需用户允许，拒绝后不执行")
    func localFastPathDangerousClickStillConfirms() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1)])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.deny])
        let client = ReplayModelClient(scriptedJSON: [doneJSON("不应调用模型")])
        let provider = StaticWindowElementProvider(list: [p0Element("删除", x: 500, y: 500)])
        let engine = LoopEngine(frameSource: frames, executor: executor, elementProvider: provider)

        let outcome = await engine.run(
            runID: "run-local-delete",
            instruction: "点击删除",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(await approver.requestedCount() == 1, "危险控件仍应请求确认")
        #expect(await executor.recordedActions().isEmpty)
        #expect(await client.recordedRequests().isEmpty)
        if case .cancelled(let reason) = outcome.status {
            #expect(reason.contains("第 1 个动作"))
            #expect(reason.contains("点击 (500, 500)"))
        } else {
            Issue.record("拒绝危险动作后应停止，实际：\(outcome.status)")
        }
    }

    @Test("关闭本地快速路径后走模型规划")
    func localFastPathCanBeDisabled() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1)])
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [doneJSON("模型完成")])
        let provider = StaticWindowElementProvider(list: [p0Element("下载", x: 640, y: 720)])
        let engine = LoopEngine(frameSource: frames, executor: executor, elementProvider: provider)

        let outcome = await engine.run(
            runID: "run-local-disabled",
            instruction: "点击下载",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, localFastPath: false),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "模型完成"))
        #expect(await client.recordedRequests().count == 1)
        #expect(await executor.recordedActions().isEmpty)
    }

    @Test("AX 清单为空时用 OCR 标签兜底：本地点击命中屏幕文字标签")
    func ocrFallbackFeedsLocalClick() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1)])
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [doneJSON("不应调用模型")])
        let provider = StaticWindowElementProvider(list: [])
        let recognizer = StaticTextRecognizer(list: [
            p0Element("下载", role: AXElementSummary.ocrRole, x: 300, y: 400),
        ])
        let engine = LoopEngine(
            frameSource: frames,
            executor: executor,
            elementProvider: provider,
            textRecognizer: recognizer
        )

        let outcome = await engine.run(
            runID: "run-ocr-click",
            instruction: "点击下载",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已点击「下载」。"))
        #expect(await client.recordedRequests().isEmpty)
        #expect(await executor.recordedActions() == [
            .tap(x: 300, y: 400, button: .left, count: 1),
        ])
    }

    @Test("AX 清单为空时 OCR 标签也进入模型提示词")
    func ocrFallbackFeedsPrompt() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1)])
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [doneJSON("完成")])
        let provider = StaticWindowElementProvider(list: [])
        let recognizer = StaticTextRecognizer(list: [
            p0Element("下载", role: AXElementSummary.ocrRole, x: 300, y: 400),
        ])
        let engine = LoopEngine(
            frameSource: frames,
            executor: executor,
            elementProvider: provider,
            textRecognizer: recognizer
        )

        let outcome = await engine.run(
            runID: "run-ocr-prompt",
            instruction: "打开网站搜索",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "完成"))
        let request = try #require(await client.recordedRequests().first)
        #expect(request.userText.contains("- #1 [OCR文本] \"下载\" @ (300, 400)（屏幕文字）"))
    }

    @Test("引用不存在的元素编号不执行：把原因反馈给模型后重新规划成功")
    func invalidElementReferenceFeedsBackAndContinues() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1)])
        let executor = RecordingExecutor()
        let provider = StaticWindowElementProvider(list: [
            p0Element("搜索", role: "AXTextField", x: 200, y: 100, input: true),
        ])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap_element","id":9}"#, note: "引用错误编号"),
            validPlanJSON(actions: #"{"op":"tap_element","id":1},{"op":"done"}"#, summary: "已点击"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor, elementProvider: provider)

        let outcome = await engine.run(
            runID: "run-invalid-element",
            instruction: "点击搜索框",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, localFastPath: false),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已点击"))
        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        #expect(requests[1].userText.contains("引用了不存在的元素 #9"))
        #expect(await executor.recordedActions() == [
            .tap(x: 200, y: 100, button: .left, count: 1),
        ])
    }

    @Test("批准后目标复核：等待确认期间控件移动则跳过执行并把原因反馈给模型")
    func postApprovalTargetRecheckFailureSkipsExecution() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0x11, 0xD9])),
            testFrame(sequence: 2, imageData: Data([0xFF, 0xD8, 0xFF, 0x12, 0xD9])),
            testFrame(sequence: 3, imageData: Data([0xFF, 0xD8, 0xFF, 0x13, 0xD9])),
        ])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce])
        let provider = ScriptedElementProvider([
            [p0Element("删除", x: 500, y: 500)],
            [p0Element("删除", x: 900, y: 900)],
            [p0Element("删除", x: 900, y: 900)],
        ])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap_element","id":1},{"op":"done"}"#, summary: "已删除"),
            validPlanJSON(actions: #"{"op":"done"}"#, summary: "已重新观察"),
        ])
        let trace = MemoryTraceSink()
        let engine = LoopEngine(
            frameSource: frames,
            executor: executor,
            trace: trace,
            elementProvider: provider
        )

        let outcome = await engine.run(
            runID: "run-recheck-failed",
            instruction: "点击删除",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, localFastPath: false),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已重新观察"))
        #expect(await approver.requestedCount() == 1)
        #expect(await executor.recordedActions().isEmpty, "目标已移动时不应执行原计划")
        #expect(await frames.recordedCaptureCount() == 3, "规划前、批准后复核、下一步规划各采一帧")
        #expect(await provider.recordedCallCount() == 3)
        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        #expect(requests[1].userText.contains("目标复核未通过"))
        #expect(requests[1].userText.contains("已移动、消失或所在对话框已变化"))
        let records = await trace.recordedRecords()
        #expect(records.contains { $0.kind == .phase && $0.detail == "target_recheck=failed" })
    }
}
