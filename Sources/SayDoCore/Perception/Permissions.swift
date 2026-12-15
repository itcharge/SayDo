import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

public enum PermissionKind: String, CaseIterable, Sendable {
    case accessibility
    case screenRecording
    case microphone

    public var title: String {
        switch self {
        case .accessibility: return "辅助功能"
        case .screenRecording: return "屏幕录制"
        case .microphone: return "麦克风"
        }
    }

    public var purpose: String {
        switch self {
        case .accessibility:
            return "用于执行点击、输入、按键，并读取焦点以保护目标应用。"
        case .screenRecording:
            return "用于观察当前屏幕，把压缩截图交给你选择的模型规划下一步。"
        case .microphone:
            return "用于语音输入；音频只在内存中处理，不写入磁盘。"
        }
    }

    public var isRequiredForTextRun: Bool {
        self == .accessibility || self == .screenRecording
    }
}

public enum PermissionState: String, Sendable, Equatable {
    case granted
    case notDetermined
    case denied
    case restricted

    public var title: String {
        switch self {
        case .granted: return "已授权"
        case .notDetermined: return "未请求"
        case .denied: return "未授权"
        case .restricted: return "受系统限制"
        }
    }

    public var isGranted: Bool { self == .granted }
}

public struct PermissionsSnapshot: Sendable, Equatable {
    public let accessibility: PermissionState
    public let screenRecording: PermissionState
    public let microphone: PermissionState

    public init(
        accessibility: PermissionState,
        screenRecording: PermissionState,
        microphone: PermissionState
    ) {
        self.accessibility = accessibility
        self.screenRecording = screenRecording
        self.microphone = microphone
    }

    public var isReadyForTextRun: Bool {
        accessibility.isGranted && screenRecording.isGranted
    }

    /// 语音输入只需要麦克风权限（讯飞听写 / OpenAI 语音直连都不依赖系统语音识别权限）。
    public var isReadyForVoice: Bool {
        microphone.isGranted
    }

    public subscript(kind: PermissionKind) -> PermissionState {
        switch kind {
        case .accessibility: return accessibility
        case .screenRecording: return screenRecording
        case .microphone: return microphone
        }
    }
}

/// TCC 权限的检查与请求。系统设置深链只负责把用户带到对应开关。
public enum SystemPermissions {
    public static func snapshot() -> PermissionsSnapshot {
        PermissionsSnapshot(
            accessibility: accessibility(),
            screenRecording: screenRecording(),
            microphone: microphone()
        )
    }

    public static func accessibility(prompt: Bool = false) -> PermissionState {
        // 与 kAXTrustedCheckOptionPrompt 的文档值一致；直接读该全局 var 在 Swift 6 下会报并发安全错误。
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options) ? .granted : .denied
    }

    public static func screenRecording() -> PermissionState {
        CGPreflightScreenCaptureAccess() ? .granted : .denied
    }

    public static func microphone() -> PermissionState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .denied
        }
    }

    /// 触发系统“辅助功能”授权提示；首次授权后通常可在系统设置里直接打开开关。
    @discardableResult
    public static func promptAccessibility() -> PermissionState {
        accessibility(prompt: true)
    }

    /// 触发系统屏幕录制授权提示；授权变化后系统通常要求重启应用。
    @discardableResult
    public static func promptScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// 清除本应用的屏幕录制 TCC 授权记录（等价于 `tccutil reset ScreenCapture <bundle id>`）。
    /// 用于 ad-hoc 重新构建后旧记录与新签名不再匹配、请求授权不再弹窗的情况。
    /// 成功返回 nil，失败返回可直接展示的原因；调用后需要重启应用再重新请求授权。
    @discardableResult
    public static func resetScreenRecordingAuthorization(
        bundleID: String = Bundle.main.bundleIdentifier ?? "com.saydo.mac"
    ) -> String? {
        resetTCC(service: "ScreenCapture", bundleID: bundleID)
    }

    /// 重置指定权限在 TCC 里的记录（屏幕录制 / 麦克风）。
    /// 用于「系统设置里开关已打开但应用仍显示未授权」或之前误点拒绝后不再弹窗的情况；
    /// 重置后需要重启应用再重新请求授权。辅助功能不归 tccutil 管理，返回错误提示。
    @discardableResult
    public static func resetAuthorization(
        _ kind: PermissionKind,
        bundleID: String = Bundle.main.bundleIdentifier ?? "com.saydo.mac"
    ) -> String? {
        switch kind {
        case .screenRecording:
            return resetTCC(service: "ScreenCapture", bundleID: bundleID)
        case .microphone:
            return resetTCC(service: "Microphone", bundleID: bundleID)
        case .accessibility:
            return "辅助功能授权不能在应用内重置，请在“系统设置 › 隐私与安全性 › 辅助功能”中手动开关。"
        }
    }

    private static func resetTCC(service: String, bundleID: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", service, bundleID]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return "无法执行 tccutil：\(error.localizedDescription)"
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let output = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return output.isEmpty
                ? "tccutil 退出码 \(process.terminationStatus)"
                : output
        }
        return nil
    }

    /// 本机可用的音频输入设备数量。Mac mini 等没有内置麦克风的机器上为 0，
    /// 此时即使权限已授权也无法采集语音，需要外接麦克风后再试。
    public static func audioInputDeviceCount() -> Int {
        if #available(macOS 14.0, *) {
            let session = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.microphone],
                mediaType: .audio,
                position: .unspecified
            )
            return session.devices.count
        }
        return AVCaptureDevice.devices(for: .audio).count
    }

    public static func hasAudioInputDevice() -> Bool {
        audioInputDeviceCount() > 0
    }

    public static func promptMicrophone() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    @MainActor
    public static func openSystemSettings(for kind: PermissionKind) {
        let anchor: String
        switch kind {
        case .accessibility: anchor = "Privacy_Accessibility"
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .microphone: anchor = "Privacy_Microphone"
        }
        let raw = "x-apple.systempreferences:com.apple.preference.security?\(anchor)"
        if let url = URL(string: raw) {
            NSWorkspace.shared.open(url)
        }
    }
}
