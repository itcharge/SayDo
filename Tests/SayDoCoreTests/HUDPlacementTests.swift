import CoreGraphics
import Testing
@testable import SayDoCore

@Suite("HUD 定位")
struct HUDPlacementTests {
    private let fullHD = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    private let reviewSize = CGSize(width: 560, height: 360)

    @Test("指令框固定在屏幕上沿居中")
    func topCenter() {
        let visible = CGRect(x: 0, y: 72, width: 1470, height: 851)
        let origin = HUDPlacement.origin(
            anchor: .topCenter,
            in: visible,
            size: CGSize(width: 520, height: 176)
        )
        #expect(origin.x == visible.midX - 260)
        #expect(origin.y == visible.maxY - 176 - HUDPlacement.topInset)
    }

    @Test("运行条固定在屏幕下沿居中")
    func bottomCenter() {
        let visible = CGRect(x: 0, y: 72, width: 1470, height: 851)
        let origin = HUDPlacement.origin(
            anchor: .bottomCenter,
            in: visible,
            size: CGSize(width: 520, height: 56)
        )
        #expect(origin.x == visible.midX - 260)
        #expect(origin.y == visible.minY + HUDPlacement.bottomInset)
    }

    @Test("确认面板避开居中的目标应用窗口，优先上方角落")
    func reviewAvoidsCenteredWindow() {
        let window = CGRect(x: 390, y: 120, width: 1140, height: 570)
        let target = CGPoint(x: 960, y: 540)
        let origin = HUDPlacement.origin(
            anchor: .reviewCorner,
            in: fullHD,
            size: reviewSize,
            actionTargets: [target],
            appWindowRects: [window]
        )
        // 上方两角与窗口零重叠且距离动作点相同，按平局顺序取右上角。
        #expect(origin == CGPoint(x: 1920 - 560 - 14, y: 1080 - 360 - 14))
        #expect(!CGRect(origin: origin, size: reviewSize).contains(target))
    }

    @Test("窗口铺满屏幕时按与动作点的距离选角")
    func reviewAvoidsActionTarget() {
        let target = CGPoint(x: 100, y: 1000) // 左上角附近
        let origin = HUDPlacement.origin(
            anchor: .reviewCorner,
            in: fullHD,
            size: reviewSize,
            actionTargets: [target],
            appWindowRects: [fullHD]
        )
        // 四个角与全屏窗口重叠相同，右下角距离左上角动作最远。
        #expect(origin == CGPoint(x: 1920 - 560 - 14, y: 14))
        #expect(!CGRect(origin: origin, size: reviewSize).contains(target))
    }

    @Test("窗口与动作都在左上时选择右下角")
    func reviewAvoidsTopLeadingWindow() {
        let window = CGRect(x: 0, y: 540, width: 960, height: 540)
        let target = CGPoint(x: 300, y: 800)
        let origin = HUDPlacement.origin(
            anchor: .reviewCorner,
            in: fullHD,
            size: reviewSize,
            actionTargets: [target],
            appWindowRects: [window]
        )
        #expect(origin == CGPoint(x: 1920 - 560 - 14, y: 14))
        let rect = CGRect(origin: origin, size: reviewSize)
        #expect(!rect.contains(target))
        #expect(rect.intersection(window).isNull)
    }

    @Test("没有窗口和动作线索时默认右上角")
    func reviewDefaultsToTopTrailing() {
        let origin = HUDPlacement.origin(anchor: .reviewCorner, in: fullHD, size: reviewSize)
        #expect(origin == CGPoint(x: 1920 - 560 - 14, y: 1080 - 360 - 14))
    }

    @Test("可见区域放不下时夹取到左上内边距")
    func reviewClampsOnTinyScreen() {
        let tiny = CGRect(x: 0, y: 0, width: 500, height: 300)
        let origin = HUDPlacement.origin(anchor: .reviewCorner, in: tiny, size: reviewSize)
        #expect(origin == CGPoint(x: HUDPlacement.clampInset, y: HUDPlacement.clampInset))
    }

    @Test("同一屏幕上的定位与屏幕原点偏移无关")
    func offsetScreenKeepsRelativePlacement() {
        let leftScreen = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let window = CGRect(x: -1920 + 390, y: 120, width: 1140, height: 570)
        let origin = HUDPlacement.origin(
            anchor: .reviewCorner,
            in: leftScreen,
            size: reviewSize,
            actionTargets: [CGPoint(x: -1920 + 960, y: 540)],
            appWindowRects: [window]
        )
        #expect(origin == CGPoint(x: -560 - 14, y: 1080 - 360 - 14))
    }
}
