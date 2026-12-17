import ApplicationServices
import CoreGraphics
import Foundation

public struct AXClickOutcome: Sendable, Equatable {
    public let handled: Bool
    public let detail: String
    /// 目标应用对辅助功能请求返回 cannotComplete（-25204），通常表示应用主线程卡住/无响应，
    /// 此时不能再退化为物理鼠标点击，否则可能把点击落到卡死的对话框或错误控件上。
    public let unresponsive: Bool
    /// 命中的控件处于禁用状态：点击不会产生任何效果，既不应当作成功，也不应回退到物理指针点击。
    public let disabled: Bool
    /// 命中目标的描述（如 `[AXButton]「添加提醒事项」`），用于日志与“点击未生效”反馈。
    public let targetDescription: String?

    public init(
        handled: Bool,
        detail: String,
        unresponsive: Bool = false,
        disabled: Bool = false,
        targetDescription: String? = nil
    ) {
        self.handled = handled
        self.detail = detail
        self.unresponsive = unresponsive
        self.disabled = disabled
        self.targetDescription = targetDescription
    }
}

/// 通过辅助功能（AX）在目标点完成点击，不移动系统鼠标指针。
///
/// 命中测试使用系统级 AX 元素定位（`AXUIElementCopyElementAtPosition`），对命中的控件优先执行原生动作：
/// - 左键单击：`AXPress`；文本输入类控件改为 `AXFocused`；必要时向上最多 4 层找可点击父控件；
/// - 右键单击：`AXShowMenu`。
/// 无法用 AX 完成时返回 `handled: false`，由调用方回退到“短暂借用系统指针”的方式。
public enum AccessibilityClicker {
    private static let textInputRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField",
    ]
    private static let pressableAncestorRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXMenuItem", "AXMenuBarItem", "AXLink",
    ]
    /// 这些只是布局/容器角色，即使暴露了 AXPress 也不代表点击它就能完成用户意图：
    /// 网页顶栏/搜索框外层的 AXGroup 常有 AXPress，直接触发它不会让内部输入框获得焦点。
    /// 对它们不走 AXPress，改为真实点击该坐标，由目标应用按坐标命中内部真正的控件。
    private static let containerRoles: Set<String> = [
        "AXGroup", "AXUnknown", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXWebArea",
    ]
    private static let maxAncestorDepth = 4

    public static func click(at point: CGPoint, button: MouseButton, count: Int) -> AXClickOutcome {
        guard point.x.isFinite, point.y.isFinite else {
            return AXClickOutcome(handled: false, detail: "invalid-point")
        }
        guard AXIsProcessTrusted() else {
            return AXClickOutcome(handled: false, detail: "ax=denied")
        }

        let system = AXUIElementCreateSystemWide()
        var elementRef: AXUIElement?
        var hitError: AXError = .failure
        // 新建/保存对话框弹出动画、应用繁忙时可能短暂返回 cannotComplete(-25204)；
        // 重试几次仍失败，才认定为应用无响应并交给上层明确报错，不再盲目借用系统指针点击。
        for attempt in 0..<3 {
            elementRef = nil
            hitError = AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &elementRef)
            if hitError == .success || hitError != .cannotComplete { break }
            if attempt < 2 {
                usleep(attempt == 0 ? 250_000 : 500_000)
            }
        }
        guard hitError == .success, let element = elementRef else {
            return AXClickOutcome(
                handled: false,
                detail: "hit-error=\(hitError.rawValue)",
                unresponsive: hitError == .cannotComplete
            )
        }

        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        if pid == ProcessInfo.processInfo.processIdentifier {
            // 命中 SayDo 自己的浮层（例如鼠标穿透的 HUD / 虚拟鼠标）：让调用方走穿透点击。
            return AXClickOutcome(handled: false, detail: "hit=ownWindow")
        }

        let role = stringAttribute(element, kAXRoleAttribute) ?? "?"
        let actions = actionNames(of: element)
        let actionsText = actions.isEmpty ? "none" : actions.joined(separator: ",")
        let target = describe(role: role, label: elementLabel(element))

        if button == .right {
            if actions.contains(kAXShowMenuAction as String) {
                let error = AXUIElementPerformAction(element, kAXShowMenuAction as CFString)
                return AXClickOutcome(
                    handled: error == .success,
                    detail: "role=\(role) action=AXShowMenu err=\(error.rawValue)",
                    targetDescription: target
                )
            }
            return AXClickOutcome(handled: false, detail: "role=\(role) actions=[\(actionsText)]", targetDescription: target)
        }

        guard count == 1 else {
            return AXClickOutcome(handled: false, detail: "role=\(role) count=\(count)", targetDescription: target)
        }

        if let enabled = boolAttribute(element, kAXEnabledAttribute), !enabled {
            // 禁用控件点击不会产生任何效果：不应当作已处理（也不借用系统指针），交给上层反馈“未生效”。
            return AXClickOutcome(
                handled: false,
                detail: "role=\(role) disabled",
                disabled: true,
                targetDescription: target
            )
        }

        if actions.contains(kAXPressAction as String), !containerRoles.contains(role) {
            let error = AXUIElementPerformAction(element, kAXPressAction as CFString)
            if error == .success {
                return AXClickOutcome(handled: true, detail: "role=\(role) action=AXPress", targetDescription: target)
            }
        }

        if textInputRoles.contains(role), focus(element) {
            return AXClickOutcome(handled: true, detail: "role=\(role) action=AXFocus", targetDescription: target)
        }

        if actions.contains(kAXPickAction as String) {
            let error = AXUIElementPerformAction(element, kAXPickAction as CFString)
            if error == .success {
                return AXClickOutcome(handled: true, detail: "role=\(role) action=AXPick", targetDescription: target)
            }
        }

        // 点在按钮内部的文字/图标上时，命中元素可能没有 AXPress，向上找最近的可点击控件。
        var current = element
        for depth in 1...maxAncestorDepth {
            guard let parent = elementAttribute(current, kAXParentAttribute) else { break }
            let parentRole = stringAttribute(parent, kAXRoleAttribute) ?? "?"
            let parentActions = actionNames(of: parent)
            let parentTarget = describe(role: parentRole, label: elementLabel(parent))
            if pressableAncestorRoles.contains(parentRole) {
                if let enabled = boolAttribute(parent, kAXEnabledAttribute), !enabled {
                    return AXClickOutcome(
                        handled: false,
                        detail: "role=\(parentRole) ancestor=\(depth) disabled",
                        disabled: true,
                        targetDescription: parentTarget
                    )
                }
                if parentActions.contains(kAXPressAction as String) {
                    let error = AXUIElementPerformAction(parent, kAXPressAction as CFString)
                    if error == .success {
                        return AXClickOutcome(
                            handled: true,
                            detail: "role=\(parentRole) action=AXPress ancestor=\(depth)",
                            targetDescription: parentTarget
                        )
                    }
                }
            }
            if textInputRoles.contains(parentRole), focus(parent) {
                return AXClickOutcome(
                    handled: true,
                    detail: "role=\(parentRole) action=AXFocus ancestor=\(depth)",
                    targetDescription: parentTarget
                )
            }
            current = parent
        }

        return AXClickOutcome(handled: false, detail: "role=\(role) actions=[\(actionsText)]", targetDescription: target)
    }

    /// 目标控件的中文短描述：`[AXButton]「添加提醒事项」`，用于日志与“点击未生效”反馈。
    private static func describe(role: String, label: String?) -> String {
        guard let label, !label.isEmpty else { return "[\(role)]" }
        let trimmed = label.count > 24 ? String(label.prefix(24)) + "…" : label
        return "[\(role)]「\(trimmed)」"
    }

    /// 控件可读标签：优先标题/描述，其次文本值/占位文字。
    private static func elementLabel(_ element: AXUIElement) -> String? {
        for attribute in [
            kAXTitleAttribute,
            kAXDescriptionAttribute,
            kAXValueAttribute as String,
            "AXPlaceholderValue",
        ] {
            guard let raw = stringAttribute(element, attribute) else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    // MARK: - AX helpers

    /// 设置 AXFocused 并读回确认。Chromium 等应用对网页控件可能返回成功但实际没有聚焦
    /// （读回 AXFocused=false），此时不能算已点击，应继续走其他方式，避免后续输入落到错误位置。
    private static func focus(_ element: AXUIElement) -> Bool {
        guard AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
            return false
        }
        return boolAttribute(element, kAXFocusedAttribute) == true
    }

    private static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return (value as? NSNumber)?.boolValue
    }

    private static func actionNames(of element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success,
              let array = names as? [String] else {
            return []
        }
        return array
    }

    private static func elementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value else {
            return nil
        }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        // swiftlint:disable:next force_cast
        return (value as! AXUIElement)
    }
}
