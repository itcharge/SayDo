import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// 当前窗口里一个可交互控件的摘要：角色、可读文字，以及它在“当前截图”几何下的 0..1000 精确中心坐标。
///
/// 坐标来自辅助功能（AX）元素的真实 frame 中心，而不是模型根据截图估算，
/// 因此点击网页搜索框这类小控件时不会因为估算偏差落到旁边。
public struct AXElementSummary: Sendable, Equatable {
    /// 屏幕文字识别补出的标签角色（不是真实辅助功能控件）。
    public static let ocrRole = "OCR文本"

    public let role: String
    public let label: String
    public let isTextInput: Bool
    public let normalizedX: Int
    public let normalizedY: Int
    /// 该控件所在的对话框/弹层标题（最近祖先），没有则为 nil；用于判断“危险对话框里的确认按钮”。
    public let dialogTitle: String?

    public init(
        role: String,
        label: String,
        isTextInput: Bool,
        normalizedX: Int,
        normalizedY: Int,
        dialogTitle: String? = nil
    ) {
        self.role = role
        self.label = label
        self.isTextInput = isTextInput
        self.normalizedX = normalizedX
        self.normalizedY = normalizedY
        self.dialogTitle = dialogTitle
    }
}

/// 每步采帧后获取当前窗口可交互元素清单的来源；测试里可注入空实现。
public protocol WindowElementProviding: Sendable {
    func elements(using geometry: DisplayGeometry) async -> [AXElementSummary]
}

/// 真实实现：在 @MainActor 读取当前前台应用的辅助功能树。
public struct SystemWindowElementProvider: WindowElementProviding {
    public init() {}

    public func elements(using geometry: DisplayGeometry) async -> [AXElementSummary] {
        await MainActor.run {
            AccessibilityElementCollector.collect(using: geometry)
        }
    }
}

/// 只读遍历前台应用窗口的 AX 树，提取可点击/可输入控件及精确坐标。
/// 只在前台应用窗口内查找，不写任何文字内容到日志；安全输入框永远跳过。
public enum AccessibilityElementCollector {
    /// 可输入文本的控件（AXComboBox 常被网页搜索框使用）。
    public static let textInputRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField",
    ]
    /// 可点击的语义控件。
    public static let clickableRoles: Set<String> = [
        "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
        "AXMenuItem", "AXMenuButton", "AXTab", "AXTabButton",
    ]

    private static let maxTraversalNodes = 3500
    private static let maxTraversalDepth = 30
    /// 读取 AX 树的时间预算（秒）。超时就用已读到的部分，保证不拖慢每一步。
    private static let traversalTimeBudget: CFAbsoluteTime = 0.5
    private static let maxTextInputs = 6
    private static let maxWebClickables = 16
    private static let maxRepeatedLabelCount = 2
    private static let maxLabelCharacters = 24
    private static let maxDialogCharacters = 80
    private static let secureSubrole = "AXSecureTextField"
    private static let dialogRoles: Set<String> = ["AXSheet", "AXDialog", "AXAlert", "AXSystemDialog"]
    private static let windowDialogSubroles: Set<String> = ["AXDialog", "AXSystemDialog"]

    @MainActor
    public static func collect(using geometry: DisplayGeometry, maxElements: Int = 30) -> [AXElementSummary] {
        guard AXIsProcessTrusted() else { return [] }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return []
        }
        let app = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.8)

        let window: AXUIElement
        if let focused = attribute(app, kAXFocusedWindowAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() {
            window = focused as! AXUIElement
        } else if let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement], let first = windows.first {
            window = first
        } else {
            return []
        }

        let deadline = CFAbsoluteTimeGetCurrent() + traversalTimeBudget
        var visited = 0
        var collected: [Candidate] = []
        var stack: [(element: AXUIElement, depth: Int, inWebContent: Bool, dialogTitle: String?)] = [
            (window, 0, false, nil),
        ]

        while let entry = stack.popLast() {
            if visited >= maxTraversalNodes || CFAbsoluteTimeGetCurrent() > deadline { break }
            visited += 1

            // 先只读 role（一次 AX 调用）；非交互元素不读其他属性，控制总耗时。
            guard let role = attribute(entry.element, kAXRoleAttribute) as? String else { continue }
            let dialogTitle = dialogContext(for: entry.element, role: role, inherited: entry.dialogTitle)
            if textInputRoles.contains(role) || clickableRoles.contains(role),
               let summary = summarize(element: entry.element, role: role, geometry: geometry, dialogTitle: dialogTitle) {
                collected.append(Candidate(summary: summary, inWebContent: entry.inWebContent))
            }

            if entry.depth < maxTraversalDepth,
               let kids = attribute(entry.element, kAXChildrenAttribute) as? [AXUIElement] {
                // 网页内容区（浏览器页面）里的控件优先于标签页/工具栏等窗口 chrome；
                // 页面里的搜索框、链接、按钮才是任务目标。
                let childInWeb = entry.inWebContent || role == "AXWebArea"
                for kid in kids.reversed() {
                    stack.append((kid, entry.depth + 1, childInWeb, dialogTitle))
                }
            }
        }

        return selectCandidates(from: collected, maxElements: max(4, maxElements))
    }

    /// 把单个 AX 元素整理成摘要；安全输入框、无尺寸、屏幕外或不带可读文字的控件返回 nil。
    static func summarize(
        element: AXUIElement,
        role: String,
        geometry: DisplayGeometry,
        dialogTitle: String? = nil
    ) -> AXElementSummary? {
        let isTextInput = textInputRoles.contains(role)
        if isTextInput, (attribute(element, kAXSubroleAttribute) as? String) == secureSubrole {
            return nil
        }
        guard let center = centerPoint(of: element) else { return nil }
        let normalized = geometry.normalizedPoint(globalPoint: center)
        guard normalized.x.isFinite, normalized.y.isFinite,
              (0.0...1000.0).contains(normalized.x), (0.0...1000.0).contains(normalized.y) else {
            return nil
        }

        let title = stringAttribute(element, kAXTitleAttribute)
        let description = stringAttribute(element, kAXDescriptionAttribute)
        let placeholder = stringAttribute(element, "AXPlaceholderValue")
        let value = isTextInput ? "" : stringAttribute(element, kAXValueAttribute)
        let rawLabel: String
        if isTextInput {
            rawLabel = firstNonEmpty([title, description, placeholder, value]) ?? ""
        } else {
            rawLabel = firstNonEmpty([title, description, value]) ?? ""
        }
        var label = sanitizedLabel(rawLabel)
        if isTextInput, label.isEmpty {
            label = role == "AXSearchField" ? "搜索框" : "输入框"
        }
        // 无文字的装饰性容器/按钮对模型没有定位价值，跳过。
        if label.isEmpty { return nil }

        return AXElementSummary(
            role: role,
            label: label,
            isTextInput: isTextInput,
            normalizedX: Int(normalized.x.rounded()),
            normalizedY: Int(normalized.y.rounded()),
            dialogTitle: dialogTitle
        )
    }

    /// 记录最近的对话框/弹层标题：弹层打开时更新上下文，普通控件继承祖先上下文。
    private static func dialogContext(
        for element: AXUIElement,
        role: String,
        inherited: String?
    ) -> String? {
        let isDialog: Bool
        if dialogRoles.contains(role) {
            isDialog = true
        } else if role == "AXWindow" {
            let subrole = attribute(element, kAXSubroleAttribute) as? String
            isDialog = subrole.map(windowDialogSubroles.contains) ?? false
        } else {
            isDialog = false
        }
        guard isDialog else { return inherited }
        let title = stringAttribute(element, kAXTitleAttribute)
        let description = stringAttribute(element, kAXDescriptionAttribute)
        let combined = [title, description]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let cleaned = sanitizedDialog(combined)
        return cleaned.isEmpty ? inherited : cleaned
    }

    private static func sanitizedDialog(_ raw: String) -> String {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let scalars = collapsed.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let cleaned = String(String.UnicodeScalarView(scalars))
        if cleaned.count <= maxDialogCharacters { return cleaned }
        return String(cleaned.prefix(maxDialogCharacters))
    }

    struct Candidate {
        let summary: AXElementSummary
        let inWebContent: Bool
    }

    /// 只按“输入框优先 + 其余按位置”挑选（无网页上下文时的纯函数版本）。
    static func select(from candidates: [AXElementSummary], maxElements: Int) -> [AXElementSummary] {
        selectCandidates(
            from: candidates.map { Candidate(summary: $0, inWebContent: false) },
            maxElements: maxElements
        )
    }

    /// 挑选最终交给模型的元素清单：
    /// 1. 文本输入框（搜索框/文本框是点击最容易估偏、也最常需要的目标）；
    /// 2. 网页内容区内的可点击控件（避免被浏览器标签页、工具栏挤满）；
    /// 3. 其余窗口控件，同一文字最多保留 2 个（例如一堆重复的“关闭标签页”）。
    /// 各组内按从上到下、从左到右排序，并按总预算截断。
    static func selectCandidates(from candidates: [Candidate], maxElements: Int) -> [AXElementSummary] {
        var inputs: [AXElementSummary] = []
        var webClickables: [AXElementSummary] = []
        var others: [AXElementSummary] = []
        for candidate in candidates {
            let item = candidate.summary
            if item.isTextInput {
                if inputs.count < maxTextInputs, !containsSame(inputs, item) {
                    inputs.append(item)
                }
            } else if candidate.inWebContent {
                if !containsSame(webClickables, item) {
                    webClickables.append(item)
                }
            } else if !containsSame(others, item) {
                others.append(item)
            }
        }
        inputs.sort { ($0.normalizedY, $0.normalizedX) < ($1.normalizedY, $1.normalizedX) }
        webClickables.sort { ($0.normalizedY, $0.normalizedX) < ($1.normalizedY, $1.normalizedX) }
        others.sort { ($0.normalizedY, $0.normalizedX) < ($1.normalizedY, $1.normalizedX) }

        // 网页内容区最多取 maxWebClickables 个，剩余名额留给工具栏/其他控件。
        var result = inputs
        for item in webClickables.prefix(maxWebClickables) where result.count < maxElements {
            result.append(item)
        }

        var labelCounts: [String: Int] = [:]
        for item in others where result.count < maxElements {
            let key = "\(item.role)|\(item.label)"
            let count = labelCounts[key] ?? 0
            if count >= maxRepeatedLabelCount { continue }
            if containsSame(result, item) { continue }
            labelCounts[key] = count + 1
            result.append(item)
        }
        return result
    }

    // MARK: - Helpers

    private static func containsSame(_ list: [AXElementSummary], _ item: AXElementSummary) -> Bool {
        list.contains {
            $0.role == item.role && $0.label == item.label &&
            abs($0.normalizedX - item.normalizedX) <= 8 && abs($0.normalizedY - item.normalizedY) <= 8
        }
    }

    private static func firstNonEmpty(_ values: [String]) -> String? {
        values.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// 单行化并截断控件文字，去掉换行/控制字符。
    static func sanitizedLabel(_ raw: String) -> String {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let scalars = collapsed.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar)
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
        if cleaned.count <= maxLabelCharacters { return cleaned }
        return String(cleaned.prefix(maxLabelCharacters))
    }

    private static func centerPoint(of element: AXUIElement) -> CGPoint? {
        guard let positionValue = attribute(element, kAXPositionAttribute),
              let sizeValue = attribute(element, kAXSizeAttribute),
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
            return nil
        }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size),
              size.width >= 1, size.height >= 1,
              position.x.isFinite, position.y.isFinite,
              size.width.isFinite, size.height.isFinite else {
            return nil
        }
        return CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    private static func stringAttribute(_ element: AXUIElement, _ name: String) -> String {
        if let text = attribute(element, name) as? String { return text }
        if let number = attribute(element, name) as? NSNumber { return number.stringValue }
        return ""
    }
}
