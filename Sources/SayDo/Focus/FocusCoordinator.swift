import AppKit
import Foundation
import SayDoCore

/// 记录并恢复“目标应用”：HUD 输入前的前台应用，提交任务后把焦点还给它。
/// 按 PID 与 Bundle ID 记忆焦点目标，供提交任务、审批通过或打开应用后归还焦点。
@MainActor
final class FocusCoordinator {
    private var targetPID: pid_t?
    private var targetBundleID: String?

    /// 进程启动瞬间记录到的前台外部应用；由 `open` 启动时它可能在 `didFinishLaunching` 前就被 SayDo 取代。
    private let launchTargetPID: pid_t?
    private let launchTargetBundleID: String?
    /// 运行期间通过 `didActivateApplicationNotification` 观察到的最近一个外部应用。
    private var recentExternalPID: pid_t?
    private var recentExternalBundleID: String?
    private var activationObserver: NSObjectProtocol?

    init(launchTargetPID: pid_t? = nil, launchTargetBundleID: String? = nil) {
        self.launchTargetPID = launchTargetPID
        self.launchTargetBundleID = launchTargetBundleID
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            guard pid != ProcessInfo.processInfo.processIdentifier else { return }
            let bundleID = app.bundleIdentifier
            Task { @MainActor [weak self] in
                self?.recentExternalPID = pid
                self?.recentExternalBundleID = bundleID
            }
        }
    }

    /// 在打开指令框之前调用：记住当前前台的外部应用（忽略 SayDo 自己）。
    /// 若前台已是 SayDo（`open` 启动或点击菜单栏图标时会发生），回退到最近激活的外部应用或启动前记录的应用。
    func captureTarget() {
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           !frontmost.isTerminated {
            remember(frontmost, source: "frontmost")
            return
        }
        if let fallback = fallbackExternalApp() {
            remember(fallback, source: "fallback")
            return
        }
        DiagnosticLog.warn(
            "focus",
            "capture 跳过：当前前台不是外部应用，也没有可回退的外部应用 ownKey=\(Self.ownKeyWindowDescription() ?? "nil")"
        )
    }

    private func remember(_ app: NSRunningApplication, source: String) {
        targetPID = app.processIdentifier
        targetBundleID = app.bundleIdentifier
        DiagnosticLog.info(
            "focus",
            "capture source=\(source) target=\(app.localizedName ?? "?")[\(app.bundleIdentifier ?? "?")#\(app.processIdentifier)] ownKey=\(Self.ownKeyWindowDescription() ?? "nil")"
        )
    }

    /// `open` 动作打开/切换到新的应用后更新目标：之后的 yield/approve 应把焦点交还给这个新应用，
    /// 而不是提交任务时记录的旧前台应用（否则输入文本/快捷键会落到错误的 app 里）。
    func rememberOpenedApp(pid: pid_t, bundleID: String?) {
        guard pid > 0 || bundleID != nil else { return }
        targetPID = pid > 0 ? pid : nil
        targetBundleID = bundleID
        if pid > 0 {
            recentExternalPID = pid
            recentExternalBundleID = bundleID
        }
        DiagnosticLog.info(
            "focus",
            "open 更新目标应用 target=\(bundleID ?? "nil")#\(pid)"
        )
    }

    /// 提交任务后让出焦点：激活目标应用并等待它回到前台且本进程不再持有 key window。
    func yieldFocus() async {
        await activateTarget(reason: "yield")
    }

    /// 用户允许计划后切回目标应用，再执行注入。
    func refocusTargetApp() async {
        await activateTarget(reason: "approve")
    }

    private var targetApp: NSRunningApplication? {
        if let pid = targetPID,
           let app = NSRunningApplication(processIdentifier: pid),
           !app.isTerminated {
            return app
        }
        if let bundleID = targetBundleID,
           let app = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .first(where: { !$0.isTerminated }) {
            return app
        }
        return fallbackExternalApp()
    }

    /// 从最近激活的外部应用与启动前记录的应用中找一个仍存活的。
    private func fallbackExternalApp() -> NSRunningApplication? {
        for pid in [recentExternalPID, launchTargetPID] {
            if let pid,
               let app = NSRunningApplication(processIdentifier: pid),
               !app.isTerminated {
                return app
            }
        }
        if let bundleID = recentExternalBundleID ?? launchTargetBundleID {
            return NSRunningApplication
                .runningApplications(withBundleIdentifier: bundleID)
                .first { !$0.isTerminated }
        }
        return nil
    }

    /// 把键盘焦点真正交还给目标应用。
    ///
    /// 关键：即使 `frontmostApplication` 已经是目标应用，也不能跳过 `activate`。
    /// 非激活 HUD 面板（`.nonactivatingPanel`）可以持有 key window 而不改变 `frontmostApplication`：
    /// 点击「允许这一步」或从指令框提交后，HUD 仍是 key window，此时合成的按键和输入会落到 HUD 自己身上，
    /// 目标应用什么都收不到，模型就会看到画面不变并重复请求同一计划。因此必须先让 HUD 辞去 key window，
    /// 再显式激活目标应用，并确认本进程不再持有 key window。
    private func activateTarget(reason: String) async {
        guard let app = targetApp else {
            // 没有目标应用时也至少让 HUD 放弃 key window，避免按键又被 HUD 自己吃掉。
            if let ownKey = NSApp.keyWindow, ownKey.isKeyWindow {
                DiagnosticLog.warn("focus", "\(reason) 没有目标应用，仅辞去本进程 key window=\(type(of: ownKey))#\(ownKey.windowNumber)")
                ownKey.resignKey()
            } else {
                DiagnosticLog.warn("focus", "\(reason) 跳过：没有记录到目标应用 ownKey=nil")
            }
            return
        }

        let started = ProcessInfo.processInfo.systemUptime
        let before = Self.stateDescription()
        // 先让本进程的 HUD 面板辞去 key window（若它正持有），再激活目标应用。
        if let ownKey = NSApp.keyWindow, ownKey.isKeyWindow {
            DiagnosticLog.info("focus", "\(reason) 先辞去本进程 key window=\(type(of: ownKey))#\(ownKey.windowNumber)")
            ownKey.resignKey()
        }
        app.activate(from: NSRunningApplication.current, options: [])

        let deadline = started + 0.8
        while ProcessInfo.processInfo.systemUptime < deadline {
            let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if frontPID == app.processIdentifier, Self.ownKeyWindowDescription() == nil {
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                DiagnosticLog.info(
                    "focus",
                    "\(reason) ok elapsed=\(elapsed)ms target=\(app.localizedName ?? "?")[\(app.bundleIdentifier ?? "?")#\(app.processIdentifier)] before{ \(before) } after{ \(Self.stateDescription()) }"
                )
                return
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        DiagnosticLog.warn(
            "focus",
            "\(reason) 超时：target=\(app.localizedName ?? "?")[\(app.bundleIdentifier ?? "?")#\(app.processIdentifier)] before{ \(before) } after{ \(Self.stateDescription()) }"
        )
    }

    /// 本进程持有且真正处于 key 状态的窗口（HUD 面板等）；nil 表示键盘事件会进入目标应用。
    private static func ownKeyWindowDescription() -> String? {
        guard let keyWindow = NSApp.keyWindow, keyWindow.isKeyWindow else { return nil }
        return "\(type(of: keyWindow))#\(keyWindow.windowNumber)"
    }

    private static func stateDescription() -> String {
        let front = NSWorkspace.shared.frontmostApplication
        return "front=\(front?.localizedName ?? "nil")[\(front?.bundleIdentifier ?? "nil")#\(front?.processIdentifier ?? -1)] ownKey=\(ownKeyWindowDescription() ?? "nil") appActive=\(NSApp.isActive)"
    }
}
