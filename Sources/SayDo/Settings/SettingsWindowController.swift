import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var window: NSWindow?

    init(model: AppModel) {
        self.model = model
    }

    var isVisible: Bool {
        window?.isVisible == true
    }

    func show() {
        if window == nil {
            let hosting = NSHostingController(rootView: SettingsView(model: model))
            let window = NSWindow(contentViewController: hosting)
            window.title = "SayDo 设置"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 880, height: 640))
            window.minSize = NSSize(width: 800, height: 560)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// NSWindowDelegate 回调由 AppKit 经 ObjC 调用，声明为 nonisolated 再跳回主 Actor，避免执行器检查崩溃。
    nonisolated func windowWillClose(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.handleWindowWillClose()
        }
    }

    private func handleWindowWillClose() {
        // 设置窗口关掉后如果没有任何可见内容，把焦点还给之前的应用。
        if !model.isRunning, model.hudPhase == .hidden {
            NSApp.hide(nil)
        }
    }
}
