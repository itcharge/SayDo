import AppKit
import CoreGraphics
import Foundation

/// 多显示器下解析“当前正在操作的显示器”：前台应用窗口所在屏优先，其次鼠标所在屏，最后主屏。
public enum DisplayResolver {
    public struct ScreenInfo: Sendable, Equatable {
        public let displayID: CGDirectDisplayID
        /// Cocoa 全局坐标（左下原点、y 向上）。
        public let frame: CGRect

        public init(displayID: CGDirectDisplayID, frame: CGRect) {
            self.displayID = displayID
            self.frame = frame
        }
    }

    /// 纯函数：优先选与前台应用窗口重叠面积最大的屏，其次鼠标所在屏，最后主屏。
    public static func preferredDisplayID(
        windowRects: [CGRect],
        screens: [ScreenInfo],
        mouseLocation: CGPoint?,
        mainDisplayID: CGDirectDisplayID
    ) -> CGDirectDisplayID {
        guard !screens.isEmpty else { return mainDisplayID }

        var best: (displayID: CGDirectDisplayID, area: CGFloat)?
        for rect in windowRects {
            for screen in screens {
                let area = overlapArea(rect, screen.frame)
                guard area > 0 else { continue }
                if best == nil || area > best!.area {
                    best = (screen.displayID, area)
                }
            }
        }
        if let best {
            return best.displayID
        }

        if let mouseLocation,
           let mouseScreen = screens.first(where: { $0.frame.contains(mouseLocation) }) {
            return mouseScreen.displayID
        }
        return mainDisplayID
    }

    /// AppKit 侧：按当前前台应用窗口与鼠标位置解析应操作的显示器。
    @MainActor
    public static func preferredDisplayIDForCurrentContext() -> CGDirectDisplayID {
        preferredDisplayID(
            windowRects: frontmostAppWindowRects(),
            screens: currentScreens(),
            mouseLocation: NSEvent.mouseLocation,
            mainDisplayID: CGMainDisplayID()
        )
    }

    @MainActor
    public static func currentScreens() -> [ScreenInfo] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            return ScreenInfo(displayID: number.uint32Value, frame: screen.frame)
        }
    }

    /// 当前前台外部应用（排除 SayDo 自己）在屏上的普通层级窗口范围（Cocoa 全局坐标，左下原点）。
    @MainActor
    public static func frontmostAppWindowRects() -> [CGRect] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.processIdentifier != ownPID else {
            return []
        }
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }
        return windowRects(
            in: list,
            ownerPID: frontmost.processIdentifier,
            mainHeight: primaryScreenHeight()
        )
    }

    /// 纯解析：从 CGWindowList 结果里取出指定进程的普通层级窗口（layer 0，忽略过小窗口），
    /// 并把以主屏左上角为原点的 CG 坐标转成 Cocoa 全局坐标（左下原点、y 向上）。
    public static func windowRects(
        in windowList: [[String: Any]],
        ownerPID: pid_t,
        mainHeight: CGFloat
    ) -> [CGRect] {
        var rects: [CGRect] = []
        for info in windowList {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == ownerPID else { continue }
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let cgRect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }
            guard cgRect.width >= 40, cgRect.height >= 40 else { continue }
            rects.append(
                CGRect(
                    x: cgRect.minX,
                    y: mainHeight - cgRect.maxY,
                    width: cgRect.width,
                    height: cgRect.height
                )
            )
        }
        return rects
    }

    @MainActor
    private static func primaryScreenHeight() -> CGFloat {
        // NSScreen.screens 的第一个元素是主屏（全局坐标原点 0,0 所在屏）。
        NSScreen.screens.first?.frame.height ?? 0
    }

    private static func overlapArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull, !intersection.isEmpty else { return 0 }
        return intersection.width * intersection.height
    }
}
