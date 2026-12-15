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

public protocol FrameProviding: Sendable {
    func capture() async throws -> FrameSnapshot
}

/// 单帧采集：ScreenCaptureKit 截取“正在操作的显示器”
/// （前台应用窗口所在屏优先，其次鼠标所在屏，最后主屏），排除 SayDo 自己的窗口，再按上限缩放并编码 JPEG。
/// 连续采屏后续可由独立的帧邮箱实现替换，不改变本协议。
public actor ScreenFrameSource: FrameProviding {
    private let maxSide: Int
    private let jpegQuality: Double
    private var sequence: UInt64 = 0

    public init(maxSide: Int = 1440, jpegQuality: Double = 0.72) {
        self.maxSide = max(256, min(4096, maxSide))
        self.jpegQuality = max(0.3, min(0.95, jpegQuality))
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

        let image: CGImage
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
        return FrameSnapshot(
            sequence: sequence,
            capturedAt: Date(),
            imageData: jpegData,
            geometry: geometry
        )
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) throws -> Data {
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

    private static func mapCaptureError(_ error: Error) -> FrameCaptureError {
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
