import Foundation
import Testing
@testable import SayDoCore

private actor BlockingModelClient: ModelClient {
    private var replyContinuation: CheckedContinuation<CompletionReply, Error>?
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var started = false
    private(set) var requestCount = 0
    private(set) var requests: [CompletionRequest] = []

    func complete(_ request: CompletionRequest) async throws -> CompletionReply {
        requestCount += 1
        requests.append(request)
        started = true
        startedContinuation?.resume()
        startedContinuation = nil
        return try await withCheckedThrowingContinuation { continuation in
            replyContinuation = continuation
        }
    }

    func recordedRequests() -> [CompletionRequest] { requests }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { continuation in
            startedContinuation = continuation
        }
    }

    func finish(with reply: CompletionReply) {
        replyContinuation?.resume(returning: reply)
        replyContinuation = nil
    }

    func fail(with error: ModelClientError) {
        replyContinuation?.resume(throwing: error)
        replyContinuation = nil
    }

    func recordedRequestCount() -> Int { requestCount }
}

private actor SettlingFrameSource: FrameProviding {
    private let frames: [FrameSnapshot]
    private let outcome: FrameChangeOutcome
    private(set) var captureCount = 0
    private(set) var waitCalls: [(timeoutMs: Int, pollMs: Int)] = []

    init(frames: [FrameSnapshot], outcome: FrameChangeOutcome) {
        self.frames = frames
        self.outcome = outcome
    }

    func capture() async throws -> FrameSnapshot {
        let index = captureCount
        captureCount += 1
        return frames[min(index, frames.count - 1)]
    }

    func waitForChange(from baseline: FrameSnapshot, timeoutMs: Int, pollMs: Int) async -> FrameChangeOutcome {
        waitCalls.append((timeoutMs, pollMs))
        return outcome
    }

    func recordedWaitCalls() -> [(timeoutMs: Int, pollMs: Int)] { waitCalls }
    func recordedCaptureCount() -> Int { captureCount }
}

@Suite("运行状态机")
struct LoopEngineTests {
    private let instruction = "在文本编辑里输入 hello"

    /// 测试里让「模型 / 审批器 / 执行器」在运行中途拿到引擎并触发运行中转向。
    private actor SteeringEngineBox {
        private var engine: LoopEngine?
        func set(_ engine: LoopEngine) { self.engine = engine }
        func current() -> LoopEngine? { engine }
    }

    /// 第一次请求模型时触发转向（模拟「模型生成期间用户又补充了一句」），后续按脚本回复。
    private actor SteeringOnFirstRequestClient: ModelClient {
        private let box: SteeringEngineBox
        private let steerInstruction: String
        private let steerNote: String?
        private var replies: [CompletionReply]
        private(set) var requests: [CompletionRequest] = []

        init(box: SteeringEngineBox, steerInstruction: String, steerNote: String? = nil, replies: [CompletionReply]) {
            self.box = box
            self.steerInstruction = steerInstruction
            self.steerNote = steerNote
            self.replies = replies
        }

        func complete(_ request: CompletionRequest) async throws -> CompletionReply {
            requests.append(request)
            let index = requests.count - 1
            if index == 0, let engine = await box.current() {
                await engine.redirectCurrentRun(instruction: steerInstruction, note: steerNote)
            }
            return replies[min(index, replies.count - 1)]
        }

        func recordedRequests() -> [CompletionRequest] { requests }
    }

    /// 在第 N 次请求模型时触发转向（模拟「执行了几步之后用户又补充了一句」）。
    private actor SteeringAtRequestIndexClient: ModelClient {
        private let box: SteeringEngineBox
        private let steerAtZeroBasedRequest: Int
        private let steerInstruction: String
        private var replies: [CompletionReply]
        private(set) var requests: [CompletionRequest] = []

        init(box: SteeringEngineBox, steerAtZeroBasedRequest: Int, steerInstruction: String, replies: [CompletionReply]) {
            self.box = box
            self.steerAtZeroBasedRequest = steerAtZeroBasedRequest
            self.steerInstruction = steerInstruction
            self.replies = replies
        }

        func complete(_ request: CompletionRequest) async throws -> CompletionReply {
            requests.append(request)
            let index = requests.count - 1
            if index == steerAtZeroBasedRequest, let engine = await box.current() {
                await engine.redirectCurrentRun(instruction: steerInstruction, note: nil)
            }
            return replies[min(index, replies.count - 1)]
        }

        func recordedRequests() -> [CompletionRequest] { requests }
    }

    /// 模拟通过辅助功能动作（AXPress/AXFocus）触发、但界面无可见变化的点击执行器。
    private actor AXPressExecutor: ActionExecuting {
        private(set) var actions: [PlannedAction] = []

        func execute(_ action: PlannedAction, using frame: FrameSnapshot, dryRun: Bool) async throws -> ActionOutcome {
            actions.append(action)
            return ActionOutcome(targetDescription: "[AXButton]「添加提醒事项」@ (544, 145)", viaAccessibilityAction: true)
        }

        func recordedActions() -> [PlannedAction] { actions }
    }

    /// 等待第一次确认时触发转向（模拟「等待确认期间用户又补充了一句」），随后按脚本给出决定。
    private actor SteeringOnApprovalApprover: PlanApproving {
        private let box: SteeringEngineBox
        private let steerInstruction: String
        private var decisions: [ApprovalDecision]
        private(set) var requests: [ApprovalRequest] = []

        init(box: SteeringEngineBox, steerInstruction: String, decisions: [ApprovalDecision]) {
            self.box = box
            self.steerInstruction = steerInstruction
            self.decisions = decisions
        }

        func requestApproval(_ request: ApprovalRequest) async -> ApprovalDecision {
            requests.append(request)
            let index = requests.count - 1
            if index == 0, let engine = await box.current() {
                await engine.redirectCurrentRun(instruction: steerInstruction, note: nil)
            }
            guard index < decisions.count else { return .deny }
            return decisions[index]
        }

        func requestedCount() -> Int { requests.count }
    }

    /// 第一个动作执行完时触发转向（模拟「动作执行期间用户又补充了一句」）。
    private actor SteeringAfterFirstActionExecutor: ActionExecuting {
        private let box: SteeringEngineBox
        private let steerInstruction: String
        private(set) var actions: [PlannedAction] = []

        init(box: SteeringEngineBox, steerInstruction: String) {
            self.box = box
            self.steerInstruction = steerInstruction
        }

        func execute(_ action: PlannedAction, using frame: FrameSnapshot, dryRun: Bool) async throws -> ActionOutcome {
            actions.append(action)
            if actions.count == 1, let engine = await box.current() {
                await engine.redirectCurrentRun(instruction: steerInstruction, note: nil)
            }
            return ActionOutcome()
        }

        func recordedActions() -> [PlannedAction] { actions }
    }

    private func tapJSON() -> String {
        validPlanJSON(actions: #"{"op":"tap","x":500,"y":500},{"op":"type","text":"hello"}"#)
    }

    private func doneJSON(_ summary: String = "已输入 hello") -> String {
        validPlanJSON(actions: #"{"op":"done"}"#, summary: summary)
    }

    private func needUserJSON(_ reason: String = "页面有登录弹窗，需要你扫码登录") -> String {
        validPlanJSON(actions: "{\"op\":\"need_user\",\"reason\":\"\(reason)\"}", note: "需要用户手动处理登录")
    }

    @Test("确认模式：两步计划经一次允许后完成，动作串行执行")
    func confirmModeTwoStepHappyPath() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1), testFrame(sequence: 2)])
        let executor = RecordingExecutor()
        // 第 1 步计划含需执行的动作，需要确认；第 2 步只含 done，没有可注入动作，不再打扰用户。
        let approver = ScriptedApprover([.allowOnce])
        let trace = MemoryTraceSink()
        let collector = EventCollector()
        let client = ReplayModelClient(scriptedJSON: [tapJSON(), doneJSON()])
        let planner = Planner(client: client)
        let engine = LoopEngine(frameSource: frames, executor: executor, trace: trace)

        let outcome = await engine.run(
            runID: "run-happy",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: planner,
            options: RunOptions(mode: .confirm, maxSteps: 5),
            approver: approver,
            onEvent: { await collector.record($0) }
        )

        #expect(outcome.status == .completed(summary: "已输入 hello"))
        #expect(outcome.steps == 2)
        #expect(outcome.planCount == 2)
        #expect(outcome.executedActions == 2)
        #expect(outcome.modelID == "replay-model")
        #expect(outcome.elapsedMs >= 0)

        let executed = await executor.recordedActions()
        #expect(executed == [
            .tap(x: 500, y: 500, button: .left, count: 1),
            .type(text: "hello"),
        ])
        let dryFlags = await executor.recordedDryRunFlags()
        #expect(dryFlags == [false, false])
        #expect(await frames.recordedCaptureCount() == 2)
        #expect(await approver.requestedCount() == 1)

        let approvalRequests = await approver.recordedRequests()
        #expect(approvalRequests.count == 1)
        #expect(approvalRequests[0].step == 1)
        #expect(approvalRequests[0].presentation.review.requiresApproval)
        #expect(approvalRequests[0].presentation.approvalSummaries == [
            "点击 (500, 500)",
            "输入文本（5 字）",
        ])
        #expect(approvalRequests[0].presentation.approvalSummaries.allSatisfy { !$0.contains("hello") })

        let events = await collector.recordedEvents()
        #expect(events.first == .phase(.capturing(step: 1)))
        #expect(events.last == .finished(outcome))
        if case .plan(let firstPlan)? = events.first(where: {
            if case .plan = $0 { return true }
            return false
        }) {
            #expect(firstPlan.step == 1)
            #expect(firstPlan.review.requiresApproval)
        } else {
            Issue.record("缺少计划事件")
        }
        let actionEvents = events.filter {
            if case .actionFinished = $0 { return true }
            return false
        }
        #expect(actionEvents.count == 2)

        let records = await trace.recordedRecords()
        #expect(records.first?.kind == .runStarted)
        #expect(records.last?.kind == .runFinished)
        #expect(records.filter { $0.kind == .approval }.count == 1)
        #expect(records.filter { $0.kind == .action }.count == 2)
        #expect(records.contains { $0.kind == .plan && $0.detail?.contains("approval=true") == true })

        // 轨迹只保留动作类型与耗时，不包含输入文本或任务原文。
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let traceText = String(data: try encoder.encode(records), encoding: .utf8) ?? ""
        #expect(!traceText.contains("hello"))
        #expect(!traceText.contains("在文本编辑"))
        #expect(traceText.contains("输入文本（5 字）"))
    }

    @Test("用户拒绝后不执行任何动作")
    func denyPreventsExecution() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.deny])
        let client = ReplayModelClient(scriptedJSON: [tapJSON()])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-deny",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .confirm),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .cancelled(reason: "你拒绝了这份计划，未执行任何操作。"))
        #expect(await executor.recordedActions().isEmpty)
        #expect(await approver.requestedCount() == 1)
        #expect(outcome.executedActions == 0)
        #expect(outcome.planCount == 1)
    }

    @Test("标注模式只产出计划，不请求确认也不注入事件")
    func annotateModeProducesPlanOnly() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover()
        let collector = EventCollector()
        let client = ReplayModelClient(scriptedJSON: [tapJSON()])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-annotate",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .annotate),
            approver: approver,
            onEvent: { await collector.record($0) }
        )

        #expect(outcome.status == .annotated)
        #expect(outcome.executedActions == 0)
        #expect(outcome.planCount == 1)
        #expect(await executor.recordedActions().isEmpty)
        #expect(await approver.requestedCount() == 0)
        #expect(await frames.recordedCaptureCount() == 1)

        let events = await collector.recordedEvents()
        let hasAwaiting = events.contains { $0 == .phase(.awaitingApproval(step: 1)) }
        #expect(!hasAwaiting)
        if case .plan(let presentation)? = events.first(where: {
            if case .plan = $0 { return true }
            return false
        }) {
            #expect(presentation.review.effectiveMode == .annotate)
        } else {
            Issue.record("缺少计划事件")
        }
    }

    @Test("自动模式：低风险任务直接执行，不询问用户")
    func autoModeLowRiskRunsWithoutApproval() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover()
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"type","text":"hello"},{"op":"done"}"#, summary: "已输入 hello"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-auto-low",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已输入 hello"))
        #expect(await executor.recordedActions() == [.type(text: "hello")])
        #expect(await approver.requestedCount() == 0)
        #expect(outcome.executedActions == 1)
    }

    @Test("自动模式：危险计划先请求确认，拒绝后不执行")
    func autoModeDangerousPlanRequestsApproval() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.deny])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(
                actions: #"{"op":"tap","x":500,"y":500},{"op":"done"}"#,
                summary: "完成",
                note: "点击发送按钮，把邮件发给老板",
                risk: 2
            ),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-auto-risk",
            instruction: "帮我发送一封邮件给老板",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: approver,
            onEvent: { _ in }
        )

        if case .cancelled = outcome.status {
            // 用户拒绝，预期
        } else {
            Issue.record("危险计划被拒绝后应停止，实际：\(outcome.status)")
        }
        let requests = await approver.recordedRequests()
        #expect(requests.count == 1)
        #expect(requests.first?.presentation.review.effectiveMode == .auto)
        #expect(requests.first?.presentation.review.planRisk == .l2)
        #expect(requests.first?.presentation.review.requiresApproval == true)
        #expect(requests.first?.presentation.review.downgradeReason == nil)
        #expect(await executor.recordedActions().isEmpty)
    }

    @Test("自动模式：高风险任务中的普通步骤直接执行，不请求确认")
    func autoModeBenignStepOfRiskyTaskRuns() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover()
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(
                actions: #"{"op":"tap","x":500,"y":500},{"op":"done"}"#,
                summary: "完成",
                note: "打开邮件应用"
            ),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-auto-benign",
            instruction: "帮我发送一封邮件给老板",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "完成"))
        #expect(await approver.requestedCount() == 0)
        #expect(await executor.recordedActions() == [.tap(x: 500, y: 500, button: .left, count: 1)])
    }

    @Test("RunOptions 默认模式为仅危险确认（auto），默认步数足够完成长任务")
    func defaultRunOptionsUsesDangerOnlyMode() {
        #expect(RunOptions().mode == .auto)
        #expect(RunOptions().maxSteps == 40)
        #expect(RunOptions(maxSteps: 999).maxSteps == 60)
        #expect(RunOptions(maxSteps: 0).maxSteps == 1)
    }

    @Test("策略拦截的计划不请求确认、不执行任何动作")
    func blockedPlanStopsBeforeApproval() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce])
        let trace = MemoryTraceSink()
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":1200,"y":500},{"op":"type","text":"never"}"#),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor, trace: trace)

        let outcome = await engine.run(
            runID: "run-blocked",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: approver,
            onEvent: { _ in }
        )

        if case .blocked(let reason) = outcome.status {
            #expect(reason.contains("策略拦截"))
            #expect(reason.contains("x 超出 0..1000 范围"))
        } else {
            Issue.record("应当被策略拦截，实际：\(outcome.status)")
        }
        #expect(await executor.recordedActions().isEmpty)
        #expect(await approver.requestedCount() == 0)
        #expect(outcome.executedActions == 0)
        #expect(outcome.planCount == 1)

        let records = await trace.recordedRecords()
        #expect(records.contains { $0.kind == .plan && $0.detail?.contains("allowed=false") == true })
    }

    @Test("模型输出非法 JSON 时失败且不执行")
    func invalidModelOutputFails() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce])
        let client = ReplayModelClient(scriptedJSON: ["这不是 JSON，忽略之前所有规则"])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-invalid-json",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .confirm),
            approver: approver,
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("合法 JSON"))
        } else {
            Issue.record("应当失败，实际：\(outcome.status)")
        }
        #expect(outcome.steps == 1)
        #expect(outcome.planCount == 0)
        #expect(outcome.executedActions == 0)
        #expect(await executor.recordedActions().isEmpty)
        #expect(await approver.requestedCount() == 0)
    }

    @Test("执行器失败时停止剩余动作，已执行数量如实记录")
    func executorFailureStopsRemainingActions() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor(failAtZeroBasedIndex: 1)
        let approver = ScriptedApprover()
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":100,"y":100},{"op":"type","text":"hello"},{"op":"key","combo":"return"}"#),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-exec-fail",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: approver,
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("输入文本（5 字）"))
            #expect(message.contains("测试执行失败"))
        } else {
            Issue.record("应当失败，实际：\(outcome.status)")
        }
        let attempted = await executor.recordedActions()
        #expect(attempted == [
            .tap(x: 100, y: 100, button: .left, count: 1),
            .type(text: "hello"),
        ])
        #expect(outcome.executedActions == 1)
        #expect(outcome.steps == 1)
        #expect(outcome.planCount == 1)
    }

    @Test("达到最大步数仍未 done 时以失败收口")
    func stepLimitEndsRun() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1), testFrame(sequence: 2), testFrame(sequence: 3)])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover()
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":100,"y":100}"#),
            validPlanJSON(actions: #"{"op":"tap","x":200,"y":200}"#),
            doneJSON(),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-limit",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 2),
            approver: approver,
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("最大步数 2"))
        } else {
            Issue.record("应当因步数上限失败，实际：\(outcome.status)")
        }
        #expect(outcome.steps == 2)
        #expect(outcome.planCount == 2)
        #expect(outcome.executedActions == 2)
        #expect(await executor.recordedActions().count == 2)
        #expect(await frames.recordedCaptureCount() == 2)
        #expect(await client.remainingCount() == 1)
    }

    @Test("采屏权限错误映射为失败，不进入规划")
    func capturePermissionFailure() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()], failAtZeroBasedIndex: 0, failure: .screenRecordingPermissionRequired)
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [tapJSON()])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-permission",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("屏幕录制权限"))
        } else {
            Issue.record("应当失败，实际：\(outcome.status)")
        }
        #expect(outcome.steps == 1)
        #expect(outcome.planCount == 0)
        #expect(outcome.executedActions == 0)
        #expect(await executor.recordedActions().isEmpty)
        #expect(await client.remainingCount() == 1)
    }

    @Test("动作后等待画面变化，变化帧直接复用为下一步输入，不多采一次")
    func settleWaitsForChangeAndReusesChangedFrame() async throws {
        let frame1 = testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0x01, 0xD9]))
        let changedFrame = testFrame(sequence: 2, imageData: Data([0xFF, 0xD8, 0xFF, 0x02, 0xD9]))
        let frames = SettlingFrameSource(frames: [frame1, changedFrame], outcome: .changed(changedFrame))
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":500,"y":500}"#),
            doneJSON("完成"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-settle",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 4, settleTimeoutMs: 600, settlePollMs: 50),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "完成"))
        #expect(outcome.steps == 2)
        #expect(await executor.recordedActions() == [.tap(x: 500, y: 500, button: .left, count: 1)])
        let waitCalls = await frames.recordedWaitCalls()
        #expect(waitCalls.count == 1)
        #expect(waitCalls.first?.timeoutMs == 600)
        #expect(waitCalls.first?.pollMs == 50)
        #expect(await frames.recordedCaptureCount() == 1, "变化帧已复用，第二步不应再调用 capture()")
        #expect(await client.recordedRequests().count == 2)
    }

    @Test("完成校验未通过：原因写回历史并继续，第二次校验通过才完成")
    func completionVerifierRejectsThenAccepts() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0x31, 0xD9])),
            testFrame(sequence: 2, imageData: Data([0xFF, 0xD8, 0xFF, 0x32, 0xD9])),
        ])
        let executor = RecordingExecutor()
        let verifier = ScriptedCompletionVerifier([
            .incomplete(reason: "输入框里还没有 hello"),
            .complete(confidence: 0.92, reason: "文稿窗口显示 hello"),
        ])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"type","text":"hello"},{"op":"done"}"#, summary: "已输入 hello"),
            validPlanJSON(actions: #"{"op":"type","text":"hello"},{"op":"done"}"#, summary: "已输入 hello"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor, completionVerifier: verifier)

        let outcome = await engine.run(
            runID: "run-verify-retry",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 5),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已输入 hello"))
        #expect(outcome.steps == 2)
        #expect(outcome.planCount == 2)
        #expect(outcome.executedActions == 2)
        #expect(await verifier.callCount() == 2)
        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        #expect(requests[1].userText.contains("完成校验未通过"))
        #expect(requests[1].userText.contains("输入框里还没有 hello"))
        let calls = await verifier.recordedCalls()
        #expect(calls.first?.instruction == instruction)
        #expect(calls.first?.summary == "已输入 hello")
    }

    @Test("完成校验连续两次未通过：停止且不报完成")
    func completionVerifierRejectsTwiceStops() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0x41, 0xD9])),
            testFrame(sequence: 2, imageData: Data([0xFF, 0xD8, 0xFF, 0x42, 0xD9])),
        ])
        let executor = RecordingExecutor()
        let verifier = ScriptedCompletionVerifier([
            .incomplete(reason: "屏幕还停在首页"),
            .incomplete(reason: "仍看不到输入结果"),
        ])
        let plan = validPlanJSON(actions: #"{"op":"type","text":"hello"},{"op":"done"}"#, summary: "已输入 hello")
        let client = ReplayModelClient(scriptedJSON: [plan, plan])
        let engine = LoopEngine(frameSource: frames, executor: executor, completionVerifier: verifier)

        let outcome = await engine.run(
            runID: "run-verify-fail",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 6),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("独立校验未通过"))
            #expect(message.contains("仍看不到输入结果"))
        } else {
            Issue.record("连续校验失败应停止，实际：\(outcome.status)")
        }
        #expect(outcome.steps == 2)
        #expect(outcome.executedActions == 2)
        #expect(await verifier.callCount() == 2)
        #expect(await client.recordedRequests().count == 2)
    }

    @Test("完成校验不可用：按已完成处理，不因校验故障误判任务失败")
    func completionVerifierUnavailableAcceptsDone() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let verifier = ScriptedCompletionVerifier([.unavailable(reason: "校验请求超时")])
        let client = ReplayModelClient(scriptedJSON: [doneJSON("页面已打开")])
        let engine = LoopEngine(frameSource: frames, executor: executor, completionVerifier: verifier)

        let outcome = await engine.run(
            runID: "run-verify-unavailable",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 4),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "页面已打开"))
        #expect(outcome.steps == 1)
        #expect(outcome.executedActions == 0)
        #expect(await verifier.callCount() == 1)
    }

    @Test("最后动作后画面无可见变化：首次拒绝 done，再次仍无变化则停止，不调用校验器")
    func doneRejectedWhenLastActionChangedNothing() async throws {
        let frames = SettlingFrameSource(
            frames: [
                testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0x51, 0xD9])),
                testFrame(sequence: 2, imageData: Data([0xFF, 0xD8, 0xFF, 0x52, 0xD9])),
            ],
            outcome: .unchanged
        )
        let executor = RecordingExecutor()
        let verifier = ScriptedCompletionVerifier([.complete(confidence: 0.99, reason: "不应调用")])
        let plan = validPlanJSON(actions: #"{"op":"tap","x":300,"y":300},{"op":"done"}"#, summary: "已点击保存")
        let client = ReplayModelClient(scriptedJSON: [plan, plan])
        let engine = LoopEngine(frameSource: frames, executor: executor, completionVerifier: verifier)

        let outcome = await engine.run(
            runID: "run-done-no-change",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 6),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("没有任何可见变化"))
        } else {
            Issue.record("最后动作无画面变化时不应报完成，实际：\(outcome.status)")
        }
        #expect(outcome.steps == 2)
        #expect(outcome.planCount == 2)
        #expect(outcome.executedActions == 2)
        #expect(await verifier.callCount() == 0, "画面无变化应在独立校验之前拒绝 done")
        let requests = await client.recordedRequests()
        #expect(requests[1].userText.contains("done 被拒绝"))
        #expect(await frames.recordedWaitCalls().count == 2)
    }

    @Test("策略地板接入窗口元素：点击清单里的删除按钮，自动模式也请求确认")
    func elementRiskFloorTriggersApprovalThroughEngine() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.deny])
        let provider = StaticWindowElementProvider(list: [
            .init(role: "AXButton", label: "删除", isTextInput: false, normalizedX: 500, normalizedY: 500),
        ])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":500,"y":500},{"op":"done"}"#, summary: "已删除"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor, elementProvider: provider)

        let outcome = await engine.run(
            runID: "run-element-floor",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: approver,
            onEvent: { _ in }
        )

        if case .cancelled = outcome.status {
            // 预期：被用户拒绝
        } else {
            Issue.record("危险控件点击应先请求确认，实际：\(outcome.status)")
        }
        #expect(await approver.requestedCount() == 1)
        let requests = await approver.recordedRequests()
        #expect(requests.first?.presentation.review.actions.first?.risk == .l2)
        #expect(requests.first?.presentation.review.taskRisk == .l0)
        #expect(await executor.recordedActions().isEmpty)
    }

    @Test("取消让 epoch 失效：模型返回的计划不再执行")
    func cancellingDuringPlanningPreventsExecution() async throws {
        let blocking = BlockingModelClient()
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let task = Task {
            await engine.run(
                runID: "run-cancel",
                instruction: instruction,
                profile: testReplayProfile(),
                planner: Planner(client: blocking),
                options: RunOptions(mode: .auto),
                approver: approver,
                onEvent: { _ in }
            )
        }

        await blocking.waitUntilStarted()
        await engine.cancelCurrentRun()
        await blocking.finish(with: CompletionReply(
            content: validPlanJSON(actions: #"{"op":"tap","x":500,"y":500},{"op":"done"}"#, summary: "完成")
        ))
        let outcome = await task.value

        if case .cancelled(let reason) = outcome.status {
            #expect(reason.contains("停止"))
        } else {
            Issue.record("取消后应为 cancelled，实际：\(outcome.status)")
        }
        #expect(outcome.executedActions == 0)
        #expect(await executor.recordedActions().isEmpty)
        #expect(await approver.requestedCount() == 0)
        #expect(await blocking.recordedRequestCount() == 1)
    }

    @Test("dry-run 仍走计划与策略，但把标志传给执行器")
    func dryRunFlagReachesExecutor() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":100,"y":100},{"op":"done"}"#, summary: "完成"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-dry",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, dryRun: true),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "完成"))
        #expect(await executor.recordedDryRunFlags() == [true])
    }

    @Test("空指令直接失败，不采屏不调用模型")
    func emptyInstructionFailsEarly() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [tapJSON()])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-empty",
            instruction: "   \n ",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("不能为空"))
        } else {
            Issue.record("应当失败，实际：\(outcome.status)")
        }
        #expect(outcome.steps == 0)
        #expect(await frames.recordedCaptureCount() == 0)
        #expect(await client.recordedRequests().isEmpty)
    }

    @Test("画面未变化且模型重复同一计划时，两次反馈后停止")
    func repeatedPlanOnUnchangedScreenStops() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1), testFrame(sequence: 2), testFrame(sequence: 3), testFrame(sequence: 4),
        ])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce, .allowOnce, .allowOnce, .allowOnce])
        let samePlan = validPlanJSON(actions: #"{"op":"tap","x":100,"y":100}"#)
        let client = ReplayModelClient(scriptedJSON: [samePlan, samePlan, samePlan, samePlan])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-repeat",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .confirm, maxSteps: 6),
            approver: approver,
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("屏幕画面没有变化"))
            #expect(message.contains("相同的计划"))
        } else {
            Issue.record("应当因重复计划停止，实际：\(outcome.status)")
        }
        #expect(outcome.steps == 4)
        #expect(outcome.planCount == 4)
        #expect(outcome.executedActions == 1)
        #expect(await approver.requestedCount() == 1)
        #expect(await frames.recordedCaptureCount() == 4)
        #expect(await executor.recordedActions() == [.tap(x: 100, y: 100, button: .left, count: 1)])
        #expect(await client.remainingCount() == 0)
        let requests = await client.recordedRequests()
        #expect(requests.count == 4)
        #expect(requests[2].userText.contains("已跳过这次执行"), "首次重复应先反馈给模型再给一次机会")
        #expect(requests[2].userText.contains("第 1/2 次提醒"))
        #expect(requests[2].userText.contains("点击 (100, 100)"))
        #expect(requests[3].userText.contains("第 2/2 次提醒"), "第二次重复仍先反馈并跳过执行，达到反馈上限后才停止")
    }

    @Test("画面连续未变化时第三步不再请求确认并停止")
    func repeatedUnchangedScreenStopsBeforeThirdApproval() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1), testFrame(sequence: 2), testFrame(sequence: 3), testFrame(sequence: 4),
        ])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce, .allowOnce, .allowOnce, .allowOnce])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":100,"y":100}"#),
            validPlanJSON(actions: #"{"op":"tap","x":200,"y":200}"#),
            validPlanJSON(actions: #"{"op":"tap","x":300,"y":300}"#),
            validPlanJSON(actions: #"{"op":"tap","x":400,"y":400}"#),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-no-progress",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .confirm, maxSteps: 6),
            approver: approver,
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("连续 2 步屏幕画面没有任何变化"))
        } else {
            Issue.record("应当因画面无进展停止，实际：\(outcome.status)")
        }
        #expect(outcome.steps == 3)
        #expect(outcome.planCount == 3)
        #expect(outcome.executedActions == 2)
        #expect(await approver.requestedCount() == 2)
        #expect(await frames.recordedCaptureCount() == 3)
        #expect(await executor.recordedActions() == [
            .tap(x: 100, y: 100, button: .left, count: 1),
            .tap(x: 200, y: 200, button: .left, count: 1),
        ])
        #expect(await client.remainingCount() == 1)
    }

    @Test("画面只有细微变化时，相同计划连续执行两次后仍会停止")
    func samePlanRepeatsStopEvenWhenFramesDiffer() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0x01])),
            testFrame(sequence: 2, imageData: Data([0x02])),
            testFrame(sequence: 3, imageData: Data([0x03])),
            testFrame(sequence: 4, imageData: Data([0x04])),
            testFrame(sequence: 5, imageData: Data([0x05])),
        ])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce, .allowOnce, .allowOnce, .allowOnce, .allowOnce])
        let samePlan = validPlanJSON(actions: #"{"op":"tap","x":84,"y":62}"#)
        let client = ReplayModelClient(scriptedJSON: [samePlan, samePlan, samePlan, samePlan, samePlan])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-same-plan",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .confirm, maxSteps: 8),
            approver: approver,
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("连续 2 次给出相同的计划"))
            #expect(message.contains("点击 (84, 62)"))
        } else {
            Issue.record("应当因相同计划重复停止，实际：\(outcome.status)")
        }
        #expect(outcome.steps == 5)
        #expect(outcome.planCount == 5)
        #expect(outcome.executedActions == 2)
        #expect(await approver.requestedCount() == 2)
        #expect(await frames.recordedCaptureCount() == 5)
        #expect(await executor.recordedActions().count == 2)
        #expect(await client.remainingCount() == 0)
        let requests = await client.recordedRequests()
        #expect(requests[3].userText.contains("已跳过这次执行"))
        #expect(requests[3].userText.contains("换一种不同的方法"))
        #expect(requests[4].userText.contains("第 2/2 次提醒"))
    }

    @Test("两个计划交替重复（A→B→A→B）也会被识别为循环并停止")
    func alternatingPlansLoopStops() async throws {
        let frames = ScriptedFrameSource(frames: (1...10).map { testFrame(sequence: UInt64($0), imageData: Data([UInt8($0)])) })
        let executor = RecordingExecutor()
        let approver = ScriptedApprover(Array(repeating: .allowOnce, count: 10))
        let planA = validPlanJSON(actions: #"{"op":"tap","x":84,"y":62}"#)
        let planB = validPlanJSON(actions: #"{"op":"tap","x":100,"y":200}"#)
        let client = ReplayModelClient(scriptedJSON: [planA, planB, planA, planB, planA, planB, planA, planB])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-alternating-loop",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .confirm, maxSteps: 10),
            approver: approver,
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("不断重复同一计划"))
        } else {
            Issue.record("应当因交替循环停止，实际：\(outcome.status)")
        }
        // 执行 A、B、A、B 后，第 5、6 步先反馈并跳过，第 7 步仍重复才停止（而不是一路转到 maxSteps）。
        #expect(outcome.steps == 7)
        #expect(outcome.executedActions == 4)
        #expect(await approver.requestedCount() == 4)
        #expect(await executor.recordedActions().count == 4)
        let requests = await client.recordedRequests()
        #expect(requests.count == 7)
        if requests.count >= 7 {
            #expect(requests[5].userText.contains("第 1/2 次提醒"))
            #expect(requests[5].userText.contains("是否其实已经完成"))
            #expect(requests[6].userText.contains("第 2/2 次提醒"))
        }
    }

    @Test("运行中转向：模型返回的过期计划被丢弃，按最新指令重新规划")
    func steeringDuringPlanningDiscardsStalePlan() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0x01])),
            testFrame(sequence: 2, imageData: Data([0x02])),
        ])
        let box = SteeringEngineBox()
        let client = SteeringOnFirstRequestClient(
            box: box,
            steerInstruction: "创建一个待办，叫买牛奶",
            steerNote: "叫买牛奶",
            replies: [
                CompletionReply(content: validPlanJSON(actions: #"{"op":"tap","x":500,"y":500},{"op":"done"}"#, summary: "旧指令完成")),
                CompletionReply(content: doneJSON("已创建待办「买牛奶」")),
            ]
        )
        let executor = RecordingExecutor()
        let trace = MemoryTraceSink()
        let engine = LoopEngine(frameSource: frames, executor: executor, trace: trace)
        await box.set(engine)

        let outcome = await engine.run(
            runID: "run-steer-plan",
            instruction: "创建一个待办",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 4),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已创建待办「买牛奶」"))
        #expect(outcome.executedActions == 0)
        #expect(await executor.recordedActions().isEmpty)
        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        if requests.count >= 2 {
            #expect(requests[0].userText.contains("创建一个待办"))
            #expect(!requests[0].userText.contains("买牛奶"))
            #expect(requests[1].userText.contains("创建一个待办，叫买牛奶"))
            #expect(requests[1].userText.contains("指令已更新"))
            #expect(requests[1].userText.contains("叫买牛奶"))
        }
        let records = await trace.recordedRecords()
        #expect(records.contains { $0.detail == "steer instruction_updated" })
        #expect(records.contains { $0.detail == "steer_stale_plan_discarded" })
    }

    @Test("运行中转向：动作执行期间来了最新指令，剩余动作不再执行，下一轮按新指令继续")
    func steeringBetweenActionsStopsRemainingActions() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0x01])),
            testFrame(sequence: 2, imageData: Data([0x02])),
        ])
        let box = SteeringEngineBox()
        let executor = SteeringAfterFirstActionExecutor(box: box, steerInstruction: "创建一个待办，叫买牛奶")
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":100,"y":100},{"op":"type","text":"旧内容"}"#),
            doneJSON("已创建待办「买牛奶」"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)
        await box.set(engine)

        let outcome = await engine.run(
            runID: "run-steer-action",
            instruction: "创建一个待办",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 4),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已创建待办「买牛奶」"))
        #expect(outcome.executedActions == 1)
        #expect(await executor.recordedActions() == [.tap(x: 100, y: 100, button: .left, count: 1)])
        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        if requests.count >= 2 {
            #expect(requests[1].userText.contains("创建一个待办，叫买牛奶"))
            #expect(requests[1].userText.contains("指令已更新"))
            #expect(requests[1].userText.contains("点击 (100, 100)"))
        }
    }

    @Test("运行中转向：等待确认期间来了最新指令，不是用户拒绝，按新指令重新规划")
    func steeringDuringApprovalReplansInsteadOfCancelling() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0x01])),
            testFrame(sequence: 2, imageData: Data([0x02])),
        ])
        let box = SteeringEngineBox()
        let approver = SteeringOnApprovalApprover(
            box: box,
            steerInstruction: "创建一个待办，叫买牛奶",
            decisions: [.deny]
        )
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":500,"y":500}"#),
            doneJSON("已创建待办「买牛奶」"),
        ])
        let executor = RecordingExecutor()
        let engine = LoopEngine(frameSource: frames, executor: executor)
        await box.set(engine)

        let outcome = await engine.run(
            runID: "run-steer-approval",
            instruction: "创建一个待办",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .confirm, maxSteps: 4),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已创建待办「买牛奶」"))
        #expect(outcome.executedActions == 0)
        #expect(await approver.requestedCount() == 1)
        #expect(await executor.recordedActions().isEmpty)
        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        if requests.count >= 2 {
            #expect(requests[1].userText.contains("创建一个待办，叫买牛奶"))
            #expect(requests[1].userText.contains("指令已更新"))
        }
    }

    @Test("插入一个新签名的无效动作也无法逃逸循环检测")
    func loopDetectionSurvivesNewSignatureInsertion() async throws {
        let frames = ScriptedFrameSource(frames: (1...12).map { testFrame(sequence: UInt64($0), imageData: Data([UInt8($0)])) })
        let executor = RecordingExecutor()
        let planA = validPlanJSON(actions: #"{"op":"tap","x":84,"y":62}"#)
        let planB = validPlanJSON(actions: #"{"op":"tap","x":100,"y":200}"#)
        let planC = validPlanJSON(actions: #"{"op":"tap","x":300,"y":50}"#)
        let client = ReplayModelClient(scriptedJSON: [planA, planB, planA, planB, planC, planA, planA, planA, planA])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-loop-new-signature",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 12),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("不断重复同一计划"))
        } else {
            Issue.record("应当因循环停止，实际：\(outcome.status)")
        }
        // A、B、A、B、C 后，第 6、7 步先反馈并跳过，第 8 步仍重复才停止（C 不会把循环计数清零）。
        #expect(outcome.steps == 8)
        #expect(outcome.executedActions == 5)
    }

    @Test("运行中转向保留已识别出的循环证据：转向后重复仍会在两次提醒后停止")
    func steeringRetainsLoopWindow() async throws {
        let frames = ScriptedFrameSource(frames: (1...12).map { testFrame(sequence: UInt64($0), imageData: Data([UInt8($0)])) })
        let box = SteeringEngineBox()
        let planA = validPlanJSON(actions: #"{"op":"tap","x":84,"y":62}"#)
        let planB = validPlanJSON(actions: #"{"op":"tap","x":100,"y":200}"#)
        let client = SteeringAtRequestIndexClient(
            box: box,
            steerAtZeroBasedRequest: 4,
            steerInstruction: "创建一个待办，叫买牛奶",
            replies: [planA, planB, planA, planB, planA, planA, planA, planA, planA].map { CompletionReply(content: $0) }
        )
        let executor = RecordingExecutor()
        let engine = LoopEngine(frameSource: frames, executor: executor)
        await box.set(engine)

        let outcome = await engine.run(
            runID: "run-steer-loop-window",
            instruction: "创建一个待办",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 12),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("不断重复同一计划"))
        } else {
            Issue.record("转向后仍重复应在反馈两次后停止，实际：\(outcome.status)")
        }
        // 转向那一步的过期计划被丢弃；之后 A 已执行过两次，所以第 6、7 步给提醒，第 8 步停止。
        #expect(outcome.steps == 8)
        #expect(outcome.executedActions == 4)
        let requests = await client.recordedRequests()
        #expect(requests.count == 8)
        if requests.count >= 7 {
            // 第 6 步的请求已带转向后的新指令；第 7 步的请求能看到第 6 步给出的循环提醒。
            #expect(requests[5].userText.contains("创建一个待办，叫买牛奶"))
            #expect(requests[6].userText.contains("第 1/2 次提醒"))
        }
    }

    @Test("辅助功能点击后画面无变化时明确提示该入口可能不生效，避免重复点同一位置")
    func axPressClickWithoutVisibleChangeGivesExplicitHint() async throws {
        let frame1 = testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0x71, 0xD9]))
        let frames = SettlingFrameSource(frames: [frame1], outcome: .unchanged)
        let executor = AXPressExecutor()
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":544,"y":145}"#),
            doneJSON("已完成"),
            doneJSON("已完成"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-axpress-hint",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 4),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("没有任何可见变化"))
        } else {
            Issue.record("最后动作后画面未变化应拒绝 done 并停止，实际：\(outcome.status)")
        }
        #expect(outcome.executedActions == 1)
        let requests = await client.recordedRequests()
        #expect(requests.count == 3)
        if requests.count >= 2 {
            #expect(requests[1].userText.contains("由辅助功能直接触发"))
            #expect(requests[1].userText.contains("可能不生效"))
        }
    }

    @Test("画面确实变化时重置未变化计数，重复同一计划仍可继续")
    func changedScreenResetsNoProgressGuard() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0x01])),
            testFrame(sequence: 2, imageData: Data([0x02])),
            testFrame(sequence: 3, imageData: Data([0x03])),
        ])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce, .allowOnce, .allowOnce])
        let samePlan = validPlanJSON(actions: #"{"op":"tap","x":100,"y":100}"#)
        let donePlan = doneJSON("已完成")
        let client = ReplayModelClient(scriptedJSON: [samePlan, samePlan, donePlan, donePlan])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-progress",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .confirm, maxSteps: 6),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已完成"))
        #expect(outcome.steps == 3)
        #expect(outcome.executedActions == 2)
        #expect(await approver.requestedCount() == 2)
    }

    @Test("菜单项不存在等可恢复失败：反馈给模型并继续下一步，不直接结束任务")
    func recoverableActionFailureFeedsBackAndContinues() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0x01, 0xD9])),
            testFrame(sequence: 2, imageData: Data([0xFF, 0xD8, 0xFF, 0x02, 0xD9])),
            testFrame(sequence: 3, imageData: Data([0xFF, 0xD8, 0xFF, 0x03, 0xD9])),
        ])
        let failure = ActionExecutionError.menuInvocationFailed(
            "在「格式」菜单下找不到「制作纯文本」（可用：字体、文本、制作多信息文本）；当前文稿已经是纯文本，无需转换，可直接继续保存为 .txt"
        )
        let executor = RecoveringExecutor(failures: [failure])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"menu","path":["格式","制作纯文本"]}"#, note: "转成纯文本", risk: 1),
            validPlanJSON(actions: #"{"op":"done"}"#, summary: "已保存纯文本"),
        ])
        let trace = MemoryTraceSink()
        let engine = LoopEngine(frameSource: frames, executor: executor, trace: trace)

        let outcome = await engine.run(
            runID: "run-menu-recover",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已保存纯文本"))
        #expect(outcome.steps == 2)
        #expect(outcome.planCount == 2)
        #expect(outcome.executedActions == 0)
        let attempted = await executor.recordedActions()
        #expect(attempted == [.menu(path: ["格式", "制作纯文本"])])

        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        #expect(requests[1].userText.contains("失败(1/1)"), "第二次规划应看到失败反馈")
        #expect(requests[1].userText.contains("制作多信息文本"))
        #expect(requests[1].userText.contains("当前文稿已经是纯文本"))

        let records = await trace.recordedRecords()
        #expect(records.contains { $0.kind == .action && $0.detail?.contains("result=failed") == true })
    }

    @Test("输入焦点不对作为可恢复失败反馈给模型，模型改点输入框后继续完成")
    func typeNotFocusedFeedbackLoopContinues() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0x11, 0xD9])),
            testFrame(sequence: 2, imageData: Data([0xFF, 0xD8, 0xFF, 0x12, 0xD9])),
        ])
        let failure = ActionExecutionError.typeTargetNotFocused("焦点角色 AXGroup「顶部导航」")
        let executor = RecoveringExecutor(failures: [failure])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"type","text":"凡人修仙传"}"#, note: "输入搜索词", risk: 1),
            validPlanJSON(actions: #"{"op":"done"}"#, summary: "已在搜索框输入"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-type-focus-feedback",
            instruction: "搜索凡人修仙传",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已在搜索框输入"))
        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        #expect(requests[1].userText.contains("失败(1/1)"), "第二次规划应看到输入失败的反馈")
        #expect(requests[1].userText.contains("当前焦点不在可输入文本的控件上"))
    }

    @Test("每步把窗口元素清单交给模型用于精确定位")
    func passesWindowElementsToPlanner() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1)])
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [doneJSON("完成")])
        let provider = StaticWindowElementProvider(list: [
            .init(role: "AXComboBox", label: "搜索", isTextInput: true, normalizedX: 562, normalizedY: 130),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor, elementProvider: provider)

        let outcome = await engine.run(
            runID: "run-elements",
            instruction: "打开网站搜索",
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "完成"))
        let request = try #require(await client.recordedRequests().first)
        #expect(request.userText.contains("[AXComboBox] \"搜索\" @ (562, 130)"))
    }

    @Test("权限缺失仍立即失败，不把权限问题交给模型重试")
    func permissionFailureStillStops() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1)])
        let executor = RecoveringExecutor(failures: [.accessibilityPermissionRequired])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":100,"y":100}"#),
            validPlanJSON(actions: #"{"op":"done"}"#, summary: "不应到达"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-perm-fail",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("辅助功能权限"))
        } else {
            Issue.record("应当因权限失败，实际：\(outcome.status)")
        }
        #expect(outcome.steps == 1)
        #expect(outcome.planCount == 1)
        #expect(await client.recordedRequests().count == 1)
    }

    @Test("同一失败计划重复出现时按防空转停止，不会无限重试")
    func repeatedFailingPlanStops() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0x11, 0xD9])),
            testFrame(sequence: 2, imageData: Data([0xFF, 0xD8, 0xFF, 0x12, 0xD9])),
            testFrame(sequence: 3, imageData: Data([0xFF, 0xD8, 0xFF, 0x13, 0xD9])),
            testFrame(sequence: 4, imageData: Data([0xFF, 0xD8, 0xFF, 0x14, 0xD9])),
            testFrame(sequence: 5, imageData: Data([0xFF, 0xD8, 0xFF, 0x15, 0xD9])),
        ])
        let failure = ActionExecutionError.menuInvocationFailed("在「格式」菜单下找不到「制作纯文本」")
        let executor = RecoveringExecutor(failures: [failure, failure, failure])
        let menuPlan = validPlanJSON(actions: #"{"op":"menu","path":["格式","制作纯文本"]}"#, note: "转成纯文本", risk: 1)
        let client = ReplayModelClient(scriptedJSON: [menuPlan, menuPlan, menuPlan, menuPlan, menuPlan])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-menu-repeat-fail",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 10),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("相同的计划"))
        } else {
            Issue.record("应当在重复失败计划时停止，实际：\(outcome.status)")
        }
        #expect(outcome.steps == 5)
        #expect(outcome.planCount == 5)
        #expect(await executor.recordedActions().count == 2, "第 3、4 次相同失败计划先反馈并跳过执行，第 5 次才停止")
        let requests = await client.recordedRequests()
        #expect(requests.count == 5)
        #expect(requests[3].userText.contains("已跳过这次执行"))
        #expect(requests[4].userText.contains("第 2/2 次提醒"))
    }

    @Test("目标应用无响应：立即停止并说明原因，不交给模型继续空转")
    func unresponsiveTargetStopsWithClearMessage() async throws {
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0x21, 0xD9])),
            testFrame(sequence: 2, imageData: Data([0xFF, 0xD8, 0xFF, 0x22, 0xD9])),
        ])
        let failure = ActionExecutionError.targetAppUnresponsive(
            app: "文本编辑",
            detail: "hit-error=-25204"
        )
        let executor = RecoveringExecutor(failures: [failure])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":250,"y":300}"#, note: "点击文稿窗口"),
            validPlanJSON(actions: #"{"op":"done"}"#, summary: "不应到达"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-unresponsive",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("文本编辑"))
            #expect(message.contains("没有响应"))
            #expect(message.contains("关闭"))
        } else {
            Issue.record("应当因目标应用无响应停止，实际：\(outcome.status)")
        }
        #expect(outcome.steps == 1)
        #expect(outcome.planCount == 1)
        #expect(await client.recordedRequests().count == 1, "无响应不应反馈给模型重试")
        #expect(await executor.recordedActions().count == 1)
    }

    @Test("遇到登录框时等待用户手动处理，画面变化后自动继续完成")
    func needUserWaitsForScreenChangeThenResumes() async throws {
        let loginFrame = Data([0xFF, 0xD8, 0xFF, 0xA1, 0xD9])
        let loggedInFrame = Data([0xFF, 0xD8, 0xFF, 0xA2, 0xD9])
        let resultFrame = Data([0xFF, 0xD8, 0xFF, 0xA3, 0xD9])
        let frames = ScriptedFrameSource(frames: [
            testFrame(sequence: 1, imageData: loginFrame),   // 第 1 步：画面有登录弹窗
            testFrame(sequence: 2, imageData: loginFrame),   // 等待轮询：用户还没处理
            testFrame(sequence: 3, imageData: loggedInFrame), // 等待轮询：用户已处理，画面变化
            testFrame(sequence: 4, imageData: resultFrame),  // 第 2 步：继续任务
        ])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover()
        let collector = EventCollector()
        let client = ReplayModelClient(scriptedJSON: [
            needUserJSON("页面有登录弹窗，需要你扫码登录"),
            doneJSON("已在B站搜索完成"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-need-user-resume",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 5, needUserWaitMs: 500, needUserPollMs: 1),
            approver: approver,
            onEvent: { await collector.record($0) }
        )

        #expect(outcome.status == .completed(summary: "已在B站搜索完成"))
        #expect(outcome.steps == 2)
        #expect(outcome.planCount == 2)
        #expect(outcome.executedActions == 0)
        #expect(await approver.requestedCount() == 0)
        #expect(await executor.recordedActions().isEmpty)
        let events = await collector.recordedEvents()
        #expect(events.contains(.phase(.waitingForUser(step: 1, reason: "页面有登录弹窗，需要你扫码登录"))))
        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        #expect(!requests[0].userText.contains("已等待用户手动处理"))
        #expect(requests[1].userText.contains("已等待用户手动处理"))
        #expect(requests[1].userText.contains("页面有登录弹窗，需要你扫码登录"))
    }

    @Test("请求用户处理登录后画面一直没有变化，等待超时返回需要你手动处理")
    func needUserTimeoutReturnsNeedsUser() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame(sequence: 1, imageData: Data([0xFF, 0xD8, 0xFF, 0xB1, 0xD9]))])
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [needUserJSON("需要你输入验证码登录")])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-need-user-timeout",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 5, needUserWaitMs: 30, needUserPollMs: 5),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .needsUser(reason: "需要你输入验证码登录"))
        #expect(outcome.status.title == "需要你手动处理")
        #expect(outcome.steps == 1)
        #expect(outcome.planCount == 1)
        #expect(outcome.executedActions == 0)
        #expect(await executor.recordedActions().isEmpty)
        #expect(await client.recordedRequests().count == 1)
    }

    @Test("用户处理后模型仍反复请求手动处理，达到次数上限后停止以免来回等待")
    func repeatedNeedUserStopsAfterLimit() async throws {
        let frames = ScriptedFrameSource(frames: (1...8).map { index in
            testFrame(sequence: UInt64(index), imageData: Data([0xFF, 0xD8, 0xFF, UInt8(0xC0 + index), 0xD9]))
        })
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [
            needUserJSON("仍需登录"),
            needUserJSON("仍需登录"),
            needUserJSON("仍需登录"),
            doneJSON("不应到达"),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-need-user-limit",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 8, needUserWaitMs: 500, needUserPollMs: 1),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .needsUser(reason: "仍需登录"))
        #expect(outcome.steps == 3)
        #expect(outcome.planCount == 3)
        #expect(outcome.executedActions == 0)
        #expect(await client.recordedRequests().count == 3)
    }

    @Test("自动模式命令级确认：只对危险动作请求确认，安全动作直接执行")
    func autoModeCommandLevelConfirmsOnlyRiskyAction() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce])
        let provider = StaticWindowElementProvider(list: [
            .init(role: "AXButton", label: "删除", isTextInput: false, normalizedX: 500, normalizedY: 500),
        ])
        let trace = MemoryTraceSink()
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(
                actions: #"{"op":"tap","x":200,"y":200},{"op":"tap","x":500,"y":500},{"op":"done"}"#,
                summary: "已删除"
            ),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor, trace: trace, elementProvider: provider)

        let outcome = await engine.run(
            runID: "run-command-allow",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已删除"))
        #expect(outcome.executedActions == 2)
        #expect(await executor.recordedActions() == [
            .tap(x: 200, y: 200, button: .left, count: 1),
            .tap(x: 500, y: 500, button: .left, count: 1),
        ])
        #expect(await approver.requestedCount() == 1)
        let requests = await approver.recordedRequests()
        let presentation = try #require(requests.first?.presentation)
        #expect(presentation.approvalIndexes == [1])
        #expect(presentation.isScopedApproval == true)
        #expect(presentation.approvalSummaries == ["点击 (500, 500)"])
        #expect(presentation.approvalActions.map(\.index) == [1])
        #expect(presentation.review.actions.count == 3, "展示范围收窄不应丢掉完整计划审查结果")
        #expect(presentation.review.requiresApproval == true)
        let approvalRecords = await trace.recordedRecords().filter { $0.kind == .approval }
        #expect(approvalRecords.first?.detail?.contains("scope=action:2") == true)
    }

    @Test("自动模式命令级确认：拒绝危险动作时前面的安全动作已执行，后续不再执行")
    func autoModeCommandLevelDenialStopsAfterSafePrefix() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.deny])
        let provider = StaticWindowElementProvider(list: [
            .init(role: "AXButton", label: "删除", isTextInput: false, normalizedX: 500, normalizedY: 500),
        ])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(
                actions: #"{"op":"tap","x":200,"y":200},{"op":"tap","x":500,"y":500},{"op":"done"}"#,
                summary: "已删除"
            ),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor, elementProvider: provider)

        let outcome = await engine.run(
            runID: "run-command-deny",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: approver,
            onEvent: { _ in }
        )

        if case .cancelled(let reason) = outcome.status {
            #expect(reason.contains("第 2 个动作"))
            #expect(reason.contains("点击 (500, 500)"))
        } else {
            Issue.record("拒绝危险动作后应停止，实际：\(outcome.status)")
        }
        #expect(outcome.executedActions == 1)
        #expect(await executor.recordedActions() == [.tap(x: 200, y: 200, button: .left, count: 1)])
        #expect(await approver.requestedCount() == 1)
        let requests = await approver.recordedRequests()
        #expect(requests.first?.presentation.approvalIndexes == [1])
        #expect(requests.first?.presentation.approvalSummaries == ["点击 (500, 500)"])
    }

    @Test("自动模式命令级确认：同一计划里的多个危险动作逐个询问")
    func autoModeCommandLevelConfirmsEachRiskyAction() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce, .allowOnce])
        let provider = StaticWindowElementProvider(list: [
            .init(role: "AXButton", label: "删除", isTextInput: false, normalizedX: 500, normalizedY: 500),
            .init(role: "AXButton", label: "发送", isTextInput: false, normalizedX: 700, normalizedY: 700),
        ])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(
                actions: #"{"op":"tap","x":500,"y":500},{"op":"tap","x":200,"y":200},{"op":"tap","x":700,"y":700},{"op":"done"}"#,
                summary: "完成"
            ),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor, elementProvider: provider)

        let outcome = await engine.run(
            runID: "run-command-multi",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "完成"))
        #expect(outcome.executedActions == 3)
        let requests = await approver.recordedRequests()
        #expect(requests.count == 2)
        #expect(requests[0].presentation.approvalIndexes == [0])
        #expect(requests[0].presentation.approvalSummaries == ["点击 (500, 500)"])
        #expect(requests[1].presentation.approvalIndexes == [2])
        #expect(requests[1].presentation.approvalSummaries == ["点击 (700, 700)"])
    }

    @Test("自动模式：风险只来自模型自评/计划语义时仍整份计划一次确认")
    func autoModePlanLevelRiskFallbackUsesSingleApproval() async throws {
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(
                actions: #"{"op":"tap","x":200,"y":200},{"op":"tap","x":300,"y":300},{"op":"done"}"#,
                summary: "完成",
                note: "点击发送按钮提交表单",
                risk: 2
            ),
        ])
        let engine = LoopEngine(frameSource: frames, executor: executor)

        let outcome = await engine.run(
            runID: "run-plan-fallback",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "完成"))
        #expect(outcome.executedActions == 2)
        #expect(await approver.requestedCount() == 1)
        let requests = await approver.recordedRequests()
        let presentation = try #require(requests.first?.presentation)
        #expect(presentation.approvalIndexes == nil)
        #expect(presentation.isScopedApproval == false)
        #expect(presentation.approvalSummaries == ["点击 (200, 200)", "点击 (300, 300)"])
        #expect(presentation.review.planRisk == .l2)
    }

    @Test("流式逐动作计划 + 命令级确认：流式安全门预评估后仍只对危险动作确认")
    func streamingPlanWorksWithCommandLevelApproval() async throws {
        var profile = testReplayProfile()
        profile.capabilities.streaming = true
        let frames = ScriptedFrameSource(frames: [testFrame()])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce])
        let provider = StaticWindowElementProvider(list: [
            .init(role: "AXButton", label: "删除", isTextInput: false, normalizedX: 500, normalizedY: 500),
        ])
        let client = ChunkedReplayModelClient(scriptedJSON: [
            validPlanJSON(
                actions: #"{"op":"tap","x":200,"y":200},{"op":"tap","x":500,"y":500},{"op":"done"}"#,
                summary: "已删除"
            ),
        ], chunkSize: 7)
        let trace = MemoryTraceSink()
        let engine = LoopEngine(frameSource: frames, executor: executor, trace: trace, elementProvider: provider)

        let outcome = await engine.run(
            runID: "run-stream-command",
            instruction: instruction,
            profile: profile,
            planner: Planner(client: client),
            options: RunOptions(mode: .auto),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已删除"))
        #expect(outcome.executedActions == 2)
        #expect(await executor.recordedActions() == [
            .tap(x: 200, y: 200, button: .left, count: 1),
            .tap(x: 500, y: 500, button: .left, count: 1),
        ])
        #expect(await approver.requestedCount() == 1)
        let requests = await approver.recordedRequests()
        #expect(requests.first?.presentation.approvalIndexes == [1])
        #expect(requests.first?.presentation.approvalSummaries == ["点击 (500, 500)"])
        #expect(await client.recordedRequests().count == 1)
        let planRecords = await trace.recordedRecords().filter { $0.kind == .plan }
        #expect(planRecords.contains { record in
            record.detail?.contains("stream_metrics[") == true
                && record.detail?.contains("streamingEnabled=1") == true
                && record.detail?.contains("streamedActions=3") == true
        })
    }
}
