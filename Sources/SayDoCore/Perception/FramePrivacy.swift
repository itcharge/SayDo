import ApplicationServices
import CoreGraphics
import Foundation

/// 一个在屏窗口的进程与全局坐标范围（左上原点，points）。
public struct VisibleWindowFrame: Sendable, Equatable {
    public let ownerPID: pid_t
    public let frame: CGRect

    public init(ownerPID: pid_t, frame: CGRect) {
        self.ownerPID = ownerPID
        self.frame = frame
    }
}

/// 隐私模式下要涂黑的图像区域（像素坐标，左上原点）。`coversWholeFrame` 为真表示整帧涂黑。
public struct PrivacyMask: Sendable, Equatable {
    public let imageRects: [CGRect]
    public let coversWholeFrame: Bool

    public init(imageRects: [CGRect], coversWholeFrame: Bool) {
        self.imageRects = imageRects
        self.coversWholeFrame = coversWholeFrame
    }

    public static let wholeFrame = PrivacyMask(imageRects: [], coversWholeFrame: true)
    public static let none = PrivacyMask(imageRects: [], coversWholeFrame: false)
}

/// 隐私模式遮罩计算（纯函数）：
/// - 只保留目标应用自己的窗口，其他应用的窗口一律涂黑；
/// - 始终涂黑目标应用里的安全输入框（密码框）；
/// - 找不到目标应用窗口时整帧涂黑，绝不回退为全屏可见。
public enum PrivacyMaskCalculator {
    /// - Parameters:
    ///   - imageSize: 采集图像素尺寸。
    ///   - displayFrame: 被采集显示器的全局范围（左上原点，points）。
    ///   - targetPID: 允许保留的应用进程；nil 表示无法确定目标（整帧涂黑）。
    ///   - windows: 当前在屏窗口（全局范围，左上原点，points）。
    ///   - secureFieldFrames: 安全输入框的全局范围（左上原点，points）。
    ///   - ownPID: SayDo 自己的进程号（SayDo 的浮层不被采集，也不需要涂黑）。
    public static func mask(
        imageSize: CGSize,
        displayFrame: CGRect,
        targetPID: pid_t?,
        windows: [VisibleWindowFrame],
        secureFieldFrames: [CGRect],
        ownPID: pid_t
    ) -> PrivacyMask {
        guard imageSize.width > 0, imageSize.height > 0,
              displayFrame.width > 0, displayFrame.height > 0 else {
            return .wholeFrame
        }
        guard let targetPID else { return .wholeFrame }
        let targetWindows = windows.filter { $0.ownerPID == targetPID }
        guard !targetWindows.isEmpty else { return .wholeFrame }

        let scaleX = imageSize.width / displayFrame.width
        let scaleY = imageSize.height / displayFrame.height
        let imageBounds = CGRect(origin: .zero, size: imageSize)
        func toImage(_ globalRect: CGRect) -> CGRect {
            let local = CGRect(
                x: (globalRect.minX - displayFrame.minX) * scaleX,
                y: (globalRect.minY - displayFrame.minY) * scaleY,
                width: globalRect.width * scaleX,
                height: globalRect.height * scaleY
            )
            return local.intersection(imageBounds)
        }

        var rects: [CGRect] = []
        for window in windows where window.ownerPID != targetPID && window.ownerPID != ownPID {
            let clipped = window.frame.intersection(displayFrame)
            guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { continue }
            let mapped = toImage(clipped)
            if !mapped.isNull, mapped.width > 0, mapped.height > 0 { rects.append(mapped) }
        }
        for field in secureFieldFrames {
            let clipped = field.intersection(displayFrame)
            guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { continue }
            // 安全输入框略向外扩一点，避免边框/光标处漏出像素。
            let padded = clipped.insetBy(dx: -2, dy: -2)
            let mapped = toImage(padded)
            if !mapped.isNull, mapped.width > 0, mapped.height > 0 { rects.append(mapped) }
        }
        return PrivacyMask(imageRects: rects, coversWholeFrame: false)
    }
}

/// 把隐私遮罩真正画到截图上（在编码 JPEG 之前调用）。
public enum PrivacyMaskApplier {
    public static func redact(_ image: CGImage, mask: PrivacyMask) -> CGImage? {
        if mask.coversWholeFrame {
            return blackImage(width: image.width, height: image.height)
        }
        guard !mask.imageRects.isEmpty else { return image }
        guard let context = makeContext(width: image.width, height: image.height) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: bounds)
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        let height = CGFloat(image.height)
        for rect in mask.imageRects {
            // CGContext 原点在左下角，遮罩矩形按左上原点计算。
            let flipped = CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
            context.fill(flipped)
        }
        return context.makeImage()
    }

    static func blackImage(width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, let context = makeContext(width: width, height: height) else { return nil }
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func makeContext(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )
    }
}

/// 读取当前在屏窗口列表与安全输入框位置，供采屏时构造隐私遮罩。
public enum ScreenPrivacyInspector {
    /// 当前在屏窗口，以及最前面的非 SayDo 应用进程（按窗口层叠顺序取第一个普通层级窗口的属主）。
    public static func visibleWindows(excluding ownPID: pid_t) -> (windows: [VisibleWindowFrame], frontmostPID: pid_t?) {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return ([], nil)
        }
        var windows: [VisibleWindowFrame] = []
        var frontmost: pid_t?
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t else { continue }
            guard let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }
            windows.append(VisibleWindowFrame(ownerPID: pid, frame: rect))
            if frontmost == nil, pid != ownPID, rect.width >= 40, rect.height >= 40 {
                let layer = info[kCGWindowLayer as String] as? Int ?? 0
                if layer == 0 {
                    frontmost = pid
                }
            }
        }
        return (windows, frontmost)
    }

    /// 扫描指定应用窗口树里的安全输入框（AXSecureTextField）位置。只读位置，不读取任何输入内容。
    public static func secureTextFieldFrames(forPID pid: pid_t) -> [CGRect] {
        guard pid > 0, AXIsProcessTrusted() else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var stack: [AXUIElement] = []
        if let focused = copyAttribute(app, kAXFocusedWindowAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() {
            stack.append(focused as! AXUIElement)
        } else if let windows = copyAttribute(app, kAXWindowsAttribute) as? [AXUIElement] {
            stack.append(contentsOf: windows)
        }
        var frames: [CGRect] = []
        var visited = 0
        let maxNodes = 1200
        let deadline = CFAbsoluteTimeGetCurrent() + 0.25
        while let element = stack.popLast() {
            visited += 1
            if visited > maxNodes || CFAbsoluteTimeGetCurrent() > deadline { break }
            let subrole = copyAttribute(element, kAXSubroleAttribute) as? String
            if subrole == "AXSecureTextField" {
                if let frame = frame(of: element), frame.width >= 1, frame.height >= 1 {
                    frames.append(frame)
                }
            }
            if let kids = copyAttribute(element, kAXChildrenAttribute) as? [AXUIElement] {
                stack.append(contentsOf: kids)
            }
        }
        return frames
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let positionValue = copyAttribute(element, kAXPositionAttribute),
              let sizeValue = copyAttribute(element, kAXSizeAttribute),
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
            return nil
        }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size),
              position.x.isFinite, position.y.isFinite,
              size.width.isFinite, size.height.isFinite else {
            return nil
        }
        return CGRect(origin: position, size: size)
    }

    private static func copyAttribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
