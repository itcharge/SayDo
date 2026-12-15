import CryptoKit
import Foundation

/// 本地诊断日志（追加写入 `~/Library/Application Support/SayDo/logs/saydo.log`）。
///
/// 只在应用装配时调用 `enable()`；单元测试默认不启用，不会写用户目录。
/// 约定：日志不写 API Key、输入文本原文、截图内容；`displaySummary` 类摘要只保留字数/动作类型。
public enum DiagnosticLog {
    public enum Level: String, Sendable {
        case debug = "DEBUG"
        case info = "INFO"
        case warn = "WARN"
        case error = "ERROR"
    }

    private static let state = State()

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var fileURL: URL?
    }

    public static func defaultFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("SayDo", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("saydo.log", isDirectory: false)
    }

    /// 启用日志。文件超过 2 MB 时滚动为 `saydo.log.1`。
    public static func enable(fileURL: URL? = nil) {
        let url = fileURL ?? defaultFileURL()
        state.lock.lock()
        defer { state.lock.unlock() }
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        rotateIfNeeded(at: url)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(
                atPath: url.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
        }
        state.fileURL = url
    }

    public static func disable() {
        state.lock.lock()
        state.fileURL = nil
        state.lock.unlock()
    }

    public static var isEnabled: Bool {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.fileURL != nil
    }

    public static func debug(_ category: String, _ message: @autoclosure () -> String) {
        log(.debug, category, message())
    }

    public static func info(_ category: String, _ message: @autoclosure () -> String) {
        log(.info, category, message())
    }

    public static func warn(_ category: String, _ message: @autoclosure () -> String) {
        log(.warn, category, message())
    }

    public static func error(_ category: String, _ message: @autoclosure () -> String) {
        log(.error, category, message())
    }

    public static func log(_ level: Level, _ category: String, _ message: @autoclosure () -> String) {
        state.lock.lock()
        let url = state.fileURL
        state.lock.unlock()
        guard let url else { return }

        let line = "\(timestamp()) [\(level.rawValue)] [\(category)] \(message())\n"
        guard let data = line.data(using: .utf8) else { return }

        state.lock.lock()
        defer { state.lock.unlock() }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                // 日志失败不影响主流程。
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func rotateIfNeeded(at url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber,
              size.intValue > 2_000_000 else {
            return
        }
        let backup = url.appendingPathExtension("1")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.moveItem(at: url, to: backup)
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter.string(from: Date())
    }
}

/// 截屏 JPEG 数据的短指纹：用于判断前后两步的画面是否完全一致，不保存图片本身。
public enum FrameFingerprint {
    public static func digest(of data: Data) -> String {
        let hash = SHA256.hash(data: data)
        return hash.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
