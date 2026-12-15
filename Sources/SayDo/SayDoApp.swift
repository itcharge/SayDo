import AppKit
import Carbon.HIToolbox
import SayDoCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel?
    private var hud: HUDController?
    private var focus: FocusCoordinator?
    private var statusBar: MenuBarController?
    private var settingsController: SettingsWindowController?
    private var onboardingController: OnboardingWindowController?
    private var virtualCursor: VirtualCursorController?
    private var voiceController: VoiceController?
    /// 由“重启并检查”拉起的新实例会带这个参数：启动后优先展示权限窗口，让用户看到重新读取的状态。
    private let recheckPermissionsOnLaunch = CommandLine.arguments.contains(AppRelaunch.recheckArgument)
    /// 进程启动瞬间的前台外部应用（main.swift 在 NSApplication 初始化前记录）。
    private let launchTargetPID: pid_t?
    private let launchTargetBundleID: String?

    init(launchTargetPID: pid_t? = nil, launchTargetBundleID: String? = nil) {
        self.launchTargetPID = launchTargetPID
        self.launchTargetBundleID = launchTargetBundleID
        super.init()
    }

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        DiagnosticLog.enable()
        installMainMenu()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        DiagnosticLog.info(
            "app",
            "===== launch SayDo \(version) pid=\(ProcessInfo.processInfo.processIdentifier) args=[\(CommandLine.arguments.dropFirst().joined(separator: " "))] macOS=\(ProcessInfo.processInfo.operatingSystemVersionString) bundle=\(Bundle.main.bundlePath) launchTarget=\(launchTargetBundleID ?? "nil")#\(launchTargetPID ?? -1) ====="
        )
        let model = AppModel()
        let hud = HUDController(model: model)
        let focus = FocusCoordinator(
            launchTargetPID: launchTargetPID,
            launchTargetBundleID: launchTargetBundleID
        )
        let settings = SettingsWindowController(model: model)
        let onboarding = OnboardingWindowController(model: model)
        let virtualCursor = VirtualCursorController()
        let voice = VoiceController(model: model)
        model.pointerOverlay = virtualCursor

        model.presentRunningHUD = { [weak hud] in
            hud?.presentRunningHUD()
        }
        model.hideHUD = { [weak hud, weak self] in
            hud?.hide()
            self?.hideAppIfIdle()
        }
        model.yieldFocus = { [weak focus] in
            await focus?.yieldFocus()
        }
        model.refocusTargetApp = { [weak focus] in
            await focus?.refocusTargetApp()
        }
        model.noteOpenedApp = { [weak focus] pid, bundle in
            focus?.rememberOpenedApp(pid: pid, bundleID: bundle)
        }
        model.openSettings = { [weak self] in
            self?.showSettings()
        }
        model.openOnboarding = { [weak self] in
            self?.showOnboarding()
        }
        model.captureTarget = { [weak focus] in
            focus?.captureTarget()
        }
        model.cancelVoiceCapture = { [weak voice] in
            voice?.cancelFromUser()
        }
        model.abortVoiceCapture = { [weak voice] in
            voice?.abortFromModel()
        }
        model.toggleVoiceButton = { [weak voice] in
            voice?.handleVoiceButtonClick()
        }

        // 全局热键：⌃⌥Space 轻点打开/收起指令框；语音聆听由指令框里的麦克风按钮触发。
        let hotKeyRegistered = GlobalHotKey.shared.register(
            keyCode: UInt32(kVK_Space),
            modifiers: UInt32(controlKey | optionKey)
        )
        model.shortcutHint = hotKeyRegistered ? "⌃⌥Space" : "菜单栏图标"
        GlobalHotKey.shared.onPressed = { [weak model] in
            model?.toggleCommandEntryFromHotKey()
        }
        GlobalHotKey.shared.onEscape = { [weak voice] in
            voice?.handleEscape()
        }
        if !hotKeyRegistered {
            NSLog("SayDo: 无法注册全局热键 ⌃⌥Space，请从菜单栏图标打开指令框。")
        }

        let statusBar = MenuBarController(
            model: model,
            hotKeyAvailable: hotKeyRegistered,
            actions: MenuBarController.Actions(
                openCommand: { [weak self] in self?.openCommandFromMenu() },
                stopRun: { [weak model] in model?.stop() },
                openSettings: { [weak self] in self?.showSettings() },
                openOnboarding: { [weak self] in self?.showOnboarding() },
                openLogs: { [weak self] in self?.openDiagnosticsLog() },
                quit: { NSApp.terminate(nil) }
            )
        )

        self.model = model
        self.hud = hud
        self.focus = focus
        self.settingsController = settings
        self.onboardingController = onboarding
        self.virtualCursor = virtualCursor
        self.voiceController = voice
        self.statusBar = statusBar

        model.migrateLegacyKeychainIfNeeded()

        // 双击 .app 时（尤其是菜单栏图标被 Bartender 等工具收起时）必须马上有可见反馈：
        // 权限未就绪先弹引导窗口，否则打开指令 HUD。
        Task { @MainActor [weak self] in
            self?.showInitialUI()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        DiagnosticLog.info("app", "===== terminate pid=\(ProcessInfo.processInfo.processIdentifier) =====")
        virtualCursor?.hidePointer()
        voiceController?.shutdown()
        GlobalHotKey.shared.unregister()
    }

    /// 应用已在运行时再次双击 .app / 在访达中打开，也要给出可见反馈。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let model, let hud else { return false }
        DiagnosticLog.info("app", "reopen hasVisibleWindows=\(flag) running=\(model.isRunning) phase=\(model.hudPhase)")
        if model.isRunning {
            hud.presentRunningHUD()
        } else if model.hudPhase == .hidden {
            presentEntryOrOnboarding(activateApp: true)
        } else {
            hud.presentRunningHUD()
        }
        return false
    }

    // MARK: - Main menu

    /// LSUIElement 菜单栏应用默认没有主菜单；没有 Edit 菜单的 ⌘V/⌘C/⌘X/⌘A 快捷键时，
    /// SwiftUI 的 TextField / SecureField 收不到 `paste:` 等响应链动作，键盘粘贴会失效。
    /// 这里安装一个隐藏主菜单，菜单栏不显示，但快捷键照常分发给当前第一响应者。
    private func installMainMenu() {
        let mainMenu = NSMenu(title: "SayDo")

        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "SayDo")
        appMenu.addItem(
            withTitle: "退出 SayDo",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        let undoItem = NSMenuItem(
            title: "撤销",
            action: Selector(("undo:")),
            keyEquivalent: "z"
        )
        editMenu.addItem(undoItem)
        let redoItem = NSMenuItem(
            title: "重做",
            action: Selector(("redo:")),
            keyEquivalent: "z"
        )
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(
            withTitle: "剪切",
            action: #selector(NSText.cut(_:)),
            keyEquivalent: "x"
        )
        editMenu.addItem(
            withTitle: "拷贝",
            action: #selector(NSText.copy(_:)),
            keyEquivalent: "c"
        )
        let pasteItem = NSMenuItem(
            title: "粘贴",
            action: #selector(NSText.paste(_:)),
            keyEquivalent: "v"
        )
        editMenu.addItem(pasteItem)
        editMenu.addItem(
            withTitle: "全选",
            action: #selector(NSText.selectAll(_:)),
            keyEquivalent: "a"
        )
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Launch / reopen feedback

    private func showInitialUI() {
        guard let model else { return }
        guard !model.isRunning, model.hudPhase == .hidden else { return }
        if recheckPermissionsOnLaunch {
            DiagnosticLog.info("app", "启动参数要求重启后检查权限，优先显示权限与引导")
            showOnboarding()
        } else {
            presentEntryOrOnboarding(activateApp: true)
        }
    }

    private func presentEntryOrOnboarding(activateApp: Bool) {
        let snapshot = SystemPermissions.snapshot()
        DiagnosticLog.info(
            "app",
            "initialUI readyForTextRun=\(snapshot.isReadyForTextRun) ax=\(snapshot.accessibility.rawValue) screen=\(snapshot.screenRecording.rawValue) mic=\(snapshot.microphone.rawValue)"
        )
        if snapshot.isReadyForTextRun {
            showCommandEntry(activateApp: activateApp)
        } else {
            showOnboarding()
        }
    }

    private func showCommandEntry(activateApp: Bool) {
        guard let model, let hud, let focus else { return }
        guard !model.isRunning, model.hudPhase != .command, model.voice.phase == .idle else { return }
        focus.captureTarget()
        if activateApp {
            NSApp.activate()
        }
        hud.showCommand()
    }

    private func hideAppIfIdle() {
        guard let model, !model.isRunning, model.hudPhase == .hidden else { return }
        if settingsController?.isVisible == true || onboardingController?.isVisible == true {
            return
        }
        NSApp.hide(nil)
    }

    // MARK: - Command entry

    private func openCommandFromMenu() {
        showCommandEntry(activateApp: false)
    }

    // MARK: - Secondary windows

    private func openDiagnosticsLog() {
        DiagnosticLog.enable()
        let url = DiagnosticLog.defaultFileURL()
        DiagnosticLog.info("app", "用户从菜单打开诊断日志 \(url.path)")
        if !NSWorkspace.shared.open(url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func showSettings() {
        dismissIdleHUD()
        settingsController?.show()
    }

    private func showOnboarding() {
        dismissIdleHUD()
        onboardingController?.show()
    }

    /// 打开设置或引导前收起空闲状态下的 HUD，避免浮层遮挡普通窗口。
    private func dismissIdleHUD() {
        guard let model, !model.isRunning else { return }
        switch model.hudPhase {
        case .command:
            model.cancelCommandEntry()
        case .finished, .annotated:
            model.dismissResult()
        case .voice:
            model.stop()
        case .hidden, .running, .reviewing:
            break
        }
    }
}
