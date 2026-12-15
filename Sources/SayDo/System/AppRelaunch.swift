import AppKit
import Foundation

/// 权限检查需要重启应用时使用：等当前实例退出后，再拉起带 `--recheck-permissions` 的新实例。
///
/// 不能先启动新实例再退出旧实例：两个实例短暂并存会争用全局热键 `⌃⌥Space`，
/// 新实例注册失败后整轮运行都会没有热键。因此由 `/bin/sh` 子进程轮询旧 PID，
/// 旧进程真正退出后再 `exec` 启动新实例。
@MainActor
enum AppRelaunch {
    /// 新实例启动后据此优先展示「权限与引导」窗口并重新读取权限状态。
    static let recheckArgument = "--recheck-permissions"

    /// 返回 nil 表示已安排重启（当前实例随后退出）；返回非 nil 为可直接展示的错误原因，此时不会退出。
    static func relaunchForPermissionRecheck(
        terminate: @escaping @MainActor () -> Void
    ) -> String? {
        let bundleURL = Bundle.main.bundleURL
        let launchCommand: [String]

        if bundleURL.pathExtension == "app" {
            // 标准 .app：旧实例退出后用 `open -n` 启动全新实例并传参。
            launchCommand = ["/usr/bin/open", "-n", bundleURL.path, "--args", recheckArgument]
        } else if let ownExecutable = Bundle.main.executableURL {
            // 非 .app 运行（例如直接 swift run）时直接启动自身可执行文件。
            launchCommand = [ownExecutable.path, recheckArgument]
        } else {
            return "找不到应用位置，无法重启。"
        }

        let pid = String(ProcessInfo.processInfo.processIdentifier)
        let script = "while kill -0 \"$1\" 2>/dev/null; do sleep 0.05; done; shift; exec \"$@\""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "saydo-relaunch", pid] + launchCommand
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return "无法启动重启助手：\(error.localizedDescription)"
        }

        // 等当前按钮动作/弹窗收起后再退出；退出后上面的助手才会启动新实例。
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            terminate()
        }
        return nil
    }
}
