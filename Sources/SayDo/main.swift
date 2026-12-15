import AppKit

// 在 NSApplication 初始化之前记录当时的前台外部应用。由 `open` 启动时，系统可能在
// `didFinishLaunching` 之前就把 SayDo 当成前台应用，之后再读就找不到“用户原本在哪个应用里”；
// 这份记录作为指令框选择目标应用的回退来源（FocusCoordinator）。
let launchFrontmost = NSWorkspace.shared.frontmostApplication
let launchTargetPID: pid_t? = launchFrontmost.flatMap {
    $0.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : $0.processIdentifier
}
let launchTargetBundleID: String? = launchTargetPID == nil ? nil : launchFrontmost?.bundleIdentifier

let application = NSApplication.shared
let appDelegate = AppDelegate(
    launchTargetPID: launchTargetPID,
    launchTargetBundleID: launchTargetBundleID
)
application.delegate = appDelegate
application.setActivationPolicy(.accessory)

// NSApplication.delegate 是 weak；显式延长生命周期，避免 release 优化后在 run() 前被释放。
withExtendedLifetime(appDelegate) {
    application.run()
}
