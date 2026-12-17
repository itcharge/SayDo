import Foundation
import Testing
@testable import SayDoCore

@Suite("窗口可交互元素清单")
struct AccessibilityElementCollectorTests {
    @Test("文本输入框优先保留、去重并按位置排序，其余按预算截断")
    func selectsTextInputsFirstAndDedupes() {
        let candidates: [AXElementSummary] = [
            .init(role: "AXButton", label: "刷新", isTextInput: false, normalizedX: 500, normalizedY: 30),
            .init(role: "AXButton", label: "登录", isTextInput: false, normalizedX: 900, normalizedY: 40),
            .init(role: "AXButton", label: "刷新", isTextInput: false, normalizedX: 502, normalizedY: 32),
            .init(role: "AXComboBox", label: "搜索", isTextInput: true, normalizedX: 562, normalizedY: 130),
            .init(role: "AXComboBox", label: "搜索", isTextInput: true, normalizedX: 564, normalizedY: 131),
            .init(role: "AXTextField", label: "地址和搜索栏", isTextInput: true, normalizedX: 500, normalizedY: 45),
        ]
        let selected = AccessibilityElementCollector.select(from: candidates, maxElements: 4)

        #expect(selected.count == 4)
        #expect(selected[0].label == "地址和搜索栏" && selected[0].isTextInput)
        #expect(selected[1].label == "搜索" && selected[1].isTextInput)
        #expect(selected[2].label == "刷新" && selected[3].label == "登录")
    }

    @Test("网页内容区控件优先于浏览器标签页/工具栏，重复的关闭按钮受限")
    func prioritizesWebContentOverBrowserChrome() {
        var candidates: [AccessibilityElementCollector.Candidate] = []
        // 模拟浏览器：先有一堆标签页关闭按钮和工具栏按钮（非网页内容），网页里有搜索框/链接/按钮。
        for i in 0..<10 {
            candidates.append(.init(
                summary: .init(role: "AXButton", label: "关闭标签页", isTextInput: false, normalizedX: 100 + i * 80, normalizedY: 57),
                inWebContent: false
            ))
        }
        candidates.append(.init(
            summary: .init(role: "AXButton", label: "刷新", isTextInput: false, normalizedX: 60, normalizedY: 98),
            inWebContent: false
        ))
        candidates.append(.init(
            summary: .init(role: "AXComboBox", label: "搜索", isTextInput: true, normalizedX: 562, normalizedY: 130),
            inWebContent: true
        ))
        for i in 0..<20 {
            candidates.append(.init(
                summary: .init(role: "AXLink", label: "频道\(i)", isTextInput: false, normalizedX: 100 + i * 30, normalizedY: 150),
                inWebContent: true
            ))
        }
        let selected = AccessibilityElementCollector.selectCandidates(from: candidates, maxElements: 24)

        #expect(selected.first?.label == "搜索" && selected.first?.isTextInput == true)
        let webLinks = selected.filter { $0.label.hasPrefix("频道") }
        #expect(webLinks.count == 16, "网页内容区最多取 16 个可点击控件")
        let closeButtons = selected.filter { $0.label == "关闭标签页" }
        #expect(closeButtons.count <= 2, "重复的窗口 chrome 控件不应挤占名额")
        #expect(selected.contains { $0.label == "刷新" })
        #expect(selected.count <= 24)
    }

    @Test("已有条目标题单独成组保留，不占输入控件名额，也不会被标成输入控件")
    func editableItemsAreKeptSeparatelyFromInputs() {
        var candidates: [AXElementSummary] = [
            .init(role: "AXTextField", label: "搜索框", isTextInput: true, normalizedX: 980, normalizedY: 190),
            .init(role: "AXButton", label: "添加提醒事项", isTextInput: false, normalizedX: 740, normalizedY: 183),
        ]
        // 侧边栏与条目列表里一堆 AXTextField（值就是标题）：旧逻辑会把它们当输入控件并挤满名额，
        // 真正要改的目标「新建待办」反而被 maxTextInputs 截掉。
        for i in 0..<8 {
            candidates.append(.init(
                role: "AXTextField",
                label: "列表\(i)",
                isTextInput: false,
                isEditableItem: true,
                normalizedX: 720,
                normalizedY: 480 + i * 36
            ))
        }
        candidates.append(.init(
            role: "AXTextField",
            label: "新建待办",
            isTextInput: false,
            isEditableItem: true,
            normalizedX: 940,
            normalizedY: 483
        ))
        let selected = AccessibilityElementCollector.select(from: candidates, maxElements: 20)
        #expect(selected.first?.label == "搜索框" && selected.first?.isTextInput == true)
        #expect(!selected.contains { $0.isTextInput && $0.isEditableItem })
        #expect(selected.contains { $0.label == "新建待办" && $0.isEditableItem })
        #expect(selected.contains { $0.label == "添加提醒事项" && !$0.isEditableItem })
        #expect(selected.filter(\.isEditableItem).count == 9)
    }

    @Test("给模型的元素清单把条目标题标成双击可编辑，而不是可等待输入的输入控件")
    func promptMarksEditableItems() {
        let builder = PromptBuilder()
        let elements: [AXElementSummary] = [
            .init(role: "AXTextField", label: "输入框", isTextInput: true, normalizedX: 820, normalizedY: 240),
            .init(role: "AXTextField", label: "新建待办", isTextInput: false, isEditableItem: true, normalizedX: 940, normalizedY: 483),
        ]
        let text = builder.userText(
            instruction: "把新建待办改名为买牛奶",
            frame: testFrame(),
            history: [],
            windowElements: elements
        )
        #expect(text.contains("#1 [AXTextField] \"输入框\" @ (820, 240)（输入控件）"))
        #expect(text.contains("#2 [AXTextField] \"新建待办\" @ (940, 483)（条目名称，单击选中，双击(count=2)才进入编辑）"))
        let system = builder.systemPrompt(maxActions: 4)
        #expect(system.contains("条目名称"))
        #expect(system.contains("count=2"))
        #expect(system.contains("新建待办"))
    }

    @Test("元素文字单行化、去控制字符并截断到 24 字")
    func sanitizesLabels() {
        #expect(AccessibilityElementCollector.sanitizedLabel("  搜索\n\t 视频站  ") == "搜索 视频站")
        #expect(AccessibilityElementCollector.sanitizedLabel("关闭标签页\u{0000}\u{001B}") == "关闭标签页")
        let long = String(repeating: "测", count: 30)
        #expect(AccessibilityElementCollector.sanitizedLabel(long).count == 24)
    }

    @Test("几何换算后的中心坐标与截图归一化坐标一致（含负原点副屏）")
    func normalizedCoordinatesForSecondaryDisplay() throws {
        let geometry = try DisplayGeometry(
            displayID: 2,
            originX: -1920,
            originY: -124,
            width: 1920,
            height: 1080,
            pixelWidth: 1440,
            pixelHeight: 810
        )
        // 副屏负原点坐标：AX frame 中心 (-841.5, 16) 应换算为 (562, 130)。
        let normalized = geometry.normalizedPoint(globalPoint: CGPoint(x: -841.5, y: 16))
        #expect(Int(normalized.x.rounded()) == 562)
        #expect(Int(normalized.y.rounded()) == 130)
        let back = try geometry.globalPoint(normalizedX: 562, normalizedY: 130)
        #expect(abs(back.x - (-841)) < 2)
        #expect(abs(back.y - 16) < 2)
    }
}
