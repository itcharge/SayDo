import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SayDoCore

// MARK: - 合成屏幕帧

private let framePixelWidth = 1440
private let framePixelHeight = 937

private struct Mark {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat

    init(_ x: Int, _ y: Int, _ width: Int, _ height: Int, red: CGFloat = 1, green: CGFloat = 0, blue: CGFloat = 0) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.red = red
        self.green = green
        self.blue = blue
    }
}

/// 生成纯色背景 + 若干色块的屏幕帧。测试默认用 PNG（像素级精确），JPEG 只用于冒烟。
private func makeFrame(
    sequence: UInt64 = 1,
    background: CGFloat = 0.5,
    marks: [Mark] = [],
    jpeg: Bool = false
) -> FrameSnapshot {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let context = CGContext(
        data: nil,
        width: framePixelWidth,
        height: framePixelHeight,
        bitsPerComponent: 8,
        bytesPerRow: framePixelWidth * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        preconditionFailure("无法创建测试位图上下文")
    }
    context.setFillColor(CGColor(gray: background, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: framePixelWidth, height: framePixelHeight))
    for mark in marks {
        context.setFillColor(CGColor(red: mark.red, green: mark.green, blue: mark.blue, alpha: 1))
        // 上下文原点在左下角，测试里的 y 按「距顶部像素」书写。
        let rect = CGRect(
            x: mark.x,
            y: framePixelHeight - mark.y - mark.height,
            width: mark.width,
            height: mark.height
        )
        context.fill(rect)
    }
    guard let image = context.makeImage() else {
        preconditionFailure("无法生成测试图像")
    }
    let data = CFDataCreateMutable(nil, 0)!
    let type = jpeg ? UTType.jpeg.identifier : UTType.png.identifier
    guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else {
        preconditionFailure("无法创建图像编码器")
    }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
        preconditionFailure("图像编码失败")
    }
    return testFrame(
        sequence: sequence,
        imageData: data as Data,
        geometry: testGeometry(pixelWidth: framePixelWidth, pixelHeight: framePixelHeight)
    )
}

private func tapPlan(x: Double = 500, y: Double = 500) -> String {
    validPlanJSON(actions: "{\"op\":\"tap\",\"x\":\(Int(x)),\"y\":\(Int(y))}")
}

private func donePlan(_ summary: String = "已完成") -> String {
    validPlanJSON(actions: #"{"op":"done"}"#, summary: summary)
}

// MARK: - PatchMatcher

@Suite("动作后区块对比")
struct PatchMatcherTests {
    private let matcher = PatchMatcher()

    @Test("完全相同的两帧没有可见变化")
    func identicalFramesHaveNoChange() {
        let frame = makeFrame(sequence: 1)
        #expect(!matcher.hasVisibleChange(before: frame, after: makeFrame(sequence: 2), atNormalized: CGPoint(x: 500, y: 500)))
    }

    @Test("落点附近出现明显色块算可见变化")
    func visibleMarkNearPointIsChange() {
        let before = makeFrame(sequence: 1)
        let after = makeFrame(sequence: 2, marks: [Mark(700, 450, 40, 40)])
        #expect(matcher.hasVisibleChange(before: before, after: after, atNormalized: CGPoint(x: 500, y: 500)))
    }

    @Test("落点区块外出现足够大的变化也算可见变化；过小变化和顶部菜单栏变化不算")
    func changeOutsidePatchCountsWhenGloballySignificant() {
        let before = makeFrame(sequence: 1)
        // 典型场景：点击计算器数字键，结果显示在别处（远离落点）。40×40=1600 像素足够大。
        let far = makeFrame(sequence: 2, marks: [Mark(40, 40, 40, 40)])
        #expect(matcher.hasVisibleChange(before: before, after: far, atNormalized: CGPoint(x: 500, y: 500)))
        #expect(matcher.hasVisibleChange(before: before, after: far, atNormalized: nil))

        // 远离落点但变化很小（4×4=16 像素 < 全局阈值 48），不算变化。
        let tinyFar = makeFrame(sequence: 3, marks: [Mark(40, 40, 4, 4)])
        #expect(!matcher.hasVisibleChange(before: before, after: tinyFar, atNormalized: CGPoint(x: 500, y: 500)))
        #expect(!matcher.hasVisibleChange(before: before, after: tinyFar, atNormalized: nil))

        // 顶部菜单栏（前 3%）内的变化视为时钟等噪声，不算变化。
        let menuBar = makeFrame(sequence: 4, marks: [Mark(700, 2, 40, 20)])
        #expect(!matcher.hasVisibleChange(before: before, after: menuBar, atNormalized: CGPoint(x: 500, y: 500)))
        #expect(!matcher.hasVisibleChange(before: before, after: menuBar, atNormalized: nil))
    }

    @Test("落点位于画面下半部时，仍能检测到落点附近的变化，且忽略远离落点的变化")
    func detectsChangeNearLowerHalfPoint() {
        let before = makeFrame(sequence: 1)
        // 归一化 (500, 800) 对应像素中心约 (720, 750)；区块覆盖 y 696...804。
        let near = makeFrame(sequence: 2, marks: [Mark(700, 740, 40, 40)])
        #expect(matcher.hasVisibleChange(before: before, after: near, atNormalized: CGPoint(x: 500, y: 800)))
        // 画面顶部（远离落点）的小变化不应算作落点附近的变化。
        let far = makeFrame(sequence: 3, marks: [Mark(700, 100, 3, 3)])
        #expect(!matcher.hasVisibleChange(before: before, after: far, atNormalized: CGPoint(x: 500, y: 800)))
    }

    @Test("落点附近的变化像素低于容差（0.3%）时不算变化，高于容差才算")
    func toleranceAroundSmallNoise() {
        let before = makeFrame(sequence: 1)
        // 240×108 区块共 25920 像素，0.3% ≈ 77 像素；3×3=9 像素在容差内。
        let tiny = makeFrame(sequence: 2, marks: [Mark(718, 466, 3, 3)])
        #expect(!matcher.hasVisibleChange(before: before, after: tiny, atNormalized: CGPoint(x: 500, y: 500)))
        // 10×10=100 像素超过容差。
        let large = makeFrame(sequence: 3, marks: [Mark(715, 463, 10, 10)])
        #expect(matcher.hasVisibleChange(before: before, after: large, atNormalized: CGPoint(x: 500, y: 500)))
    }

    @Test("JPEG 压缩噪声不会把未变化的帧判成变化")
    func jpegNoiseIsTolerated() {
        let before = makeFrame(sequence: 1, jpeg: true)
        let after = makeFrame(sequence: 2, jpeg: true)
        #expect(!matcher.hasVisibleChange(before: before, after: after, atNormalized: CGPoint(x: 500, y: 500)))
        let changed = makeFrame(sequence: 3, marks: [Mark(700, 450, 40, 40)], jpeg: true)
        #expect(matcher.hasVisibleChange(before: before, after: changed, atNormalized: CGPoint(x: 500, y: 500)))
    }

    @Test("无法解码的帧数据退化为字节比较；像素尺寸不同视为变化")
    func undecodableOrResizedFramesFallBack() {
        let junkA = testFrame(sequence: 1, imageData: Data([0x01, 0x02, 0x03]))
        let junkB = testFrame(sequence: 2, imageData: Data([0x01, 0x02, 0x03]))
        let junkC = testFrame(sequence: 3, imageData: Data([0x01, 0x02, 0x04]))
        #expect(!matcher.hasVisibleChange(before: junkA, after: junkB, atNormalized: nil))
        #expect(matcher.hasVisibleChange(before: junkA, after: junkC, atNormalized: nil))

        let before = makeFrame(sequence: 1)
        let resized = testFrame(
            sequence: 2,
            imageData: before.imageData,
            geometry: testGeometry(pixelWidth: 720, pixelHeight: 468)
        )
        #expect(matcher.hasVisibleChange(before: before, after: resized, atNormalized: nil))
    }
}

// MARK: - FramePatchVerifier

@Suite("动作后验证器")
struct FramePatchVerifierTests {
    @Test("wait / open 等非界面写入动作不采样，直接视为已变化")
    func nonMutatingActionsSkipSampling() async {
        let frames = ScriptedFrameSource(frames: [makeFrame(sequence: 1)])
        let verifier = FramePatchVerifier(frameSource: frames, settleMs: 0, resampleMs: 0)
        let result = await verifier.verify(action: .wait(ms: 100), before: makeFrame(sequence: 1))
        #expect(result.outcome == .changed)
        #expect(result.observed == nil)
        #expect(await frames.recordedCaptureCount() == 0)
    }

    @Test("第一次采样无变化、第二次采样出现变化时判定为已变化（避免渲染延迟误判）")
    func secondSampleCatchesDelayedRender() async {
        let before = makeFrame(sequence: 1)
        let changed = makeFrame(sequence: 2, marks: [Mark(700, 450, 40, 40)])
        let frames = ScriptedFrameSource(frames: [before, changed])
        let verifier = FramePatchVerifier(frameSource: frames, settleMs: 0, resampleMs: 0)
        let result = await verifier.verify(action: .tap(x: 500, y: 500, button: .left, count: 1), before: before)
        #expect(result.outcome == .changed)
        #expect(result.observed?.sequence == 2)
        #expect(await frames.recordedCaptureCount() == 2)
    }

    @Test("两次采样都无变化时判定为未变化")
    func twoUnchangedSamplesReportUnchanged() async {
        let before = makeFrame(sequence: 1)
        let frames = ScriptedFrameSource(frames: [before, makeFrame(sequence: 2), makeFrame(sequence: 3)])
        let verifier = FramePatchVerifier(frameSource: frames, settleMs: 0, resampleMs: 0)
        let result = await verifier.verify(action: .tap(x: 500, y: 500, button: .left, count: 1), before: before)
        #expect(result.outcome == .unchanged)
        #expect(await frames.recordedCaptureCount() == 2)
    }
}

// MARK: - LoopEngine 闭环

@Suite("动作后验证闭环")
struct ActionVerificationLoopTests {
    private let instruction = "在文本编辑里输入 hello"

    private func makeEngine(
        frames: ScriptedFrameSource,
        executor: RecordingExecutor,
        client: ReplayModelClient,
        maxSteps: Int = 6
    ) -> LoopEngine {
        LoopEngine(
            frameSource: frames,
            executor: executor,
            verifier: FramePatchVerifier(frameSource: frames, settleMs: 0, resampleMs: 0)
        )
    }

    @Test("点击后目标区域无可见变化：跳过同计划剩余动作，并把原因反馈给模型")
    func unverifiedTapSkipsRemainingActionsAndFeedsBack() async throws {
        let frames = ScriptedFrameSource(frames: [
            makeFrame(sequence: 1),
            makeFrame(sequence: 2),
            makeFrame(sequence: 3),
            makeFrame(sequence: 4),
        ])
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":500,"y":500},{"op":"type","text":"hello"}"#),
            donePlan("已换方法完成"),
        ])
        let engine = makeEngine(frames: frames, executor: executor, client: client)

        let outcome = await engine.run(
            runID: "run-verify-skip",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 6),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "已换方法完成"))
        #expect(outcome.steps == 2)
        #expect(outcome.executedActions == 1)
        #expect(await executor.recordedActions() == [.tap(x: 500, y: 500, button: .left, count: 1)])

        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        let feedback = requests[1].userText
        #expect(feedback.contains("没有可见变化"))
        #expect(feedback.contains("剩余 1 个动作已跳过"))
        #expect(feedback.contains("换一种方式"))
        // 第 1 步 1 次规划采帧 + 2 次验证采样；第 2 步 1 次规划采帧。
        #expect(await frames.recordedCaptureCount() == 4)
    }

    @Test("点击后目标区域出现可见变化：继续执行同计划的后续动作")
    func verifiedTapContinuesRemainingActions() async throws {
        let base = makeFrame(sequence: 1)
        let afterTap = makeFrame(sequence: 2, marks: [Mark(700, 450, 40, 40)])
        let afterType = makeFrame(sequence: 3, marks: [Mark(700, 450, 40, 40), Mark(100, 700, 40, 40)])
        let nextStep = makeFrame(sequence: 4, marks: [Mark(700, 450, 40, 40), Mark(100, 700, 40, 40)])
        let frames = ScriptedFrameSource(frames: [base, afterTap, afterType, nextStep])
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","x":500,"y":500},{"op":"type","text":"hello"}"#),
            donePlan("输入完成"),
        ])
        let engine = makeEngine(frames: frames, executor: executor, client: client)

        let outcome = await engine.run(
            runID: "run-verify-pass",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 6),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "输入完成"))
        #expect(outcome.executedActions == 2)
        #expect(await executor.recordedActions() == [
            .tap(x: 500, y: 500, button: .left, count: 1),
            .type(text: "hello"),
        ])
        #expect(await frames.recordedCaptureCount() == 4)
        let requests = await client.recordedRequests()
        #expect(!requests[1].userText.contains("没有可见变化"))
    }

    @Test("点击文本输入控件本身不触发跳过（聚焦可能无可见变化），同计划的输入继续执行")
    func tapTextInputDoesNotSkipTyping() async throws {
        let base = makeFrame(sequence: 1)
        let afterType = makeFrame(sequence: 2, marks: [Mark(700, 450, 40, 40)])
        let frames = ScriptedFrameSource(frames: [base, afterType, afterType])
        let executor = RecordingExecutor()
        let elements = StaticWindowElementProvider(list: [
            AXElementSummary(role: "AXTextArea", label: "文本区", isTextInput: true, normalizedX: 300, normalizedY: 250),
        ])
        let client = ReplayModelClient(scriptedJSON: [
            validPlanJSON(actions: #"{"op":"tap","target":1},{"op":"type","text":"hello"}"#),
            donePlan("输入完成"),
        ])
        let engine = LoopEngine(
            frameSource: frames,
            executor: executor,
            elementProvider: elements,
            verifier: FramePatchVerifier(frameSource: frames, settleMs: 0, resampleMs: 0)
        )

        let outcome = await engine.run(
            runID: "run-verify-text-input",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 6),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        #expect(outcome.status == .completed(summary: "输入完成"))
        #expect(outcome.executedActions == 2)
        #expect(await executor.recordedActions() == [
            .tap(x: 300, y: 250, button: .left, count: 1),
            .type(text: "hello"),
        ])
        let requests = await client.recordedRequests()
        #expect(requests.count == 2)
        #expect(!requests[1].userText.contains("没有可见变化"))
    }

    @Test("连续 3 个动作执行后都没有可见变化：停止并给出明确原因")
    func consecutiveUnverifiedActionsStopRun() async throws {
        let frames = ScriptedFrameSource(frames: [makeFrame(sequence: 1)])
        let executor = RecordingExecutor()
        let client = ReplayModelClient(scriptedJSON: [
            tapPlan(x: 100, y: 100),
            tapPlan(x: 200, y: 200),
            tapPlan(x: 300, y: 300),
            tapPlan(x: 400, y: 400),
        ])
        let engine = makeEngine(frames: frames, executor: executor, client: client, maxSteps: 8)

        let outcome = await engine.run(
            runID: "run-verify-stop",
            instruction: instruction,
            profile: testReplayProfile(),
            planner: Planner(client: client),
            options: RunOptions(mode: .auto, maxSteps: 8),
            approver: ScriptedApprover(),
            onEvent: { _ in }
        )

        if case .failed(let message) = outcome.status {
            #expect(message.contains("连续 3 个动作"))
            #expect(message.contains("可见变化"))
        } else {
            Issue.record("应当因连续无可见变化停止，实际：\(outcome.status)")
        }
        #expect(outcome.executedActions == 3)
        #expect(await executor.recordedActions().count == 3)
        #expect(await client.remainingCount() == 1)
    }
}
