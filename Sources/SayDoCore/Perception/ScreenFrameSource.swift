import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public enum FrameCaptureError: Error, Equatable, LocalizedError, Sendable {
    case screenRecordingPermissionRequired
    case noDisplay
    case captureFailed(String)
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case .screenRecordingPermissionRequired:
            return "缺少屏幕录制权限，请在权限引导中授权并重启 SayDo。"
        case .noDisplay:
            return "没有可采集的显示器。"
        case .captureFailed(let detail):
            return "屏幕采集失败：\(detail)"
        case .encodingFailed:
            return "屏幕截图编码失败。"
        }
    }
}

/// 动作执行后等待画面变化的结果：用于区分“画面已变化”“超时未变化”和“实现不支持等待”。
public enum FrameChangeOutcome: Sendable, Equatable {
    case changed(FrameSnapshot)
    case unchanged
    case unsupported
}

public protocol FrameProviding: Sendable {
    func capture() async throws -> FrameSnapshot
    /// 动作执行后等待画面相对 `baseline` 发生变化；返回变化后的帧供下一步直接复用。
    func waitForChange(from baseline: FrameSnapshot, timeoutMs: Int, pollMs: Int) async -> FrameChangeOutcome
    /// 最近截取过的画面（旧→新）；用于诊断与变化判断，默认不提供。
    func recentFrames(limit: Int) async -> [FrameSnapshot]
}

public extension FrameProviding {
    /// 默认不额外采屏：按需截图型实现（含测试替身）沿用调用方的原节奏。
    func waitForChange(from baseline: FrameSnapshot, timeoutMs: Int, pollMs: Int) async -> FrameChangeOutcome {
        .unsupported
    }

    func recentFrames(limit: Int) async -> [FrameSnapshot] {
        []
    }
}

/// 单帧采集：ScreenCaptureKit 截取“正在操作的显示器”
/// （前台应用窗口所在屏优先，其次鼠标所在屏，最后主屏），排除 SayDo 自己的窗口，再按上限缩放并编码 JPEG。
/// 隐私模式开启时只保留目标应用自己的窗口，其他区域与密码框在编码前涂黑；找不到目标时整帧涂黑。
/// 连续采屏由 `ScreenStreamSource` 的帧邮箱实现，两者共用这里的隐私遮罩与编码逻辑。
public actor ScreenFrameSource: FrameProviding {
    private let maxSide: Int
    private let jpegQuality: Double
    private var privateMode: Bool
    private var sequence: UInt64 = 0
    /// 最近变化过的画面（含沉降轮询帧），变化门控与诊断复用。
    private var ring = FrameRing(capacity: 8)

    public init(maxSide: Int = 1440, jpegQuality: Double = 0.72, privateMode: Bool = false) {
        self.maxSide = max(256, min(4096, maxSide))
        self.jpegQuality = max(0.3, min(0.95, jpegQuality))
        self.privateMode = privateMode
    }

    /// 运行时切换隐私模式：下一次采屏立即生效。
    public func setPrivateMode(_ enabled: Bool) {
        privateMode = enabled
    }

    public func capture() async throws -> FrameSnapshot {
        guard SystemPermissions.screenRecording().isGranted else {
            throw FrameCaptureError.screenRecordingPermissionRequired
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            let mapped = Self.mapCaptureError(error)
            DiagnosticLog.error("capture", "SCShareableContent 失败：\(mapped.localizedDescription)")
            throw mapped
        }

        // 多显示器时跟随前台应用/鼠标所在的屏，而不是固定主屏，避免截错屏、点错屏。
        let preferredDisplayID = await DisplayResolver.preferredDisplayIDForCurrentContext()
        guard let display = content.displays.first(where: { $0.displayID == preferredDisplayID })
            ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? content.displays.first else {
            throw FrameCaptureError.noDisplay
        }

        let displayFrame = display.frame
        DiagnosticLog.debug(
            "capture",
            "SCK preferredDisplay=\(preferredDisplayID) picked=\(display.displayID) frame=\(Int(displayFrame.width))x\(Int(displayFrame.height))@(\(Int(displayFrame.minX)),\(Int(displayFrame.minY))) displays=\(content.displays.map(\.displayID))"
        )
        let pointWidth = Double(displayFrame.width)
        let pointHeight = Double(displayFrame.height)
        guard pointWidth > 0, pointHeight > 0 else {
            throw FrameCaptureError.noDisplay
        }

        let scale = min(1.0, Double(maxSide) / max(pointWidth, pointHeight))
        let targetWidth = max(1, Int((pointWidth * scale).rounded()))
        let targetHeight = max(1, Int((pointHeight * scale).rounded()))

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
        let filter = SCContentFilter(display: display, excludingWindows: ownWindows)

        let configuration = SCStreamConfiguration()
        configuration.width = targetWidth
        configuration.height = targetHeight
        configuration.showsCursor = false
        configuration.scalesToFit = false
        configuration.preservesAspectRatio = true

        var image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        } catch {
            let mapped = Self.mapCaptureError(error)
            DiagnosticLog.error("capture", "SCScreenshotManager 失败 display=\(display.displayID) target=\(targetWidth)x\(targetHeight)：\(mapped.localizedDescription)")
            throw mapped
        }

        guard image.width > 0, image.height > 0 else {
            throw FrameCaptureError.captureFailed("采集结果为空图")
        }

        if privateMode {
            let redacted = Self.privacyRedacted(image, displayFrame: displayFrame)
                ?? PrivacyMaskApplier.blackImage(width: image.width, height: image.height)
            if let redacted {
                image = redacted
            } else {
                throw FrameCaptureError.encodingFailed
            }
        }

        let jpegData = try Self.encodeJPEG(image, quality: jpegQuality)

        let geometry: DisplayGeometry
        do {
            geometry = try DisplayGeometry(
                displayID: display.displayID,
                originX: Double(displayFrame.origin.x),
                originY: Double(displayFrame.origin.y),
                width: pointWidth,
                height: pointHeight,
                pixelWidth: image.width,
                pixelHeight: image.height
            )
        } catch {
            throw FrameCaptureError.captureFailed("显示器几何无效")
        }

        sequence &+= 1
        let snapshot = FrameSnapshot(
            sequence: sequence,
            capturedAt: Date(),
            imageData: jpegData,
            geometry: geometry
        )
        ring.record(snapshot)
        return snapshot
    }

    /// 最近变化过的画面（旧→新），供诊断与复用判断。
    public func recentFrames(limit: Int = 8) -> [FrameSnapshot] {
        ring.recentFrames(limit: limit)
    }

    /// 动作后轮询截图：画面指纹与动作前不同即返回新帧，超时返回 `.unchanged`。
    /// 用于替代固定等待，既让快应用尽早继续，也让慢应用有足够时间刷新。
    public func waitForChange(from baseline: FrameSnapshot, timeoutMs: Int, pollMs: Int) async -> FrameChangeOutcome {
        guard timeoutMs > 0 else { return .unsupported }
        let baselineDigest = FrameFingerprint.digest(of: baseline.imageData)
        let intervalMs = max(10, min(pollMs, 1000))
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            if Task.isCancelled { return .unchanged }
            try? await Task.sleep(nanoseconds: UInt64(intervalMs) * 1_000_000)
            if Task.isCancelled { return .unchanged }
            guard let candidate = try? await capture() else { continue }
            if FrameFingerprint.digest(of: candidate.imageData) != baselineDigest {
                return .changed(candidate)
            }
        }
        return .unchanged
    }

    /// 隐私模式：以当前最前面的非 SayDo 应用为目标，把其他应用窗口与安全输入框涂黑。
    static func privacyRedacted(_ image: CGImage, displayFrame: CGRect) -> CGImage? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let info = ScreenPrivacyInspector.visibleWindows(excluding: ownPID)
        let targetPID: pid_t? = info.frontmostPID.flatMap { $0 == ownPID ? nil : $0 }
        let secureFields = targetPID.map { ScreenPrivacyInspector.secureTextFieldFrames(forPID: $0) } ?? []
        let mask = PrivacyMaskCalculator.mask(
            imageSize: CGSize(width: image.width, height: image.height),
            displayFrame: displayFrame,
            targetPID: targetPID,
            windows: info.windows,
            secureFieldFrames: secureFields,
            ownPID: ownPID
        )
        return PrivacyMaskApplier.redact(image, mask: mask)
    }

    static func encodeJPEG(_ image: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw FrameCaptureError.encodingFailed
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw FrameCaptureError.encodingFailed
        }
        return data as Data
    }

    static func mapCaptureError(_ error: Error) -> FrameCaptureError {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain {
            switch nsError.code {
            case -3801:
                return .screenRecordingPermissionRequired
            case -3813, -3814, -3815:
                return .noDisplay
            default:
                return .captureFailed("ScreenCaptureKit 错误 \(nsError.code)")
            }
        }
        if let captureError = error as? FrameCaptureError {
            return captureError
        }
        return .captureFailed("系统错误 \(nsError.domain) \(nsError.code)")
    }
}
