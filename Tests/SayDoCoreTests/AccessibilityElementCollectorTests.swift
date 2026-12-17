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

    @Test("默认控件清单预算为 48 项，能覆盖计算器等按键较多的窗口")
    func defaultBudgetCoversDenseKeypads() {
        let candidates = (0..<45).map { index in
            AXElementSummary(
                role: "AXButton",
                label: "键\(index)",
                isTextInput: false,
                normalizedX: 100 + (index % 10) * 80,
                normalizedY: 400 + (index / 10) * 60
            )
        }
        let selected = AccessibilityElementCollector.select(from: candidates)
        #expect(selected.count == 45)
        #expect(AccessibilityElementCollector.defaultMaxElements == 48)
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
