import AppKit
import ApplicationServices
import Foundation

/// 原生应用打开/切换器：用 LaunchServices 打开应用，不依赖 Spotlight 等可被用户改掉的系统快捷键，
/// 也不移动系统指针。只在原生层使用，模型只能提供应用名或 bundle id。
public struct ResolvedApplication: Sendable, Equatable {
    public let name: String
    public let bundleIdentifier: String?
    public let url: URL

    public init(name: String, bundleIdentifier: String?, url: URL) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.url = url
    }
}

@MainActor
public enum AppLauncher {
    /// 打开/切换后等待目标应用能响应辅助功能请求的上限（秒）。
    /// 微信、Chrome 等大型应用冷启动时主线程可能数秒到十几秒都在初始化，期间 AX 请求返回
    /// cannotComplete (-25204)；“启动慢”不等于“卡死”，所以持续轮询等待，超过上限才判定无响应。
    private static let launchResponsivenessTimeoutSeconds: TimeInterval = 20
    private static let launchResponsivenessPollNanoseconds: UInt64 = 300_000_000

    /// 常见中英文应用名 → bundle id 兜底别名，覆盖目录扫描兜底不了的系统组件（如访达）。
    private static let aliases: [String: String] = [
        "文本编辑": "com.apple.TextEdit",
        "textedit": "com.apple.TextEdit",
        "访达": "com.apple.finder",
        "finder": "com.apple.finder",
        "系统设置": "com.apple.systempreferences",
        "系统偏好设置": "com.apple.systempreferences",
        "system settings": "com.apple.systempreferences",
        "system preferences": "com.apple.systempreferences",
        "终端": "com.apple.Terminal",
        "terminal": "com.apple.Terminal",
        "备忘录": "com.apple.Notes",
        "notes": "com.apple.Notes",
        "计算器": "com.apple.calculator",
        "calculator": "com.apple.calculator",
        "活动监视器": "com.apple.ActivityMonitor",
        "activity monitor": "com.apple.ActivityMonitor",
        "预览": "com.apple.Preview",
        "preview": "com.apple.Preview",
        "邮件": "com.apple.mail",
        "mail": "com.apple.mail",
        "日历": "com.apple.iCal",
        "calendar": "com.apple.iCal",
        "提醒事项": "com.apple.reminders",
        "reminders": "com.apple.reminders",
        "照片": "com.apple.Photos",
        "photos": "com.apple.Photos",
        "音乐": "com.apple.Music",
        "music": "com.apple.Music",
        "safari": "com.apple.Safari",
        "safari 浏览器": "com.apple.Safari",
        "chrome": "com.google.Chrome",
        "google chrome": "com.google.Chrome",
        "微信": "com.tencent.xinWeChat",
        "wechat": "com.tencent.xinWeChat",
    ]

    /// 把应用名、bundle id（或带 .app 后缀的目录名）解析成实际 .app；找不到返回 nil。
    public static func resolve(_ rawQuery: String) -> ResolvedApplication? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !query.contains("/"), !query.contains("\\") else { return nil }
        let normalized = query.hasSuffix(".app") ? String(query.dropLast(4)) : query
        guard !normalized.isEmpty else { return nil }

        // 1) 当作 bundle id；或查别名表后用 bundle id。
        var bundleCandidates: [String] = []
        if query.contains(".") {
            bundleCandidates.append(query)
        }
        if let alias = aliases[normalized.lowercased()] {
            bundleCandidates.append(alias)
        }
        var seenBundles = Set<String>()
        for bundleID in bundleCandidates where seenBundles.insert(bundleID).inserted {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                return describe(url: url, bundleID: bundleID, fallbackName: normalized)
            }
        }

        // 2) 扫描常见应用目录里的 .app，匹配文件名 / CFBundleDisplayName / CFBundleName。
        var directories = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/Applications/Utilities",
        ]
        directories.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path)

        let target = normalized
        var visited = Set<String>()
        for directory in directories {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else { continue }
            for entry in entries where entry.hasSuffix(".app") {
                let key = directory + "/" + entry
                guard visited.insert(key).inserted else { continue }
                let url = URL(fileURLWithPath: directory).appendingPathComponent(entry)
                let names = candidateNames(forAppAt: url, fileName: entry)
                let matched = names.contains { name in
                    name.compare(target, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                }
                if matched {
                    return describe(url: url, bundleID: nil, fallbackName: normalized)
                }
            }
        }
        return nil
    }

    /// 打开或切换到应用；已在运行时会激活它。成功后短暂等待窗口出现再返回。
    public static func open(name: String) async throws -> ResolvedApplication {
        guard let resolved = resolve(name) else {
            throw ActionExecutionError.appNotFound(name)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false

        var launchError: Error?
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                NSWorkspace.shared.openApplication(at: resolved.url, configuration: configuration) { _, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
        } catch {
            launchError = error
        }

        // 仅当 openApplication 失败时，才退回到激活已在运行的实例（例如访达常驻进程）；
        // 成功时不要再去激活任意“第一个同 bundle 实例”，否则多实例/旧实例存在时可能激活到卡死的那个。
        if launchError != nil, let bundleID = resolved.bundleIdentifier {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            if let app = running.first(where: { !$0.isTerminated }) {
                app.activate()
                launchError = nil
            }
        }
        if let launchError {
            throw ActionExecutionError.appLaunchFailed(resolved.name, String(describing: launchError).prefix(120).description)
        }

        // 给新窗口/前台切换留一点时间，下一步截图才能看到目标应用。
        try? await Task.sleep(nanoseconds: 350_000_000)
        if let bundleID = resolved.bundleIdentifier,
           let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != bundleID,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
               .first(where: { !$0.isTerminated }) {
            app.activate()
            try? await Task.sleep(nanoseconds: 120_000_000)
        }

        // 打开/切换后等待目标应用能响应辅助功能请求：大型应用冷启动需要时间，期间 NSWorkspace 已返回“成功”，
        // 但 AX 请求仍是 cannotComplete(-25204)。耐心等待到上限，仍无响应才判定为卡死（例如卡在保存对话框），
        // 避免把“启动慢”误报成“卡死”，也避免后续 AX/键盘操作全部超时。
        if let bundleID = resolved.bundleIdentifier {
            let waitStarted = Date()
            var lastAXError = 0
            var hasRunningInstance = false
            var responsive = false
            while true {
                if Task.isCancelled { throw ActionExecutionError.cancelled }
                if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                    .first(where: { !$0.isTerminated }) {
                    hasRunningInstance = true
                    let probe = Self.probeAccessibility(pid: app.processIdentifier)
                    lastAXError = probe.axError
                    if probe.responsive {
                        responsive = true
                        break
                    }
                }
                if Date().timeIntervalSince(waitStarted) >= launchResponsivenessTimeoutSeconds { break }
                try? await Task.sleep(nanoseconds: launchResponsivenessPollNanoseconds)
            }
            let waited = Date().timeIntervalSince(waitStarted)
            if !responsive {
                DiagnosticLog.info(
                    "act",
                    "open wait timeout bundle=\(bundleID) waited=\(String(format: "%.1f", waited))s running=\(hasRunningInstance) ax=\(lastAXError)"
                )
                throw ActionExecutionError.targetAppUnresponsive(
                    app: resolved.name,
                    detail: "等待启动 \(Int(launchResponsivenessTimeoutSeconds)) 秒后仍读取窗口超时（AX \(lastAXError)）"
                )
            }
            if waited >= 1.0 {
                DiagnosticLog.info(
                    "act",
                    "open wait responsive bundle=\(bundleID) waited=\(String(format: "%.1f", waited))s"
                )
            }
            // 冷启动耗时较长时，启动完成瞬间可能没有成为前台；再确认一次激活，保证下一步截图能看到目标应用。
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first(where: { !$0.isTerminated }),
               NSWorkspace.shared.frontmostApplication?.bundleIdentifier != bundleID {
                app.activate()
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            // 应用已能响应 AX，但首个窗口可能还在创建中；最多再等 2 秒让窗口出现，便于下一步截图看到它。
            // 超过这 2 秒仍没有窗口也不算失败（例如微信主窗口关闭后仅驻留菜单栏）。
            let windowDeadline = Date().addingTimeInterval(2.0)
            while Date() < windowDeadline {
                if Task.isCancelled { throw ActionExecutionError.cancelled }
                guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                    .first(where: { !$0.isTerminated }) else { break }
                let probe = Self.probeAccessibility(pid: app.processIdentifier)
                if probe.windowCount > 0 || !probe.responsive { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        return resolved
    }

    /// 读取一次目标应用的 AX 窗口属性，判断应用是否还能响应辅助功能请求；只有 `cannotComplete (-25204)` 视为无响应。
    private static func probeAccessibility(pid: pid_t) -> (responsive: Bool, axError: Int, windowCount: Int) {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.7)
        var value: AnyObject?
        let error = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value)
        if error == .cannotComplete {
            return (false, Int(error.rawValue), 0)
        }
        let windowCount = error == .success ? ((value as? [AXUIElement])?.count ?? 0) : 0
        return (true, Int(error.rawValue), windowCount)
    }

    private static func describe(url: URL, bundleID: String?, fallbackName: String) -> ResolvedApplication {
        let bundle = Bundle(url: url)
        let displayName = (bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.localizedInfoDictionary?["CFBundleName"] as? String)
            ?? (bundle?.infoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.infoDictionary?["CFBundleName"] as? String)
            ?? fallbackName
        return ResolvedApplication(
            name: displayName,
            bundleIdentifier: bundleID ?? bundle?.bundleIdentifier,
            url: url
        )
    }

    private static func candidateNames(forAppAt url: URL, fileName: String) -> [String] {
        var names: [String] = [String(fileName.dropLast(4))]
        if let bundle = Bundle(url: url) {
            if let value = bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String {
                names.append(value)
            }
            if let value = bundle.localizedInfoDictionary?["CFBundleName"] as? String {
                names.append(value)
            }
            if let value = bundle.infoDictionary?["CFBundleDisplayName"] as? String {
                names.append(value)
            }
            if let value = bundle.infoDictionary?["CFBundleName"] as? String {
                names.append(value)
            }
            if let value = bundle.bundleIdentifier {
                names.append(value)
            }
        }
        return names
    }
}
