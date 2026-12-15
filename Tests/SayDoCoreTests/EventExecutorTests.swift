import CoreGraphics
import Foundation
import Testing
@testable import SayDoCore

@Suite("输入执行器（无需辅助功能权限的校验路径）")
struct EventExecutorTests {
    private let executor = CGEventExecutor()
    private let frame = testFrame(geometry: testGeometry(originX: 0, originY: 0, width: 1000, height: 500, pixelWidth: 1000, pixelHeight: 500))

    @Test("dry-run 对全部动作都不注入、不等待")
    func dryRunNeverInjectsOrWaits() async throws {
        let actions: [PlannedAction] = [
            .tap(x: 500, y: 500, button: .left, count: 1),
            .tap(x: 250, y: 750, button: .right, count: 2),
            .type(text: "你好，SayDo"),
            .key(combo: "cmd+a"),
            .scroll(x: 500, y: 500, dx: 0, dy: -3),
            .openApp(name: "文本编辑"),
            .menu(path: ["格式", "制作纯文本"]),
            .wait(ms: 3000),
            .done,
        ]
        let started = ProcessInfo.processInfo.systemUptime
        for action in actions {
            try await executor.execute(action, using: frame, dryRun: true)
        }
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000
        #expect(elapsedMs < 200, "dry-run 不应等待 3000ms，实际 \(elapsedMs)ms")
    }

    @Test("坐标越界在权限检查与注入之前就被拒绝")
    func rejectsOutOfRangeCoordinatesBeforePermission() async {
        await #expect(throws: ActionExecutionError.invalidAction("点击坐标超出范围")) {
            try await executor.execute(.tap(x: 1001, y: 500, button: .left, count: 1), using: frame, dryRun: false)
        }
        await #expect(throws: ActionExecutionError.invalidAction("滚动坐标超出范围")) {
            try await executor.execute(.scroll(x: 500, y: -1, dx: 0, dy: 1), using: frame, dryRun: false)
        }
        await #expect(throws: ActionExecutionError.invalidAction("点击次数只能是 1 或 2")) {
            try await executor.execute(.tap(x: 500, y: 500, button: .left, count: 3), using: frame, dryRun: true)
        }
    }

    @Test("危险按键组合在注入之前就被拒绝，即使 dry-run")
    func rejectsBlockedKeysBeforePermission() async {
        do {
            try await executor.execute(.key(combo: "delete+shift+cmd"), using: frame, dryRun: false)
            Issue.record("应当拒绝危险组合键")
        } catch let error as ActionExecutionError {
            if case .blockedKey(let combo) = error {
                #expect(combo.contains("Delete"))
            } else {
                Issue.record("错误类型不符：\(error)")
            }
        } catch {
            Issue.record("错误类型不符：\(error)")
        }

        await #expect(throws: ActionExecutionError.invalidAction("按键组合无法解析")) {
            try await executor.execute(.key(combo: "cmd+notakey"), using: frame, dryRun: true)
        }
    }

    @Test("无效的应用名在打开前被拒绝（即使 dry-run）")
    func rejectsInvalidAppName() async {
        await #expect(throws: ActionExecutionError.invalidAction("应用名无效")) {
            try await executor.execute(.openApp(name: "   "), using: frame, dryRun: true)
        }
        await #expect(throws: ActionExecutionError.invalidAction("应用名无效")) {
            try await executor.execute(.openApp(name: "../evil"), using: frame, dryRun: true)
        }
        await #expect(throws: ActionExecutionError.invalidAction("应用名无效")) {
            try await executor.execute(.openApp(name: String(repeating: "a", count: 81)), using: frame, dryRun: true)
        }
    }

    @Test("TextEdit 格式切换项缺失时给出当前文稿状态提示")
    @MainActor
    func menuToggleStateHint() {
        let plain = AccessibilityMenuInvoker.toggleStateHint(wanted: "制作纯文本", available: ["字体", "文本", "制作多信息文本"])
        #expect(plain?.contains("已经是纯文本") == true)
        let rich = AccessibilityMenuInvoker.toggleStateHint(wanted: "制作多信息文本", available: ["字体", "制作纯文本"])
        #expect(rich?.contains("已经是富文本") == true)
        #expect(AccessibilityMenuInvoker.toggleStateHint(wanted: "制作纯文本", available: ["制作纯文本"]) == nil)
        #expect(AccessibilityMenuInvoker.toggleStateHint(wanted: "导出", available: ["制作纯文本"]) == nil)
    }

    @Test("按键/输入后有足够冷却，避免紧邻 Cmd+S 触发 NSDocument 应用死锁")
    func keyboardInputCooldownIsLongEnough() {
        #expect(CGEventExecutor.keyInputCooldownMilliseconds >= 300)
    }

    @Test("无效菜单路径在注入前被拒绝（即使 dry-run）")
    func rejectsInvalidMenuPath() async {
        for badPath in [
            [String](),
            ["格式"],
            ["1", "2", "3", "4", "5"],
            ["格式", "   "],
            ["格式", ".."],
            ["格式", "a\nb"],
            ["格式", String(repeating: "a", count: 81)],
        ] {
            await #expect(throws: ActionExecutionError.invalidAction("菜单路径无效")) {
                try await executor.execute(.menu(path: badPath), using: frame, dryRun: true)
            }
        }
    }

    @Test("按 bundle id 或常见别名解析应用")
    @MainActor
    func resolvesApplicationByBundleIDAndAlias() {
        let textEdit = AppLauncher.resolve("com.apple.TextEdit")
        #expect(textEdit?.bundleIdentifier == "com.apple.TextEdit")
        #expect(textEdit?.url.path.hasSuffix(".app") == true)
        #expect(textEdit?.name.isEmpty == false)

        let finder = AppLauncher.resolve("访达")
        #expect(finder?.bundleIdentifier == "com.apple.finder")
        #expect(AppLauncher.resolve("不存在的应用 XYZ") == nil)
        #expect(AppLauncher.resolve("../Applications/Safari.app") == nil)
    }

    @Test("无效的等待与滚动参数被拒绝")
    func rejectsInvalidWaitAndScroll() async {
        await #expect(throws: ActionExecutionError.invalidAction("等待时长超出范围")) {
            try await executor.execute(.wait(ms: 10), using: frame, dryRun: false)
        }
        await #expect(throws: ActionExecutionError.invalidAction("滚动量不能同时为 0")) {
            try await executor.execute(.scroll(x: 500, y: 500, dx: 0, dy: 0), using: frame, dryRun: false)
        }
    }

    @Test("目标应用无响应错误包含应用名与处理建议")
    func unresponsiveErrorDescription() {
        let error = ActionExecutionError.targetAppUnresponsive(
            app: "文本编辑",
            detail: "hit-error=-25204"
        )
        let message = error.errorDescription ?? ""
        #expect(message.contains("文本编辑"))
        #expect(message.contains("没有响应"))
        #expect(message.contains("-25204"))
        #expect(message.contains("关闭"))
        #expect(message.contains("强制退出"))
        #expect(message.contains("重试"))
    }

    @Test("输入焦点不在文本框时给出明确提示与改法")
    func typeTargetNotFocusedDescription() {
        let error = ActionExecutionError.typeTargetNotFocused("焦点角色 AXGroup「顶部导航」")
        let message = error.errorDescription ?? ""
        #expect(message.contains("输入未生效"))
        #expect(message.contains("AXGroup"))
        #expect(message.contains("元素清单"))
        #expect(message.contains("重新点击") || message.contains("先点击"))
    }

    @Test("焦点查询失败（如微信 AX noValue）不拦截输入，仅在明确拿到非输入角色时拦截")
    func focusCheckOnlyRejectsKnownNonInputRole() {
        // 微信等自绘界面：system-wide 查询返回 noValue(-25212)/cannotComplete(-25204)，必须放行。
        #expect(CGEventExecutor.textInputFocusRejectionRole(error: .noValue, role: nil) == nil)
        #expect(CGEventExecutor.textInputFocusRejectionRole(error: .cannotComplete, role: nil) == nil)
        #expect(CGEventExecutor.textInputFocusRejectionRole(error: .attributeUnsupported, role: nil) == nil)
        // 查询成功但读不到角色：不拦截。
        #expect(CGEventExecutor.textInputFocusRejectionRole(error: .success, role: nil) == nil)
        // 明确拿到文本输入类角色：放行。
        #expect(CGEventExecutor.textInputFocusRejectionRole(error: .success, role: "AXTextField") == nil)
        #expect(CGEventExecutor.textInputFocusRejectionRole(error: .success, role: "AXTextArea") == nil)
        #expect(CGEventExecutor.textInputFocusRejectionRole(error: .success, role: "AXComboBox") == nil)
        // 明确拿到非输入角色（焦点停在网页容器等）：拦截并返回该角色用于提示。
        #expect(CGEventExecutor.textInputFocusRejectionRole(error: .success, role: "AXGroup") == "AXGroup")
        #expect(CGEventExecutor.textInputFocusRejectionRole(error: .success, role: "AXButton") == "AXButton")
    }

    @Test("done 在任何情况下都是无操作")
    func doneIsNoop() async throws {
        try await executor.execute(.done, using: frame, dryRun: false)
    }

    @Test("dry-run 不驱动虚拟鼠标，也不注入任何事件")
    @MainActor
    func dryRunDoesNotDrivePointerOverlay() async throws {
        let spy = SpyPointerOverlay()
        let executor = CGEventExecutor(pointerOverlay: spy)
        let actions: [PlannedAction] = [
            .tap(x: 500, y: 500, button: .left, count: 1),
            .tap(x: 250, y: 250, button: .right, count: 2),
            .scroll(x: 500, y: 500, dx: 0, dy: -3),
            .type(text: "hello"),
        ]
        for action in actions {
            try await executor.execute(action, using: frame, dryRun: true)
        }
        #expect(spy.moves.isEmpty)
        #expect(spy.flashes.isEmpty)
        #expect(!spy.hidden)
    }
}

@MainActor
private final class SpyPointerOverlay: PointerOverlay {
    private(set) var moves: [CGPoint] = []
    private(set) var flashes: [PointerActionKind] = []
    private(set) var hidden = false

    func movePointer(to point: CGPoint) async {
        moves.append(point)
    }

    func flashPointer(_ kind: PointerActionKind) async {
        flashes.append(kind)
    }

    func hidePointer() {
        hidden = true
    }
}
