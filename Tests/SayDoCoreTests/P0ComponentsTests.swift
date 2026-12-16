import CoreGraphics
import Foundation
import Testing
@testable import SayDoCore

private func element(
    _ label: String,
    role: String = "AXButton",
    x: Int = 500,
    y: Int = 500,
    input: Bool = false,
    dialog: String? = nil
) -> AXElementSummary {
    AXElementSummary(
        role: role,
        label: label,
        isTextInput: input,
        normalizedX: x,
        normalizedY: y,
        dialogTitle: dialog
    )
}

@Suite("元素定位与目标复核")
struct ElementTargetingTests {
    @Test("tap_element 按编号解析成清单里控件的精确坐标，并记录引用元素")
    func resolveTapElement() throws {
        let elements = [
            element("搜索", role: "AXTextField", x: 200, y: 100, input: true),
            element("下载", x: 640, y: 720),
        ]
        let plan = ProposedPlan(actions: [
            .tapElement(id: 2, button: .left, count: 1),
            .done,
        ])
        guard case .resolved(let resolved, let references) = ElementTargeting.resolve(plan: plan, windowElements: elements) else {
            Issue.record("合法编号应解析成功")
            return
        }
        #expect(resolved.actions == [
            .tap(x: 640, y: 720, button: .left, count: 1),
            .done,
        ])
        #expect(references[0] == elements[1])
        #expect(resolved.note == plan.note)
    }

    @Test("引用越界或为 0 的编号整份计划被拒绝")
    func resolveRejectsInvalidID() {
        let elements = [element("下载", x: 640, y: 720)]
        let tooLarge = ProposedPlan(actions: [.tapElement(id: 2, button: .left, count: 1)])
        guard case .rejected(let reason) = ElementTargeting.resolve(plan: tooLarge, windowElements: elements) else {
            Issue.record("越界编号应被拒绝")
            return
        }
        #expect(reason.contains("#2"))
        #expect(reason.contains("共 1 项"))

        let zero = ProposedPlan(actions: [.tapElement(id: 0, button: .left, count: 1)])
        guard case .rejected = ElementTargeting.resolve(plan: zero, windowElements: elements) else {
            Issue.record("0 号元素应被拒绝")
            return
        }
    }

    @Test("不含元素引用的计划原样通过")
    func resolvePassesThroughPlanWithoutElements() throws {
        let plan = ProposedPlan(actions: [.tap(x: 100, y: 200, button: .left, count: 1), .done])
        guard case .resolved(let resolved, let references) = ElementTargeting.resolve(plan: plan, windowElements: []) else {
            Issue.record("无元素引用不应失败")
            return
        }
        #expect(resolved == plan)
        #expect(references.isEmpty)
    }

    @Test("坐标附近最近元素按半径匹配")
    func nearestElementWithinRadius() {
        let elements = [
            element("A", x: 100, y: 100),
            element("B", x: 300, y: 300),
        ]
        #expect(ElementTargeting.nearestElement(x: 310, y: 305, in: elements)?.label == "B")
        #expect(ElementTargeting.nearestElement(x: 150, y: 150, in: elements) == nil)
    }

    @Test("确认后目标仍在原位且文字未变时复核通过")
    func verificationPassesWhenTargetUnchanged() {
        let planned = [element("删除", x: 500, y: 500)]
        let current = [element("删除", x: 505, y: 495)]
        let plan = ProposedPlan(actions: [.tap(x: 500, y: 500, button: .left, count: 1)])
        let failure = ElementTargeting.verificationFailure(
            plan: plan,
            referencedElements: [:],
            plannedElements: planned,
            currentElements: current
        )
        #expect(failure == nil)
    }

    @Test("目标移动、文字变化或清单为空时复核失败")
    func verificationFailsWhenTargetMovedOrMissing() {
        let planned = [element("删除", x: 500, y: 500)]
        let plan = ProposedPlan(actions: [.tap(x: 500, y: 500, button: .left, count: 1)])

        let moved = ElementTargeting.verificationFailure(
            plan: plan,
            referencedElements: [:],
            plannedElements: planned,
            currentElements: [element("删除", x: 800, y: 800)]
        )
        #expect(moved?.contains("已移动、消失或所在对话框已变化") == true)

        let renamed = ElementTargeting.verificationFailure(
            plan: plan,
            referencedElements: [:],
            plannedElements: planned,
            currentElements: [element("保存", x: 500, y: 500)]
        )
        #expect(renamed != nil)

        let empty = ElementTargeting.verificationFailure(
            plan: plan,
            referencedElements: [:],
            plannedElements: planned,
            currentElements: []
        )
        #expect(empty?.contains("控件清单为空") == true)
    }

    @Test("元素引用直接绑定目标；actionIndexes 只复核指定动作")
    func verificationUsesReferencedElementsAndActionScope() {
        let referenced = element("删除", x: 200, y: 200)
        let plan = ProposedPlan(actions: [
            .tap(x: 200, y: 200, button: .left, count: 1),
            .tap(x: 600, y: 600, button: .left, count: 1),
        ])
        // 第二动作的目标已消失，但只复核第一个动作时应通过。
        let scopedFailure = ElementTargeting.verificationFailure(
            plan: plan,
            referencedElements: [0: referenced],
            plannedElements: [],
            currentElements: [element("删除", x: 202, y: 201)],
            actionIndexes: [0]
        )
        #expect(scopedFailure == nil)

        // 复核第二个动作：没有锚点（plannedElements 为空且未绑定引用）时跳过，不做无依据拦截。
        let unanchored = ElementTargeting.verificationFailure(
            plan: plan,
            referencedElements: [0: referenced],
            plannedElements: [],
            currentElements: [element("删除", x: 202, y: 201)],
            actionIndexes: [1]
        )
        #expect(unanchored == nil)
    }
}

@Suite("本地命令快速路径")
struct LocalCommandRouterTests {
    @Test("点击唯一匹配的控件生成 tap_element")
    func clickUniqueElement() throws {
        let elements = [
            element("搜索", role: "AXTextField", x: 200, y: 100, input: true),
            element("下载", x: 640, y: 720),
        ]
        let route = try #require(LocalCommandRouter.route(instruction: "点击下载", windowElements: elements))
        #expect(route.kind == .click)
        #expect(route.plan.actions == [.tapElement(id: 2, button: .left, count: 1)])
        #expect(route.completionSummary.contains("下载"))
        #expect(route.plan.risk == .l0)
    }

    @Test("支持双击、右键点击与「按钮」等后缀")
    func clickVariants() throws {
        let elements = [
            element("预览", x: 100, y: 100),
            element("文件", x: 300, y: 300),
        ]
        let double = try #require(LocalCommandRouter.route(instruction: "双击预览按钮", windowElements: elements))
        #expect(double.plan.actions == [.tapElement(id: 1, button: .left, count: 2)])

        let right = try #require(LocalCommandRouter.route(instruction: "右键点击 文件", windowElements: elements))
        #expect(right.plan.actions == [.tapElement(id: 2, button: .right, count: 1)])
    }

    @Test("同名控件出现在不同位置时视为歧义，交给模型")
    func ambiguousClickFallsBack() {
        let elements = [
            element("删除", x: 100, y: 100),
            element("删除", x: 600, y: 600),
        ]
        #expect(LocalCommandRouter.route(instruction: "点击删除", windowElements: elements) == nil)
        #expect(LocalCommandRouter.route(instruction: "点击下载", windowElements: elements) == nil)
        #expect(LocalCommandRouter.route(instruction: "点击下载", windowElements: []) == nil)
    }

    @Test("含多步或界面语义的点击/打开交给模型")
    func multiStepAndUINotRouted() {
        let elements = [element("下载", x: 640, y: 720)]
        #expect(LocalCommandRouter.route(instruction: "点击下载然后打开文件", windowElements: elements) == nil)
        #expect(LocalCommandRouter.route(instruction: "打开网站搜索", windowElements: elements) == nil)
        #expect(LocalCommandRouter.route(instruction: "打开文件", windowElements: elements) == nil)
        #expect(LocalCommandRouter.route(instruction: "打开下载页面", windowElements: elements) == nil)
    }

    @Test("打开应用、滚动、按键与输入")
    func openScrollKeyType() throws {
        let open = try #require(LocalCommandRouter.route(instruction: "打开 Safari", windowElements: []))
        #expect(open.kind == .open)
        #expect(open.plan.actions == [.openApp(name: "Safari")])

        let scroll = try #require(LocalCommandRouter.route(instruction: "向下滚动", windowElements: []))
        #expect(scroll.kind == .scroll)
        #expect(scroll.plan.actions == [.scroll(x: 500, y: 500, dx: 0, dy: -5)])

        let scrollUp = try #require(LocalCommandRouter.route(instruction: "page up", windowElements: []))
        #expect(scrollUp.plan.actions == [.scroll(x: 500, y: 500, dx: 0, dy: 5)])

        let key = try #require(LocalCommandRouter.route(instruction: "按回车", windowElements: []))
        #expect(key.kind == .key)
        #expect(key.plan.actions == [.key(combo: "return")])

        let type = try #require(LocalCommandRouter.route(instruction: "输入 hello", windowElements: []))
        #expect(type.kind == .type)
        #expect(type.plan.actions == [.type(text: "hello")])
        #expect(!type.completionSummary.contains("hello"), "结果摘要不应回显输入原文")
    }

    @Test("模糊输入、多步文本与模糊滚动交给模型")
    func rejectsAmbiguousCommands() {
        #expect(LocalCommandRouter.route(instruction: "在文本编辑里输入 hello", windowElements: []) == nil)
        #expect(LocalCommandRouter.route(instruction: "输入 hello，然后回车", windowElements: []) == nil)
        #expect(LocalCommandRouter.route(instruction: "输入 删除全部文件", windowElements: []) == nil)
        #expect(LocalCommandRouter.route(instruction: "滚动", windowElements: []) == nil)
        #expect(LocalCommandRouter.route(instruction: "搜索凡人修仙传", windowElements: []) == nil)
        #expect(LocalCommandRouter.route(instruction: "cmd+w", windowElements: []) == nil)
    }
}

@Suite("Vision 文字识别兜底")
struct VisionTextRecognizerTests {
    @Test("文字块整理成带坐标标签：过滤空白/极小/纯符号，按从上到下排序并去重")
    func summariesFromTextBoxes() {
        let boxes = [
            VisionTextRecognizer.TextBox(text: "保存", centerX: 0.8, centerYTopDown: 0.7, width: 0.1, height: 0.05),
            VisionTextRecognizer.TextBox(text: "文件", centerX: 0.1, centerYTopDown: 0.05, width: 0.08, height: 0.04),
            VisionTextRecognizer.TextBox(text: "  ", centerX: 0.5, centerYTopDown: 0.5, width: 0.2, height: 0.05),
            VisionTextRecognizer.TextBox(text: "···", centerX: 0.5, centerYTopDown: 0.2, width: 0.1, height: 0.02),
            VisionTextRecognizer.TextBox(text: "极小", centerX: 0.5, centerYTopDown: 0.3, width: 0.001, height: 0.001),
            VisionTextRecognizer.TextBox(text: "文件", centerX: 0.102, centerYTopDown: 0.052, width: 0.08, height: 0.04),
            VisionTextRecognizer.TextBox(text: "编辑", centerX: 0.3, centerYTopDown: 0.06, width: 0.08, height: 0.04),
        ]
        let summaries = VisionTextRecognizer.summaries(from: boxes, maxElements: 32)
        #expect(summaries.map(\.label) == ["文件", "编辑", "保存"])
        #expect(summaries.allSatisfy { $0.role == AXElementSummary.ocrRole })
        #expect(summaries.allSatisfy { !$0.isTextInput })
        #expect(summaries[0].normalizedX == 100)
        #expect(summaries[0].normalizedY == 50)
        #expect(summaries[2].normalizedX == 800)
        #expect(summaries[2].normalizedY == 700)
    }

    @Test("超过上限时截断")
    func respectsMaxElements() {
        let boxes = (0..<10).map { index in
            VisionTextRecognizer.TextBox(
                text: "项目\(index)",
                centerX: 0.1 + Double(index) * 0.05,
                centerYTopDown: 0.1,
                width: 0.05,
                height: 0.04
            )
        }
        let summaries = VisionTextRecognizer.summaries(from: boxes, maxElements: 3)
        #expect(summaries.count == 3)
    }
}

@Suite("隐私模式遮罩")
struct FramePrivacyTests {
    private let displayFrame = CGRect(x: 0, y: 0, width: 1000, height: 500)

    @Test("只保留目标窗口，其他应用窗口与安全输入框映射为像素遮罩")
    func maskOnlyKeepsTargetWindow() {
        let mask = PrivacyMaskCalculator.mask(
            imageSize: CGSize(width: 2000, height: 1000),
            displayFrame: displayFrame,
            targetPID: 10,
            windows: [
                VisibleWindowFrame(ownerPID: 10, frame: CGRect(x: 0, y: 0, width: 1000, height: 500)),
                VisibleWindowFrame(ownerPID: 20, frame: CGRect(x: 100, y: 100, width: 200, height: 100)),
                VisibleWindowFrame(ownerPID: 99, frame: CGRect(x: 0, y: 0, width: 10, height: 10)),
            ],
            secureFieldFrames: [CGRect(x: 400, y: 200, width: 100, height: 50)],
            ownPID: 99
        )
        #expect(mask.coversWholeFrame == false)
        #expect(mask.imageRects.count == 2)
        #expect(mask.imageRects.contains(CGRect(x: 200, y: 200, width: 400, height: 200)))
        // 安全输入框外扩 2pt 后乘 2 倍像素比例。
        #expect(mask.imageRects.contains(CGRect(x: 796, y: 396, width: 208, height: 108)))
    }

    @Test("找不到目标进程或目标没有窗口时整帧涂黑")
    func maskFallsBackToWholeFrame() {
        let noTarget = PrivacyMaskCalculator.mask(
            imageSize: CGSize(width: 2000, height: 1000),
            displayFrame: displayFrame,
            targetPID: nil,
            windows: [VisibleWindowFrame(ownerPID: 20, frame: displayFrame)],
            secureFieldFrames: [],
            ownPID: 99
        )
        #expect(noTarget.coversWholeFrame == true)

        let targetWithoutWindow = PrivacyMaskCalculator.mask(
            imageSize: CGSize(width: 2000, height: 1000),
            displayFrame: displayFrame,
            targetPID: 10,
            windows: [VisibleWindowFrame(ownerPID: 20, frame: displayFrame)],
            secureFieldFrames: [],
            ownPID: 99
        )
        #expect(targetWithoutWindow.coversWholeFrame == true)
    }

    @Test("涂黑区域在编码前变成黑色像素，未遮罩区域保持原样")
    func applierPaintsBlackRects() throws {
        let image = try #require(Self.whiteImage(width: 40, height: 40))
        let mask = PrivacyMask(imageRects: [CGRect(x: 0, y: 0, width: 20, height: 40)], coversWholeFrame: false)
        let redacted = try #require(PrivacyMaskApplier.redact(image, mask: mask))
        #expect(Self.pixel(redacted, x: 5, y: 20) == [0, 0, 0])
        #expect(Self.pixel(redacted, x: 35, y: 20) == [255, 255, 255])
    }

    @Test("整帧遮罩返回全黑图像")
    func applierWholeFrameIsBlack() throws {
        let image = try #require(Self.whiteImage(width: 16, height: 10))
        let redacted = try #require(PrivacyMaskApplier.redact(image, mask: .wholeFrame))
        #expect(redacted.width == 16)
        #expect(redacted.height == 10)
        #expect(Self.pixel(redacted, x: 8, y: 5) == [0, 0, 0])
    }

    private static func whiteImage(width: Int, height: Int) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func pixel(_ image: CGImage, x: Int, y: Int) -> [UInt8]? {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        guard let context = CGContext(
            data: &data,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let offset = (y * image.width + x) * 4
        guard offset + 2 < data.count else { return nil }
        return [data[offset], data[offset + 1], data[offset + 2]]
    }
}

@Suite("元素引用与新增安全规则")
struct ElementReferencePolicyTests {
    @Test("解码 tap_element：默认按钮/次数，缺字段或越界编号报错")
    func decodeTapElement() throws {
        let decoder = PlanDecoder()
        let plan = try decoder.decode(validPlanJSON(actions: #"{"op":"tap_element","id":3}"#))
        #expect(plan.actions == [.tapElement(id: 3, button: .left, count: 1)])

        let double = try decoder.decode(validPlanJSON(actions: #"{"op":"tap_element","id":2,"button":"right","count":2}"#))
        #expect(double.actions == [.tapElement(id: 2, button: .right, count: 2)])

        #expect(throws: PlanDecodingError.self) {
            _ = try decoder.decode(validPlanJSON(actions: #"{"op":"tap_element"}"#))
        }
        #expect(throws: PlanDecodingError.self) {
            _ = try decoder.decode(validPlanJSON(actions: #"{"op":"tap_element","id":0}"#))
        }
    }

    @Test("tap_element 策略地板：引用删除按钮需要确认，引用不存在编号直接拦截")
    func tapElementPolicy() {
        let policy = PolicyEngine()
        let elements = [element("删除", x: 500, y: 500)]
        let plan = ProposedPlan(actions: [.tapElement(id: 1, button: .left, count: 1)])
        let review = policy.review(plan: plan, instruction: "在文件列表操作", requestedMode: .auto, windowElements: elements)
        #expect(review.actions.first?.isAllowed == true)
        #expect(review.actions.first?.risk == .l2)
        #expect(review.requiresApproval == true)
        #expect(review.approvalActionIndexes == [0])

        let invalid = ProposedPlan(actions: [.tapElement(id: 5, button: .left, count: 1)])
        let invalidReview = policy.review(plan: invalid, instruction: "点击", requestedMode: .auto, windowElements: elements)
        #expect(invalidReview.actions.first?.isAllowed == false)
        #expect(invalidReview.actions.first?.blockReason?.contains("不存在的元素 #5") == true)
    }

    @Test("Cmd+W 关闭窗口/标签页始终需要确认（L2 地板）")
    func cmdWAlwaysNeedsApproval() {
        let policy = PolicyEngine()
        let plan = ProposedPlan(actions: [.key(combo: "cmd+w")])
        let review = policy.review(plan: plan, instruction: "查看当前页面内容", requestedMode: .auto)
        #expect(review.actions.first?.isAllowed == true)
        #expect(review.actions.first?.risk == .l2)
        #expect(review.requiresApproval == true)

        let shiftW = ProposedPlan(actions: [.key(combo: "cmd+shift+w")])
        let shiftReview = policy.review(plan: shiftW, instruction: "查看当前页面内容", requestedMode: .auto)
        #expect(shiftReview.actions.first?.isAllowed == false, "cmd+shift+w 属于白名单外的 Command+Shift 组合，直接拦截")
        #expect(shiftReview.actions.first?.blockReason?.contains("禁止的组合键") == true)
    }

    @Test("元素清单带编号，提示词说明 tap_element 与 Cmd+W")
    func promptMentionsNumberedElements() {
        let builder = PromptBuilder()
        let text = builder.userText(
            instruction: "点击下载",
            frame: testFrame(),
            history: [],
            windowElements: [element("下载", x: 640, y: 720)]
        )
        #expect(text.contains("- #1 [AXButton] \"下载\" @ (640, 720)（可点击）"))

        let system = builder.systemPrompt(maxActions: 6)
        #expect(system.contains("tap_element"))
        #expect(system.contains("OCR文本"))
        #expect(system.contains("Cmd+W"))
    }
}
