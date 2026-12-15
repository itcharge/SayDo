import AppKit
import ApplicationServices
import Foundation

public struct AXMenuOutcome: Sendable, Equatable {
    public let success: Bool
    public let detail: String
    public let appBundleID: String?
    public let appName: String?
    /// 目标应用对辅助功能请求返回 cannotComplete（-25204）：应用卡住/无响应，而不是菜单路径写错。
    public let unresponsive: Bool

    public init(success: Bool, detail: String, appBundleID: String?, appName: String?, unresponsive: Bool = false) {
        self.success = success
        self.detail = detail
        self.appBundleID = appBundleID
        self.appName = appName
        self.unresponsive = unresponsive
    }
}

/// 通过辅助功能（AX）直接触发当前应用的菜单项，不发送任何键盘事件（快捷键可能被系统或第三方工具占用、修改或禁用），
/// 也不依赖模型猜菜单坐标。
///
/// 菜单路径从菜单栏标题开始，例如 `["格式", "制作纯文本"]`；支持 2–4 级（含子菜单，如 `["文件", "导出", "PDF"]`）。
/// 标题比较会忽略首尾空白、大小写与结尾省略号（`...` / `…`）的差异。
@MainActor
public enum AccessibilityMenuInvoker {
    public static func invoke(path: [String]) -> AXMenuOutcome {
        let components = path.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard isValidPath(components) else {
            return AXMenuOutcome(success: false, detail: "菜单路径无效", appBundleID: nil, appName: nil)
        }
        guard AXIsProcessTrusted() else {
            return AXMenuOutcome(success: false, detail: "缺少辅助功能权限", appBundleID: nil, appName: nil)
        }

        // 菜单栏属于当前激活的应用；菜单栏主应用比 frontmostApplication 更准确。
        let target = NSWorkspace.shared.menuBarOwningApplication ?? NSWorkspace.shared.frontmostApplication
        guard let app = target else {
            return AXMenuOutcome(success: false, detail: "没有可操作的前台应用", appBundleID: nil, appName: nil)
        }
        let bundleID = app.bundleIdentifier
        let appName = app.localizedName ?? ""
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return AXMenuOutcome(
                success: false,
                detail: "当前前台是 SayDo 自身，没有可操作的目标应用菜单",
                appBundleID: bundleID,
                appName: appName
            )
        }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        // 显式设置单次 AX 请求超时，避免应用卡死时长时间挂住执行线程。
        AXUIElementSetMessagingTimeout(axApp, 1.5)
        var menuBar: AXUIElement?
        var menuBarError: AXError = .failure
        for attempt in 0..<3 {
            let (error, element) = elementAttributeResult(axApp, kAXMenuBarAttribute)
            menuBarError = error
            if error == .success, let element {
                menuBar = element
                break
            }
            if error != .cannotComplete { break }
            if attempt < 2 {
                // 应用正在弹出/关闭模态对话框时可能短暂无响应，稍等重试。
                usleep(attempt == 0 ? 250_000 : 500_000)
            }
        }
        guard let menuBar else {
            if menuBarError == .cannotComplete {
                return AXMenuOutcome(
                    success: false,
                    detail: "应用没有响应：读取菜单栏时辅助功能请求超时（AX -25204）",
                    appBundleID: bundleID,
                    appName: appName,
                    unresponsive: true
                )
            }
            return fail("无法读取应用菜单栏（AX 错误 \(menuBarError.rawValue)）", bundleID: bundleID, appName: appName)
        }

        guard let topItem = matchTopItem(in: menuBar, title: components[0]) else {
            let available = topItemTitles(in: menuBar)
            let shown = available.isEmpty ? "无" : available.prefix(12).joined(separator: "、")
            return fail("找不到菜单栏项「\(components[0])」（可用：\(shown)）", bundleID: bundleID, appName: appName)
        }

        let resolved = resolveItem(path: components, from: topItem)
        guard let item = resolved.item else {
            return fail(resolved.missing ?? "找不到菜单项", bundleID: bundleID, appName: appName)
        }
        if let enabled = boolAttribute(item, kAXEnabledAttribute), !enabled {
            return fail("菜单项「\(components.joined(separator: " › "))」当前不可用", bundleID: bundleID, appName: appName)
        }

        let firstError = AXUIElementPerformAction(item, kAXPressAction as CFString)
        if firstError == .success {
            return AXMenuOutcome(success: true, detail: "AXPress", appBundleID: bundleID, appName: appName)
        }

        // 个别应用的子菜单需要先展开才会建立/刷新 AX 元素：退化为“打开顶层菜单后再按”。
        let openError = AXUIElementPerformAction(topItem, kAXPressAction as CFString)
        guard openError == .success else {
            return fail("AXPress 失败（err=\(firstError.rawValue)）", bundleID: bundleID, appName: appName)
        }
        usleep(120_000)
        let freshTop = matchTopItem(in: menuBar, title: components[0])
        let freshResolved = freshTop.map { resolveItem(path: components, from: $0) }
        if let freshItem = freshResolved?.item {
            let secondError = AXUIElementPerformAction(freshItem, kAXPressAction as CFString)
            if secondError == .success {
                return AXMenuOutcome(success: true, detail: "AXPress-after-open", appBundleID: bundleID, appName: appName)
            }
            if let freshTop {
                _ = AXUIElementPerformAction(freshTop, kAXCancelAction as CFString)
            }
            return fail(
                "AXPress 失败（err=\(firstError.rawValue)/\(secondError.rawValue)）",
                bundleID: bundleID,
                appName: appName
            )
        }
        if let freshTop {
            _ = AXUIElementPerformAction(freshTop, kAXCancelAction as CFString)
        }
        return fail(freshResolved?.missing ?? "展开菜单后未找到目标菜单项", bundleID: bundleID, appName: appName)
    }

    // MARK: - Validation

    private static func isValidPath(_ path: [String]) -> Bool {
        guard (2...4).contains(path.count) else { return false }
        return path.allSatisfy { component in
            !component.isEmpty
                && component.count <= 80
                && !component.contains("\n")
                && !component.contains("\r")
                && !component.contains("\0")
                && component != "."
                && component != ".."
        }
    }

    // MARK: - Traversal

    private static func resolveItem(
        path: [String],
        from topItem: AXUIElement
    ) -> (item: AXUIElement?, missing: String?) {
        var current = topItem
        var parentTitle = path[0]
        for component in path.dropFirst() {
            let menus = children(of: current).filter { role(of: $0) == "AXMenu" }
            var next: AXUIElement?
            var available: [String] = []
            for menu in menus {
                for item in children(of: menu) where role(of: item) == "AXMenuItem" {
                    let title = stringAttribute(item, kAXTitleAttribute) ?? ""
                    guard !title.isEmpty else { continue }
                    available.append(title)
                    if next == nil, titlesMatch(title, component) {
                        next = item
                    }
                }
            }
            guard let next else {
                let shown = available.isEmpty ? "无" : available.prefix(12).joined(separator: "、")
                let hint = toggleStateHint(wanted: component, available: available).map { "；\($0)" } ?? ""
                return (nil, "在「\(parentTitle)」菜单下找不到「\(component)」（可用：\(shown)）\(hint)")
            }
            current = next
            parentTitle = component
        }
        return (current, nil)
    }

    /// TextEdit 等“格式切换项”菜单会在纯文本/富文本之间显示相反的一项：
    /// 请求「制作纯文本」却发现菜单只有「制作多信息文本」，说明当前文稿本来就已经是纯文本，
    /// 无需再转换。给出可执行的提示，避免模型反复尝试同一项。
    nonisolated static func toggleStateHint(wanted: String, available: [String]) -> String? {
        let wantedKey = titleKey(wanted)
        let keys = available.map(titleKey)
        if wantedKey == titleKey("制作纯文本"), keys.contains(titleKey("制作多信息文本")) {
            return "当前文稿已经是纯文本，无需转换，可直接继续保存为 .txt"
        }
        if wantedKey == titleKey("制作多信息文本"), keys.contains(titleKey("制作纯文本")) {
            return "当前文稿已经是富文本，无需转换"
        }
        return nil
    }

    private static func matchTopItem(in menuBar: AXUIElement, title: String) -> AXUIElement? {
        let items = children(of: menuBar)
        if let hit = items.first(where: {
            role(of: $0) == "AXMenuBarItem" && titlesMatch(stringAttribute($0, kAXTitleAttribute) ?? "", title)
        }) {
            return hit
        }
        return items.first(where: {
            rolesOfChildren($0).contains("AXMenu") && titlesMatch(stringAttribute($0, kAXTitleAttribute) ?? "", title)
        })
    }

    private static func topItemTitles(in menuBar: AXUIElement) -> [String] {
        children(of: menuBar).compactMap { item -> String? in
            let title = stringAttribute(item, kAXTitleAttribute) ?? ""
            return title.isEmpty ? nil : title
        }
    }

    private static func titlesMatch(_ actual: String, _ wanted: String) -> Bool {
        titleKey(actual) == titleKey(wanted)
    }

    /// 统一省略号与大小写：模型可能写 `...` 或省略结尾的 `…`，而 AppKit 菜单项常带 `…`（如“存储…”）。
    nonisolated private static func titleKey(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.replacingOccurrences(of: "...", with: "…")
        while text.hasSuffix("…") {
            text.removeLast()
        }
        return text.lowercased()
    }

    // MARK: - AX helpers

    private static func fail(_ detail: String, bundleID: String?, appName: String) -> AXMenuOutcome {
        AXMenuOutcome(success: false, detail: detail, appBundleID: bundleID, appName: appName)
    }

    private static func role(of element: AXUIElement) -> String {
        stringAttribute(element, kAXRoleAttribute) ?? ""
    }

    private static func rolesOfChildren(_ element: AXUIElement) -> [String] {
        children(of: element).map { role(of: $0) }
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let array = value as? [AXUIElement] else {
            return []
        }
        return array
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

    private static func elementAttributeResult(_ element: AXUIElement, _ attribute: String) -> (AXError, AXUIElement?) {
        var value: AnyObject?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return (error == .success ? .failure : error, nil)
        }
        // swiftlint:disable:next force_cast
        return (.success, (value as! AXUIElement))
    }
}
