import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SayDoCore

// MARK: - 合成帧与测试替身

private let guardFrameWidth = 1440
private let guardFrameHeight = 937

private func guardFrame(sequence: UInt64, markAtCenter: Bool = false) -> FrameSnapshot {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let context = CGContext(
        data: nil,
        width: guardFrameWidth,
        height: guardFrameHeight,
        bitsPerComponent: 8,
        bytesPerRow: guardFrameWidth * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        preconditionFailure("无法创建测试位图上下文")
    }
    context.setFillColor(CGColor(gray: 0.5, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: guardFrameWidth, height: guardFrameHeight))
    if markAtCenter {
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 700, y: guardFrameHeight - 450 - 40, width: 40, height: 40))
    }
    guard let image = context.makeImage() else { preconditionFailure("无法生成测试图像") }
    let data = CFDataCreateMutable(nil, 0)!
    guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
        preconditionFailure("无法创建图像编码器")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { preconditionFailure("图像编码失败") }
    return testFrame(
        sequence: sequence,
        imageData: data as Data,
        geometry: testGeometry(pixelWidth: guardFrameWidth, pixelHeight: guardFrameHeight)
    )
}

private actor StubAppProvider: FrontmostAppProviding {
    private var ids: [String?]
    private(set) var calls = 0

    init(_ ids: [String?]) {
        self.ids = ids
    }

    func frontmostBundleID() async -> String? {
        calls += 1
        guard !ids.isEmpty else { return nil }
        return ids.removeFirst()
    }

    func callCount() -> Int { calls }
}

private actor ScriptedApprovalGuard: ApprovalGuarding {
    private let binding: ApprovalBinding
    private var outcomes: [ApprovalRecheckOutcome]
    private(set) var recheckCount = 0
    private(set) var snapshots: [ApprovalBinding] = []
    private(set) var snapshotActions: [[PlannedAction]] = []

    init(binding: ApprovalBinding, outcomes: [ApprovalRecheckOutcome]) {
        self.binding = binding
        self.outcomes = outcomes
    }

    func snapshot(for frame: FrameSnapshot, actions: [PlannedAction]) async -> ApprovalBinding {
        snapshots.append(binding)
        snapshotActions.append(actions)
        return binding
    }

    func recheck(binding: ApprovalBinding, before frame: FrameSnapshot) async -> ApprovalRecheckOutcome {
        recheckCount += 1
        guard !outcomes.isEmpty else { return .proceed(updatedFrame: nil) }
        return outcomes.removeFirst()
    }

    func recordedRecheckCount() -> Int { recheckCount }
    func recordedSnapshots() -> [ApprovalBinding] { snapshots }
    func recordedSnapshotActions() -> [[PlannedAction]] { snapshotActions }
}

// MARK: - FrameApprovalGuard

@Suite("审批现场绑定与复核")
struct ApprovalGuardTests {
    private func tap(_ x: Double, _ y: Double) -> PlannedAction {
        .tap(x: x, y: y, button: .left, count: 1)
    }

    @Test("提案现场记录前台应用、第一个点击落点与画面序号")
    func snapshotRecordsFrontmostAppAndTargetPoint() async {
        let frames = ScriptedFrameSource(frames: [guardFrame(sequence: 1)])
        let guarder = FrameApprovalGuard(frameSource: frames, appProvider: StubAppProvider(["com.apple.TextEdit"]))
        let binding = await guarder.snapshot(
            for: guardFrame(sequence: 7),
            actions: [.type(text: "hello"), tap(500, 320), tap(100, 100)]
        )
        #expect(binding.frontmostBundleID == "com.apple.TextEdit")
        #expect(binding.targetPoint == CGPoint(x: 500, y: 320))
        #expect(binding.frameSequence == 7)

        let noPoint = await guarder.snapshot(for: guardFrame(sequence: 8), actions: [.type(text: "hello")])
        #expect(noPoint.targetPoint == nil)
        #expect(await frames.recordedCaptureCount() == 0, "记录现场不应额外采帧")
    }

    @Test("批准后前台应用被切走：作废，不采帧也不执行")
    func recheckInvalidatesWhenFrontmostAppChanged() async {
        let frames = ScriptedFrameSource(frames: [guardFrame(sequence: 2)])
        let guarder = FrameApprovalGuard(frameSource: frames, appProvider: StubAppProvider(["com.b"]))
        let binding = ApprovalBinding(frontmostBundleID: "com.a", targetPoint: CGPoint(x: 500, y: 500), frameSequence: 1)
        let outcome = await guarder.recheck(binding: binding, before: guardFrame(sequence: 1))
        guard case .invalidated(let reason) = outcome else {
            Issue.record("应当作废，实际：\(outcome)")
            return
        }
        #expect(reason.contains("前台应用"))
        #expect(reason.contains("com.a"))
        #expect(reason.contains("com.b"))
        #expect(await frames.recordedCaptureCount() == 0)
    }

    @Test("批准后目标区域出现变化：作废并说明目标区域已变化")
    func recheckInvalidatesWhenTargetRegionChanged() async {
        let frames = ScriptedFrameSource(frames: [guardFrame(sequence: 2, markAtCenter: true)])
        let guarder = FrameApprovalGuard(frameSource: frames, appProvider: StubAppProvider(["com.a", "com.a"]))
        let binding = ApprovalBinding(frontmostBundleID: "com.a", targetPoint: CGPoint(x: 500, y: 500), frameSequence: 1)
        let outcome = await guarder.recheck(binding: binding, before: guardFrame(sequence: 1))
        guard case .invalidated(let reason) = outcome else {
            Issue.record("应当作废，实际：\(outcome)")
            return
        }
        #expect(reason.contains("目标区域"))
        #expect(await frames.recordedCaptureCount() == 1)
    }

    @Test("批准后现场未变：放行并带回最新帧")
    func recheckProceedsAndReturnsFreshFrame() async {
        let frames = ScriptedFrameSource(frames: [guardFrame(sequence: 2)])
        let guarder = FrameApprovalGuard(frameSource: frames, appProvider: StubAppProvider(["com.a", "com.a"]))
        let binding = ApprovalBinding(frontmostBundleID: "com.a", targetPoint: CGPoint(x: 500, y: 500), frameSequence: 1)
        let outcome = await guarder.recheck(binding: binding, before: guardFrame(sequence: 1))
        #expect(outcome == .proceed(updatedFrame: guardFrame(sequence: 2)))
    }

    @Test("批准后采帧失败：放行但不带新帧，不因采不到图而误杀")
    func recheckProceedsWithoutFrameWhenCaptureFails() async {
        let frames = ScriptedFrameSource(frames: [], failAtZeroBasedIndex: 0)
        let guarder = FrameApprovalGuard(frameSource: frames, appProvider: StubAppProvider(["com.a", "com.a"]))
        let binding = ApprovalBinding(frontmostBundleID: "com.a", targetPoint: nil, frameSequence: 1)
        let outcome = await guarder.recheck(binding: binding, before: guardFrame(sequence: 1))
        #expect(outcome == .proceed(updatedFrame: nil))
    }
}

// MARK: - LoopEngine 审批复核闭环

@Suite("审批复核闭环")
struct ApprovalRecheckLoopTests {
    private let instruction = "发送邮件"

    private func tapPlan(_ x: Double, _ y: Double, risk: Int = 2) -> String {
        validPlanJSON(actions: "{\"op\":\"tap\",\"x\":\(Int(x)),\"y\":\(Int(y))}", risk: risk)
    }

    private func donePlan() -> String {
        validPlanJSON(actions: #"{"op":"done"}"#, summary: "已完成")
    }

    @Test("批准后现场已变：本计划作废不执行，把原因反馈给模型并重新规划")
    func invalidatedApprovalReplansWithoutExecuting() async throws {
        let frames = ScriptedFrameSource(frames: [
            guardFrame(sequence: 1),
            guardFrame(sequence: 2),
            guardFrame(sequence: 3),
        ])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce, .allowOnce])
        let binding = ApprovalBinding(frontmostBundleID: "com.a", targetPoint: CGPoint(x: 100, y: 100), frameSequence: 1)
        let guarder = ScriptedApprovalGuard(binding: binding, outcomes: [
            .invalidated(reason: "审批等待期间目标区域画面已变化"),
            .proceed(updatedFrame: nil),
        ])
        let client = ReplayModelClient(scriptedJSON: [
            tapPlan(100, 100),
            tapPlan(200, 200),
            donePlan(),
        ])
        let engine = LoopEngine(
            frameSource: frames,
            executor: executor,
            approvalGuard: guarder
        )

        let outcome = await engine.run(
            runID: "run-approval-invalid",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .confirm, maxSteps: 6),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已完成"))
        #expect(outcome.steps == 3)
        #expect(outcome.executedActions == 1)
        #expect(await executor.recordedActions() == [.tap(x: 200, y: 200, button: .left, count: 1)])
        #expect(await approver.requestedCount() == 2)
        #expect(await guarder.recordedRecheckCount() == 2)

        let requests = await client.recordedRequests()
        #expect(requests.count == 3)
        #expect(requests[1].userText.contains("审批等待期间"))
        #expect(requests[1].userText.contains("作废"))

        let approvalRequests = await approver.recordedRequests()
        #expect(approvalRequests[0].binding == binding, "审批请求应携带现场绑定")
    }

    @Test("用户点允许瞬间前台应用已切走：直接作废不执行，不依赖切回目标应用后的复核")
    func observedFrontmostAtApprovalInvalidates() async throws {
        let frames = ScriptedFrameSource(frames: [
            guardFrame(sequence: 1),
            guardFrame(sequence: 2),
            guardFrame(sequence: 3),
        ])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([
            .allowing(frontmostBundleID: "com.finder"),
            .allowOnce,
        ])
        let binding = ApprovalBinding(frontmostBundleID: "com.a", targetPoint: CGPoint(x: 100, y: 100), frameSequence: 1)
        let guarder = ScriptedApprovalGuard(binding: binding, outcomes: [
            .proceed(updatedFrame: nil),
            .proceed(updatedFrame: nil),
        ])
        let client = ReplayModelClient(scriptedJSON: [
            tapPlan(100, 100),
            tapPlan(200, 200),
            donePlan(),
        ])
        let engine = LoopEngine(
            frameSource: frames,
            executor: executor,
            approvalGuard: guarder
        )

        let outcome = await engine.run(
            runID: "run-approval-observed-app",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .confirm, maxSteps: 6),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已完成"))
        #expect(outcome.steps == 3)
        #expect(outcome.executedActions == 1)
        #expect(await executor.recordedActions() == [.tap(x: 200, y: 200, button: .left, count: 1)])
        #expect(await approver.requestedCount() == 2)
        // 第一次批准被前台应用检查直接作废，不应再调用 recheck；第二次才复核。
        #expect(await guarder.recordedRecheckCount() == 1)

        let requests = await client.recordedRequests()
        #expect(requests[1].userText.contains("前台应用"))
        #expect(requests[1].userText.contains("com.finder"))
        #expect(requests[1].userText.contains("作废"))
    }

    @Test("审批绑定使用解析后的具体动作：tapTarget 也能取到目标落点")
    func bindingUsesResolvedActionsForTargetTaps() async throws {
        let elements = [
            AXElementSummary(role: "AXButton", label: "发送", isTextInput: false, normalizedX: 500, normalizedY: 300),
        ]
        let frames = ScriptedFrameSource(frames: [
            guardFrame(sequence: 1),
            guardFrame(sequence: 2),
            guardFrame(sequence: 3),
        ])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce])
        let binding = ApprovalBinding(frontmostBundleID: "com.tencent.xinWeChat", targetPoint: CGPoint(x: 500, y: 300), frameSequence: 1)
        let guarder = ScriptedApprovalGuard(binding: binding, outcomes: [.proceed(updatedFrame: nil)])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","target":1}"#, risk: 0),
            donePlan(),
        ])
        let engine = LoopEngine(
            frameSource: frames,
            executor: executor,
            elementProvider: StaticWindowElementProvider(list: elements),
            approvalGuard: guarder,
            appProvider: StaticFrontmostAppProvider(bundleID: "com.tencent.xinWeChat")
        )

        let outcome = await engine.run(
            runID: "run-binding-resolved",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 4),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已完成"))
        let recorded = await guarder.recordedSnapshotActions()
        #expect(recorded.first == [.tap(x: 500, y: 300, button: .left, count: 1)])
        #expect(recorded.first?.first.flatMap(FramePatchVerifier.focusPoint) == CGPoint(x: 500, y: 300))
    }

    @Test("批准后复核通过：执行器使用复核时采到的最新帧")
    func recheckProceedExecutesWithFreshFrame() async throws {
        let fresh = guardFrame(sequence: 99)
        let frames = ScriptedFrameSource(frames: [
            guardFrame(sequence: 1),
            guardFrame(sequence: 2),
        ])
        let executor = RecordingExecutor()
        let approver = ScriptedApprover([.allowOnce])
        let binding = ApprovalBinding(frontmostBundleID: "com.a", targetPoint: CGPoint(x: 500, y: 500), frameSequence: 1)
        let guarder = ScriptedApprovalGuard(binding: binding, outcomes: [.proceed(updatedFrame: fresh)])
        let client = ReplayModelClient(scriptedJSON: [
            tapPlan(500, 500),
            donePlan(),
        ])
        let engine = LoopEngine(
            frameSource: frames,
            executor: executor,
            approvalGuard: guarder
        )

        let outcome = await engine.run(
            runID: "run-approval-fresh",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .confirm, maxSteps: 4),
            approver: approver,
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已完成"))
        #expect(await executor.recordedActions() == [.tap(x: 500, y: 500, button: .left, count: 1)])
        let executedFrames = await executor.recordedFrames()
        #expect(executedFrames.count == 1)
        #expect(executedFrames.first?.sequence == 99)
    }
}
