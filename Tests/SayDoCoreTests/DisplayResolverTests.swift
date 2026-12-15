import CoreGraphics
import Foundation
import Testing
@testable import SayDoCore

@Suite("多屏解析")
struct DisplayResolverTests {
    private let builtIn = DisplayResolver.ScreenInfo(
        displayID: 1,
        frame: CGRect(x: 0, y: 0, width: 1470, height: 956)
    )
    private let external = DisplayResolver.ScreenInfo(
        displayID: 2,
        frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080)
    )

    @Test("前台应用窗口在副屏时优先选副屏")
    func picksWindowScreen() {
        let window = CGRect(x: -1500, y: 100, width: 1000, height: 700)
        let id = DisplayResolver.preferredDisplayID(
            windowRects: [window],
            screens: [builtIn, external],
            mouseLocation: CGPoint(x: 500, y: 500),
            mainDisplayID: 1
        )
        #expect(id == 2)
    }

    @Test("多个窗口时选重叠面积更大的屏幕")
    func picksLargerOverlap() {
        let smallPiece = CGRect(x: 1400, y: 100, width: 300, height: 300) // 主屏内 300x300
        let bigPiece = CGRect(x: -1600, y: 100, width: 1400, height: 900) // 副屏内 1400x900
        let id = DisplayResolver.preferredDisplayID(
            windowRects: [smallPiece, bigPiece],
            screens: [builtIn, external],
            mouseLocation: nil,
            mainDisplayID: 1
        )
        #expect(id == 2)
    }

    @Test("没有窗口时跟随鼠标所在屏")
    func fallsBackToMouseScreen() {
        let id = DisplayResolver.preferredDisplayID(
            windowRects: [],
            screens: [builtIn, external],
            mouseLocation: CGPoint(x: -1000, y: 500),
            mainDisplayID: 1
        )
        #expect(id == 2)
    }

    @Test("没有窗口也没有鼠标信息时回退主屏")
    func fallsBackToMain() {
        let id = DisplayResolver.preferredDisplayID(
            windowRects: [],
            screens: [builtIn, external],
            mouseLocation: nil,
            mainDisplayID: 1
        )
        #expect(id == 1)
    }

    @Test("屏幕列表为空时回退主屏")
    func emptyScreensFallsBackToMain() {
        let id = DisplayResolver.preferredDisplayID(
            windowRects: [],
            screens: [],
            mouseLocation: CGPoint(x: 10, y: 10),
            mainDisplayID: 7
        )
        #expect(id == 7)
    }

    @Test("窗口 bounds 从 CG 左上坐标转换为 Cocoa 左下坐标")
    func convertsWindowBounds() {
        let list: [[String: Any]] = [
            [
                kCGWindowOwnerPID as String: pid_t(42),
                kCGWindowLayer as String: 0,
                kCGWindowBounds as String: [
                    "X": NSNumber(value: -1920),
                    "Y": NSNumber(value: -124),
                    "Width": NSNumber(value: 1920),
                    "Height": NSNumber(value: 1080),
                ],
            ],
            [
                kCGWindowOwnerPID as String: pid_t(42),
                kCGWindowLayer as String: 25, // 状态栏等非普通层级窗口应被忽略
                kCGWindowBounds as String: [
                    "X": NSNumber(value: 0),
                    "Y": NSNumber(value: 0),
                    "Width": NSNumber(value: 40),
                    "Height": NSNumber(value: 30),
                ],
            ],
            [
                kCGWindowOwnerPID as String: pid_t(42),
                kCGWindowLayer as String: 0,
                kCGWindowBounds as String: [
                    "X": NSNumber(value: 10),
                    "Y": NSNumber(value: 10),
                    "Width": NSNumber(value: 20), // 过小窗口应被忽略
                    "Height": NSNumber(value: 20),
                ],
            ],
            [
                kCGWindowOwnerPID as String: pid_t(43), // 其他进程窗口应被忽略
                kCGWindowLayer as String: 0,
                kCGWindowBounds as String: [
                    "X": NSNumber(value: 100),
                    "Y": NSNumber(value: 100),
                    "Width": NSNumber(value: 800),
                    "Height": NSNumber(value: 600),
                ],
            ],
        ]
        let rects = DisplayResolver.windowRects(in: list, ownerPID: 42, mainHeight: 956)
        #expect(rects == [CGRect(x: -1920, y: 0, width: 1920, height: 1080)])
    }
}
