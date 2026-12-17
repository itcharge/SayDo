import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// 单个动作执行后的结果报告：
/// 除了抛错以外，执行器还可以报告“动作已经发出、但确认没有生效”的可恢复情况（例如控件禁用），
/// 让上层把原因写进历史反馈给模型换方法，而不是继续当成成功。
public struct ActionOutcome: Sendable, Equatable {
    /// 动作已发出但确认没有产生效果的原因。
    public let noEffectReason: String?
    /// 动作目标的简短描述（如 `[AXButton]「添加提醒事项」@ (545, 145)`），用于日志与反馈。
    public let targetDescription: String?
    /// 本次点击是否通过辅助功能动作（AXPress/AXFocus）直接触发，而不是真实指针点击。
    /// 这类点击即使返回成功，界面也可能没有任何变化；上层据此在画面无变化时给出更明确的反馈。
    public let viaAccessibilityAction: Bool

    public init(
        noEffectReason: String? = nil,
        targetDescription: String? = nil,
        viaAccessibilityAction: Bool = false
    ) {
        self.noEffectReason = noEffectReason
        self.targetDescription = targetDescription
        self.viaAccessibilityAction = viaAccessibilityAction
    }
}

public protocol ActionExecuting: Sendable {
    /// 执行单个已通过策略校验的动作。`dryRun` 为真时只做参数复核，不注入任何事件、不等待。
    func execute(_ action: PlannedAction, using frame: FrameSnapshot, dryRun: Bool) async throws -> ActionOutcome
}

public enum ActionExecutionError: Error, Equatable, LocalizedError, Sendable {
    case accessibilityPermissionRequired
    case invalidAction(String)
    case blockedKey(String)
    case cancelled
    case eventCreationFailed(String)
    case appNotFound(String)
    case appLaunchFailed(String, String)
    case menuInvocationFailed(String)
    case typeTargetNotFocused(String)
    case targetAppUnresponsive(app: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .accessibilityPermissionRequired:
            return "缺少辅助功能权限，无法向桌面发送操作。"
        case .invalidAction(let detail):
            return "动作参数无效：\(detail)"
        case .blockedKey(let combo):
            return "禁止的按键组合：\(combo)"
        case .cancelled:
            return "操作已取消。"
        case .eventCreationFailed(let detail):
            return "无法创建系统输入事件：\(detail)"
        case .appNotFound(let name):
            return "找不到应用「\(name)」，请确认应用名称或 bundle id 是否正确。"
        case .appLaunchFailed(let name, let detail):
            return "无法打开应用「\(name)」：\(detail)"
        case .menuInvocationFailed(let detail):
            return "无法触发菜单项：\(detail)"
        case .typeTargetNotFocused(let detail):
            return "输入未生效：当前焦点不在可输入文本的控件上（\(detail)），文字没有写进任何输入框。请先点击目标输入框（优先使用当前窗口元素清单里的精确坐标）再输入。"
        case .targetAppUnresponsive(let app, let detail):
            return "目标应用「\(app)」没有响应辅助功能请求（\(detail)）。它可能卡在对话框或暂时无响应；请先关闭卡住的「\(app)」窗口后再重试，关不掉时可按 ⌥⌘Esc 强制退出「\(app)」。"
        }
    }
}

/// 原生输入注入器：负责执行经策略校验的界面动作（AX 语义触发与受控的 CGEvent 注入），不执行脚本或任意代码。
public struct CGEventExecutor: ActionExecuting, Sendable {
    /// 写入合成事件的 sourceUserData，后续人工接管检测用它区分“我们发的”和“用户发的”。
    public static let syntheticEventMarker: Int64 = 0x5341_5943
    /// 合成按键/文本输入后到下一个动作之间的稳定间隔。实测：`Cmd+N` 新建文稿后 15ms 输入、再 10ms 按 `Cmd+S`，
    /// 会让文本编辑稳定卡死在 NSDocument 串行化信号量与 NSUserActivity willSave 回调的互相等待上（AX -25204）；
    /// 任一间隔 ≥300ms 即不会触发，因此合成按键/文本动作后固定留出冷却间隔。
    public static let keyInputCooldownMilliseconds = 350
    /// 点击后等待界面完成聚焦切换的时间；避免紧跟着的 type/key 被判定为焦点未到位。
    public static let tapFocusSettleMilliseconds = 120
    /// 输入前焦点校验的尝试次数与间隔：点击输入框后焦点切换可能略慢，重试几次再判定未聚焦。
    public static let typeFocusCheckAttempts = 3
    public static let typeFocusCheckIntervalMilliseconds = 70
    private let pointerOverlay: (any PointerOverlay)?
    private let onApplicationOpened: (@Sendable (pid_t, String?) -> Void)?

    /// - Parameters:
    ///   - pointerOverlay: 壳层的虚拟鼠标浮层；只做视觉反馈，不移动系统指针。
    ///   - onApplicationOpened: `open` 打开/激活应用后回调新的目标应用（pid、bundle id），供壳层更新焦点归还目标。
    public init(
        pointerOverlay: (any PointerOverlay)? = nil,
        onApplicationOpened: (@Sendable (pid_t, String?) -> Void)? = nil
    ) {
        self.pointerOverlay = pointerOverlay
        self.onApplicationOpened = onApplicationOpened
    }

    public func execute(_ action: PlannedAction, using frame: FrameSnapshot, dryRun: Bool) async throws -> ActionOutcome {
        switch action {
        case .done, .needUser:
            return ActionOutcome()

        case .tapElement:
            // 元素引用必须在规划阶段由 ElementTargeting 解析为坐标；执行器只接受已解析动作。
            guard !dryRun else { return ActionOutcome() }
            throw ActionExecutionError.invalidAction("元素引用未解析，无法执行")

        case .type(let text):
            guard !text.isEmpty else {
                throw ActionExecutionError.invalidAction("输入文本为空")
            }
            guard !dryRun else { return ActionOutcome() }
            try requireAccessibility()
            let before = await Self.focusSummary()
            // 输入前确认焦点真的在可输入控件上：点击没点中搜索框/文本框时焦点仍在网页容器或空处，
            // 此时盲打不会写入任何输入框；报可恢复错误让模型按元素清单坐标重新点击，而不是空转。
            // 点击后界面聚焦可能稍有延迟，短暂重试几次再判定，避免“刚点中就被判定未聚焦”。
            try await Self.requireTextInputFocusWithRetry()
            try postUnicodeText(text)
            let after = await Self.focusSummary()
            let preview = text.count > 40 ? String(text.prefix(40)) + "…" : text
            DiagnosticLog.info("act", "type(字数=\(text.count) text=\"\(preview)\") before{ \(before) } after{ \(after) }")
            try await Self.cooldownAfterKeyboardInput()
            return ActionOutcome()

        case .key(let raw):
            let combo: KeyCombo
            do {
                combo = try KeyCombo.parse(raw)
            } catch {
                throw ActionExecutionError.invalidAction("按键组合无法解析")
            }
            if combo.isBlocked {
                throw ActionExecutionError.blockedKey(combo.display)
            }
            let keyCode = try Self.keyCode(for: combo.key)
            guard !dryRun else { return ActionOutcome() }
            try requireAccessibility()
            let before = await Self.focusSummary()
            try postKey(combo, keyCode: keyCode)
            let after = await Self.focusSummary()
            DiagnosticLog.info("act", "key \(combo.canonical) keyCode=\(keyCode) before{ \(before) } after{ \(after) }")
            try await Self.cooldownAfterKeyboardInput()
            return ActionOutcome()

        case .tap(let x, let y, let button, let count):
            let point: CGPoint
            do {
                point = try frame.geometry.globalPoint(normalizedX: x, normalizedY: y)
            } catch {
                throw ActionExecutionError.invalidAction("点击坐标超出范围")
            }
            guard count == 1 || count == 2 else {
                throw ActionExecutionError.invalidAction("点击次数只能是 1 或 2")
            }
            guard !dryRun else { return ActionOutcome() }
            try requireAccessibility()
            let before = await Self.focusSummary()
            // 虚拟鼠标先移动到目标点；系统指针保持不动，避免和用户抢鼠标。
            if let pointerOverlay {
                await pointerOverlay.movePointer(to: point)
            }
            let kind: PointerActionKind
            if button == .right {
                kind = .rightClick
            } else if count >= 2 {
                kind = .doubleClick
            } else {
                kind = .click
            }
            // 优先用 AX 原生动作完成点击（不移动系统指针）；AX 不支持的自绘区域才短暂借用系统指针并立即归还。
            let axOutcome = AccessibilityClicker.click(at: point, button: button, count: count)
            let targetDescription = axOutcome.targetDescription.map { "\($0) @ (\(Int(point.x)), \(Int(point.y)))" }
            if axOutcome.disabled {
                // 命中的控件已禁用：点它不会有任何效果。不借用系统指针、也不当作成功，交给上层反馈“未生效”。
                let after = await Self.focusSummary()
                DiagnosticLog.warn(
                    "act",
                    "tap(display=\(frame.geometry.displayID) global=\(Int(point.x)),\(Int(point.y)) via=ax(\(axOutcome.detail)) no-effect=disabled) before{ \(before) } after{ \(after) }"
                )
                if let pointerOverlay {
                    await pointerOverlay.flashPointer(kind)
                }
                let label = axOutcome.targetDescription ?? "坐标 (\(Int(point.x)), \(Int(point.y)))"
                return ActionOutcome(
                    noEffectReason: "点击目标 \(label) 当前处于禁用/不可点击状态，点击不会产生任何效果",
                    targetDescription: targetDescription
                )
            }
            let via: String
            if axOutcome.handled {
                via = "ax(\(axOutcome.detail))"
            } else if axOutcome.unresponsive {
                // 目标应用对 AX 命中测试返回 cannotComplete：说明应用卡住/无响应。
                // 此时绝不回退到物理指针点击（可能点进卡死的模态对话框或错误控件），直接明确报错。
                let appName = await MainActor.run { NSWorkspace.shared.frontmostApplication?.localizedName ?? "目标应用" }
                let after = await Self.focusSummary()
                DiagnosticLog.warn(
                    "act",
                    "tap(display=\(frame.geometry.displayID) global=\(Int(point.x)),\(Int(point.y)) via=ax-unresponsive(\(axOutcome.detail))) before{ \(before) } after{ \(after) }"
                )
                throw ActionExecutionError.targetAppUnresponsive(app: appName, detail: axOutcome.detail)
            } else {
                try postClickWithBorrowedPointer(at: point, button: button, count: count)
                via = "pointer-borrow(\(axOutcome.detail))"
            }
            if let pointerOverlay {
                await pointerOverlay.flashPointer(kind)
            }
            // 点击后给界面一点时间完成聚焦/响应（输入框获得焦点、按钮触发弹层），
            // 避免紧接着的 type/key 因为焦点还没切过去被判定为未聚焦。
            try await Self.settleAfterTap()
            let after = await Self.focusSummary()
            DiagnosticLog.info("act", "tap(display=\(frame.geometry.displayID) global=\(Int(point.x)),\(Int(point.y)) button=\(button) count=\(count) via=\(via)) target=\(axOutcome.targetDescription ?? "nil") before{ \(before) } after{ \(after) }")
            return ActionOutcome(targetDescription: targetDescription, viaAccessibilityAction: axOutcome.handled)

        case .openApp(let rawName):
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.count <= 80, !name.contains("/"), !name.contains("\\") else {
                throw ActionExecutionError.invalidAction("应用名无效")
            }
            guard !dryRun else { return ActionOutcome() }
            // 打开应用走 LaunchServices，不需要辅助功能权限，也不依赖 Spotlight 快捷键。
            let before = await Self.focusSummary()
            let resolved = try await AppLauncher.open(name: name)
            if let onApplicationOpened {
                // 优先用真正在最前面的同 bundle 实例；找不到对应实例时不再错误地把别的应用（如当时的天气）当作目标。
                let opened: (pid_t, String?) = await MainActor.run {
                    let front = NSWorkspace.shared.frontmostApplication
                    if let bundleID = resolved.bundleIdentifier {
                        let target = front?.bundleIdentifier == bundleID
                            ? front
                            : NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                                .first(where: { !$0.isTerminated })
                        return (target?.processIdentifier ?? -1, bundleID)
                    }
                    return (front?.processIdentifier ?? -1, front?.bundleIdentifier)
                }
                if opened.0 > 0 || opened.1 != nil {
                    onApplicationOpened(opened.0, opened.1)
                }
            }
            let after = await Self.focusSummary()
            DiagnosticLog.info("act", "open(name=\"\(name)\" bundle=\(resolved.bundleIdentifier ?? "nil") path=\(resolved.url.path)) before{ \(before) } after{ \(after) }")
            return ActionOutcome(targetDescription: "打开应用「\(name)」")

        case .menu(let rawPath):
            let path = rawPath.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard (2...4).contains(path.count),
                  path.allSatisfy({
                      !$0.isEmpty && $0.count <= 80 &&
                      !$0.contains("\n") && !$0.contains("\r") && !$0.contains("\0") &&
                      $0 != "." && $0 != ".."
                  }) else {
                throw ActionExecutionError.invalidAction("菜单路径无效")
            }
            guard !dryRun else { return ActionOutcome() }
            try requireAccessibility()
            let before = await Self.focusSummary()
            // 通过辅助功能直接触发菜单项：不注入任何快捷键，不猜坐标。
            let outcome = await MainActor.run { AccessibilityMenuInvoker.invoke(path: path) }
            let appText = "\(outcome.appName ?? "nil")[\(outcome.appBundleID ?? "nil")]"
            let after = await Self.focusSummary()
            let pathText = path.joined(separator: " › ")
            guard outcome.success else {
                DiagnosticLog.info("act", "menu(path=\"\(pathText)\" app=\(appText) failed detail=\(outcome.detail)) before{ \(before) } after{ \(after) }")
                if outcome.unresponsive {
                    throw ActionExecutionError.targetAppUnresponsive(app: outcome.appName ?? "目标应用", detail: outcome.detail)
                }
                throw ActionExecutionError.menuInvocationFailed(outcome.detail)
            }
            DiagnosticLog.info("act", "menu(path=\"\(pathText)\" app=\(appText) via=ax(\(outcome.detail))) before{ \(before) } after{ \(after) }")
            return ActionOutcome(targetDescription: "菜单「\(pathText)」")

        case .scroll(let x, let y, let dx, let dy):
            let point: CGPoint
            do {
                point = try frame.geometry.globalPoint(normalizedX: x, normalizedY: y)
            } catch {
                throw ActionExecutionError.invalidAction("滚动坐标超出范围")
            }
            guard dx != 0 || dy != 0 else {
                throw ActionExecutionError.invalidAction("滚动量不能同时为 0")
            }
            guard !dryRun else { return ActionOutcome() }
            try requireAccessibility()
            let before = await Self.focusSummary()
            if let pointerOverlay {
                await pointerOverlay.movePointer(to: point)
            }
            // 滚轮事件依赖指针位置：短暂借用系统指针完成滚动后立即归位。
            try withBorrowedPointer(at: point) {
                try postScroll(at: point, dx: dx, dy: dy)
            }
            if let pointerOverlay {
                await pointerOverlay.flashPointer(.scroll)
            }
            let after = await Self.focusSummary()
            DiagnosticLog.info("act", "scroll(global=\(Int(point.x)),\(Int(point.y)) dx=\(dx) dy=\(dy) via=pointer-borrow) before{ \(before) } after{ \(after) }")
            return ActionOutcome()

        case .wait(let ms):
            guard (50...3000).contains(ms) else {
                throw ActionExecutionError.invalidAction("等待时长超出范围")
            }
            guard !dryRun else { return ActionOutcome() }
            do {
                try await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            } catch {
                throw ActionExecutionError.cancelled
            }
            return ActionOutcome()
        }
    }

    // MARK: - Diagnostics

    /// 记录动作前后的焦点状态：合成的键鼠事件只会被当前 key window 接收；
    /// 如果 `ownKey` 非 nil（SayDo 自己的 HUD 面板仍持有 key window），按键就会落进 HUD 而不是目标应用。
    private static func focusSummary() async -> String {
        await MainActor.run {
            let front = NSWorkspace.shared.frontmostApplication
            let frontName = front?.localizedName ?? "nil"
            let frontBundle = front?.bundleIdentifier ?? "nil"
            let frontPID = front?.processIdentifier ?? -1
            // 用 NSApplication.shared 而不是 NSApp：在没有走 NSApplicationMain 的场景（测试/工具）里 NSApp 可能尚未初始化。
            let ownKey: String
            if let keyWindow = NSApplication.shared.keyWindow {
                ownKey = "\(type(of: keyWindow))#\(keyWindow.windowNumber) isKey=\(keyWindow.isKeyWindow)"
            } else {
                ownKey = "nil"
            }
            return "front=\(frontName)[\(frontBundle)#\(frontPID)] ownKey=\(ownKey) secureInput=\(IsSecureEventInputEnabled()) ax=\(AXIsProcessTrusted())"
        }
    }

    // MARK: - Permission

    private func requireAccessibility() throws {
        guard AXIsProcessTrusted() else {
            throw ActionExecutionError.accessibilityPermissionRequired
        }
    }

    private func makeSource() -> CGEventSource? {
        CGEventSource(stateID: .hidSystemState) ?? CGEventSource(stateID: .privateState)
    }

    // MARK: - Mouse

    /// AX 无法完成的自绘区域点击：先保存指针位置，冻结“手→指针”的关联，把指针瞬移到目标点完成点击，
    /// 再瞬移回原处并恢复关联。冻结可避免用户在这几十毫秒里的手部移动被带入点击；结束后指针位置与之前完全一致。
    private func postClickWithBorrowedPointer(at point: CGPoint, button: MouseButton, count: Int) throws {
        try withBorrowedPointer(at: point) {
            try postTap(at: point, button: button, count: count)
        }
    }

    private func withBorrowedPointer(at point: CGPoint, _ body: () throws -> Void) rethrows {
        let saved = CGEvent(source: nil)?.location
        let needsBorrow = saved != nil && saved! != point
        if needsBorrow {
            CGAssociateMouseAndMouseCursorPosition(0)
            CGWarpMouseCursorPosition(point)
            usleep(12_000)
        }
        defer {
            if needsBorrow, let saved {
                CGWarpMouseCursorPosition(saved)
                _ = CGAssociateMouseAndMouseCursorPosition(1)
            }
        }
        try body()
    }

    private func postTap(at point: CGPoint, button: MouseButton, count: Int) throws {
        let source = makeSource()
        let downType: CGEventType
        let upType: CGEventType
        let cgButton: CGMouseButton
        switch button {
        case .left:
            downType = .leftMouseDown
            upType = .leftMouseUp
            cgButton = .left
        case .right:
            downType = .rightMouseDown
            upType = .rightMouseUp
            cgButton = .right
        }

        try postMouse(type: .mouseMoved, at: point, button: cgButton, clickState: 0, source: source)
        usleep(8_000)

        for clickIndex in 1...max(1, count) {
            try postMouse(type: downType, at: point, button: cgButton, clickState: Int64(clickIndex), source: source)
            usleep(20_000)
            try postMouse(type: upType, at: point, button: cgButton, clickState: Int64(clickIndex), source: source)
            if clickIndex < count {
                usleep(60_000)
            }
        }
    }

    private func postMouse(
        type: CGEventType,
        at point: CGPoint,
        button: CGMouseButton,
        clickState: Int64,
        source: CGEventSource?
    ) throws {
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) else {
            throw ActionExecutionError.eventCreationFailed("鼠标事件")
        }
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        // 显式清空修饰键：此前发过的 Command 组合键会残留到 .hidSystemState，
        // 不清空的话后续点击会变成 Cmd+点击。
        event.flags = []
        if clickState > 0 {
            event.setIntegerValueField(.mouseEventClickState, value: clickState)
        }
        event.post(tap: .cghidEventTap)
    }

    private func postScroll(at point: CGPoint, dx: Double, dy: Double) throws {
        let source = makeSource()
        try postMouse(type: .mouseMoved, at: point, button: .left, clickState: 0, source: source)
        usleep(10_000)

        guard let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .line,
            wheelCount: 2,
            wheel1: Int32(dy.rounded()),
            wheel2: Int32(dx.rounded()),
            wheel3: 0
        ) else {
            throw ActionExecutionError.eventCreationFailed("滚轮事件")
        }
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        event.flags = []
        event.post(tap: .cghidEventTap)
    }

    // MARK: - Keyboard

    /// 按键/输入后的冷却：让目标应用（尤其文本编辑这类 NSDocument 应用）先完成内部保存与用户活动回调，
    /// 再执行同一计划里的下一个动作，避免紧邻的 Cmd+S 触发应用死锁。
    private static func cooldownAfterKeyboardInput() async throws {
        do {
            try await Task.sleep(nanoseconds: UInt64(keyInputCooldownMilliseconds) * 1_000_000)
        } catch {
            throw ActionExecutionError.cancelled
        }
    }

    /// 点击后到下一个动作（通常是输入）之间的短暂稳定时间：等界面完成焦点切换/弹层出现。
    private static func settleAfterTap() async throws {
        do {
            try await Task.sleep(nanoseconds: UInt64(tapFocusSettleMilliseconds) * 1_000_000)
        } catch {
            throw ActionExecutionError.cancelled
        }
    }

    private func postKey(_ combo: KeyCombo, keyCode: CGKeyCode) throws {
        let source = makeSource()
        var flags: CGEventFlags = []
        if combo.modifiers.contains(.command) { flags.insert(.maskCommand) }
        if combo.modifiers.contains(.control) { flags.insert(.maskControl) }
        if combo.modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if combo.modifiers.contains(.shift) { flags.insert(.maskShift) }

        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            throw ActionExecutionError.eventCreationFailed("键盘事件")
        }
        down.flags = flags
        up.flags = flags
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        down.post(tap: .cghidEventTap)
        usleep(6_000)
        up.post(tap: .cghidEventTap)
    }

    private func postUnicodeText(_ text: String) throws {
        let source = makeSource()
        for chunk in Self.unicodeChunks(text, maxUTF16Units: 20) {
            let units = Array(chunk.utf16)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                throw ActionExecutionError.eventCreationFailed("文本输入事件")
            }
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
            up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
            // 关键：必须显式清空 flags。发过 cmd+a / cmd+n 等组合键后，.hidSystemState 会残留
            // Command 位，新建的文本事件会继承成 Cmd+字母快捷键，导致“输入文本”完全不生效。
            down.flags = []
            up.flags = []
            units.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
                    up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
                }
            }
            down.post(tap: .cghidEventTap)
            usleep(3_000)
            up.post(tap: .cghidEventTap)
            usleep(2_000)
        }
    }

    /// CGEvent 单次 Unicode 字符串最多稳定承载约 20 个 UTF-16 单元；按字素簇切块，不拆开字符。
    private static func unicodeChunks(_ text: String, maxUTF16Units: Int) -> [String] {
        var chunks: [String] = []
        var current = ""
        var currentUnits = 0
        for character in text {
            let size = String(character).utf16.count
            if currentUnits + size > maxUTF16Units, !current.isEmpty {
                chunks.append(current)
                current = ""
                currentUnits = 0
            }
            current.append(character)
            currentUnits += size
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    /// 向当前系统焦点控件输入文字前，确认它确实是文本输入控件。
    ///
    /// 只在“明确拿到焦点元素且角色不是输入类”时拦截（例如焦点停在网页容器 AXGroup 上，盲打不会写入任何输入框）；
    /// 查询本身失败（AX noValue -25212、cannotComplete -25204、属性不支持等）或读不到角色时一律放行：
    /// 微信等自绘界面根本不暴露辅助功能焦点信息，若把“查不到”当“未聚焦”拦截，文字会永远写不进去。
    /// 返回应当拦截时焦点元素的角色；返回 nil 表示放行。
    static func textInputFocusRejectionRole(error: AXError, role: String?) -> String? {
        guard error == .success, let role else { return nil }
        guard !AccessibilityElementCollector.textInputRoles.contains(role) else { return nil }
        return role
    }

    /// 输入前焦点校验：焦点切换可能比点击事件稍晚生效，失败时短暂等待后重试几次。
    private static func requireTextInputFocusWithRetry() async throws {
        var lastError: ActionExecutionError?
        for attempt in 0..<typeFocusCheckAttempts {
            do {
                try requireTextInputFocus()
                if attempt > 0 {
                    DiagnosticLog.info("act", "type focus ready after \(attempt) retries")
                }
                return
            } catch let error as ActionExecutionError {
                lastError = error
                guard attempt < typeFocusCheckAttempts - 1 else { break }
                do {
                    try await Task.sleep(nanoseconds: UInt64(typeFocusCheckIntervalMilliseconds) * 1_000_000)
                } catch {
                    throw ActionExecutionError.cancelled
                }
            }
        }
        if let lastError {
            throw lastError
        }
    }

    private static func requireTextInputFocus() throws {
        let system = AXUIElementCreateSystemWide()
        var value: AnyObject?
        let error = AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value)
        var focused: AXUIElement?
        var role: String?
        if error == .success, let raw = value, CFGetTypeID(raw) == AXUIElementGetTypeID() {
            let element = raw as! AXUIElement
            focused = element
            role = Self.axString(element, kAXRoleAttribute)
        }
        if let rejectedRole = Self.textInputFocusRejectionRole(error: error, role: role), let element = focused {
            let subrole = Self.axString(element, kAXSubroleAttribute) ?? ""
            let title = Self.axString(element, kAXTitleAttribute) ?? ""
            let placeholder = Self.axString(element, "AXPlaceholderValue") ?? ""
            let label = Self.logSafe([title, placeholder].first { !$0.isEmpty } ?? "", limit: 24)
            let detail = "焦点角色 \(rejectedRole)\(subrole.isEmpty ? "" : "/\(subrole)")\(label.isEmpty ? "" : "「\(label)」")"
            throw ActionExecutionError.typeTargetNotFocused(detail)
        }
        if error != .success {
            // 查询失败不拦截（应用未暴露辅助功能焦点信息），但仍记录以便排查输入未生效的原因。
            let reason = error == .noValue ? "noValue -25212" : "AX error \(error.rawValue)"
            DiagnosticLog.info("act", "type focus check skipped: \(reason)")
        }
    }

    private static func axString(_ element: AXUIElement, _ name: String) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func logSafe(_ text: String, limit: Int = 140) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    private static func keyCode(for key: KeyCombo.Key) throws -> CGKeyCode {
        switch key {
        case .character(let character):
            if let code = characterKeyCodes[character] {
                return code
            }
        case .named(let name):
            if let code = namedKeyCodes[name] {
                return code
            }
        }
        throw ActionExecutionError.invalidAction("按键没有对应的系统键码")
    }

    private static let characterKeyCodes: [Character: CGKeyCode] = [
        "a": CGKeyCode(kVK_ANSI_A), "b": CGKeyCode(kVK_ANSI_B), "c": CGKeyCode(kVK_ANSI_C),
        "d": CGKeyCode(kVK_ANSI_D), "e": CGKeyCode(kVK_ANSI_E), "f": CGKeyCode(kVK_ANSI_F),
        "g": CGKeyCode(kVK_ANSI_G), "h": CGKeyCode(kVK_ANSI_H), "i": CGKeyCode(kVK_ANSI_I),
        "j": CGKeyCode(kVK_ANSI_J), "k": CGKeyCode(kVK_ANSI_K), "l": CGKeyCode(kVK_ANSI_L),
        "m": CGKeyCode(kVK_ANSI_M), "n": CGKeyCode(kVK_ANSI_N), "o": CGKeyCode(kVK_ANSI_O),
        "p": CGKeyCode(kVK_ANSI_P), "q": CGKeyCode(kVK_ANSI_Q), "r": CGKeyCode(kVK_ANSI_R),
        "s": CGKeyCode(kVK_ANSI_S), "t": CGKeyCode(kVK_ANSI_T), "u": CGKeyCode(kVK_ANSI_U),
        "v": CGKeyCode(kVK_ANSI_V), "w": CGKeyCode(kVK_ANSI_W), "x": CGKeyCode(kVK_ANSI_X),
        "y": CGKeyCode(kVK_ANSI_Y), "z": CGKeyCode(kVK_ANSI_Z),
        "0": CGKeyCode(kVK_ANSI_0), "1": CGKeyCode(kVK_ANSI_1), "2": CGKeyCode(kVK_ANSI_2),
        "3": CGKeyCode(kVK_ANSI_3), "4": CGKeyCode(kVK_ANSI_4), "5": CGKeyCode(kVK_ANSI_5),
        "6": CGKeyCode(kVK_ANSI_6), "7": CGKeyCode(kVK_ANSI_7), "8": CGKeyCode(kVK_ANSI_8),
        "9": CGKeyCode(kVK_ANSI_9),
    ]

    private static let namedKeyCodes: [String: CGKeyCode] = [
        "return": CGKeyCode(kVK_Return),
        "escape": CGKeyCode(kVK_Escape),
        "tab": CGKeyCode(kVK_Tab),
        "space": CGKeyCode(kVK_Space),
        "delete": CGKeyCode(kVK_Delete),
        "forwarddelete": CGKeyCode(kVK_ForwardDelete),
        "up": CGKeyCode(kVK_UpArrow),
        "down": CGKeyCode(kVK_DownArrow),
        "left": CGKeyCode(kVK_LeftArrow),
        "right": CGKeyCode(kVK_RightArrow),
        "home": CGKeyCode(kVK_Home),
        "end": CGKeyCode(kVK_End),
        "pageup": CGKeyCode(kVK_PageUp),
        "pagedown": CGKeyCode(kVK_PageDown),
    ]
}
