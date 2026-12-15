import AppKit
import SwiftUI

@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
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
            let view = OnboardingView(model: model) { [weak self] in
                self?.window?.close()
            }
            let hosting = NSHostingController(rootView: view)
            let window = NSWindow(contentViewController: hosting)
            window.title = "权限与引导"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.setContentSize(NSSize(width: 680, height: 648))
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
        if !model.isRunning, model.hudPhase == .hidden {
            NSApp.hide(nil)
        }
    }
}
