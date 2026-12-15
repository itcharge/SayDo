import AppKit
import SayDoCore

/// 菜单栏常驻图标：打开指令框、停止任务、设置、权限引导与退出。
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    struct Actions {
        var openCommand: () -> Void
        var stopRun: () -> Void
        var openSettings: () -> Void
        var openOnboarding: () -> Void
        var openLogs: () -> Void
        var quit: () -> Void
    }

    private let model: AppModel
    private let actions: Actions
    private let statusItem: NSStatusItem
    private let hotKeyAvailable: Bool

    init(model: AppModel, hotKeyAvailable: Bool, actions: Actions) {
        self.model = model
        self.hotKeyAvailable = hotKeyAvailable
        self.actions = actions
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "SayDo")
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageLeading
            // 带文字标题：即使被 Bartender 等菜单栏管理工具收起，取消隐藏后也一眼能认出。
            button.title = "SayDo"
            button.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            button.toolTip = "SayDo — 点击打开菜单；若看不到本图标，请检查 Bartender 等菜单栏管理工具的隐藏区。"
        }

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: "SayDo · \(model.runMode.title)模式", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let phaseItem = NSMenuItem(title: statusLine, action: nil, keyEquivalent: "")
        phaseItem.isEnabled = false
        menu.addItem(phaseItem)

        menu.addItem(.separator())

        let shortcut = model.shortcutHint
        let commandItem = NSMenuItem(
            title: hotKeyAvailable ? "打开指令框（\(shortcut)）" : "打开指令框（热键被占用）",
            action: #selector(handleOpenCommand),
            keyEquivalent: ""
        )
        commandItem.target = self
        commandItem.isEnabled = !model.isRunning
        menu.addItem(commandItem)

        let stopItem = NSMenuItem(title: "停止当前任务", action: #selector(handleStop), keyEquivalent: "")
        stopItem.target = self
        stopItem.isEnabled = model.isRunning
        menu.addItem(stopItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "设置…", action: #selector(handleSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let onboardingItem = NSMenuItem(title: "权限与引导…", action: #selector(handleOnboarding), keyEquivalent: "")
        onboardingItem.target = self
        menu.addItem(onboardingItem)

        let logsItem = NSMenuItem(title: "打开诊断日志…", action: #selector(handleOpenLogs), keyEquivalent: "")
        logsItem.target = self
        menu.addItem(logsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 SayDo", action: #selector(handleQuit), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private var statusLine: String {
        if model.isRunning {
            switch model.hudPhase {
            case .reviewing:
                return "状态：等待你确认计划"
            default:
                return "状态：正在执行任务"
            }
        }
        switch model.hudPhase {
        case .annotated:
            return "状态：标注结果待查看"
        case .finished:
            return "状态：任务结果待查看"
        case .command:
            return "状态：正在输入指令"
        case .voice:
            return "状态：正在语音输入"
        case .hidden, .running, .reviewing:
            return "状态：空闲"
        }
    }

    // MARK: - Actions

    // 注意：NSMenuItem 的 action 由 AppKit/NSMenu 直接经 ObjC 调用，如果方法本身是
    // @MainActor 隔离的，Swift 会在 thunk 里插入执行器检查（本机环境会 EXC_BAD_ACCESS）。
    // 因此全部声明为 nonisolated，只做一次主 Actor 跳转。

    @objc private nonisolated func handleOpenCommand() {
        Task { @MainActor [weak self] in self?.actions.openCommand() }
    }

    @objc private nonisolated func handleStop() {
        Task { @MainActor [weak self] in self?.actions.stopRun() }
    }

    @objc private nonisolated func handleSettings() {
        Task { @MainActor [weak self] in self?.actions.openSettings() }
    }

    @objc private nonisolated func handleOnboarding() {
        Task { @MainActor [weak self] in self?.actions.openOnboarding() }
    }

    @objc private nonisolated func handleOpenLogs() {
        Task { @MainActor [weak self] in self?.actions.openLogs() }
    }

    @objc private nonisolated func handleQuit() {
        Task { @MainActor [weak self] in self?.actions.quit() }
    }
}
