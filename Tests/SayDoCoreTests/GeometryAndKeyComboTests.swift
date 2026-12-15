import CoreGraphics
import Foundation
import Testing
@testable import SayDoCore

@Suite("坐标几何")
struct GeometryTests {
    @Test("归一化中心与四角映射到点坐标")
    func mapsNormalizedCoordinates() throws {
        let geometry = testGeometry(originX: 0, originY: 0, width: 1470, height: 956, pixelWidth: 1440, pixelHeight: 937)
        let center = try geometry.globalPoint(normalizedX: 500, normalizedY: 500)
        #expect(abs(center.x - 735) < 0.001)
        #expect(abs(center.y - 478) < 0.001)

        let topLeft = try geometry.globalPoint(normalizedX: 0, normalizedY: 0)
        #expect(topLeft == CGPoint(x: 0, y: 0))

        let bottomRight = try geometry.globalPoint(normalizedX: 1000, normalizedY: 1000)
        #expect(bottomRight == CGPoint(x: 1470, y: 956))
    }

    @Test("负坐标副屏：origin 参与换算")
    func mapsNegativeOriginDisplay() throws {
        let geometry = testGeometry(displayID: 2, originX: -1920, originY: -200, width: 1920, height: 1080, pixelWidth: 1440, pixelHeight: 810)
        let center = try geometry.globalPoint(normalizedX: 500, normalizedY: 500)
        #expect(center == CGPoint(x: -960, y: 340))

        let normalized = geometry.normalizedPoint(globalPoint: CGPoint(x: -960, y: 340))
        #expect(abs(normalized.x - 500) < 0.001)
        #expect(abs(normalized.y - 500) < 0.001)
    }

    @Test("反向映射允许越界值以便诊断")
    func reverseMappingDoesNotClamp() {
        let geometry = testGeometry(width: 1000, height: 500, pixelWidth: 1000, pixelHeight: 500)
        let outside = geometry.normalizedPoint(globalPoint: CGPoint(x: 1500, y: -100))
        #expect(abs(outside.x - 1500) < 0.001)
        #expect(abs(outside.y - (-200)) < 0.001)
    }

    @Test("归一化坐标越界或非有限值被拒绝")
    func rejectsOutOfRangeCoordinates() {
        let geometry = testGeometry()
        #expect(throws: GeometryError.normalizedOutOfRange(axis: "x", value: -1)) {
            try geometry.globalPoint(normalizedX: -1, normalizedY: 0)
        }
        #expect(throws: GeometryError.normalizedOutOfRange(axis: "y", value: 1000.5)) {
            try geometry.globalPoint(normalizedX: 0, normalizedY: 1000.5)
        }
        // NaN != NaN，不能用 Equatable 期望值比较，改为检查错误形状。
        do {
            _ = try geometry.globalPoint(normalizedX: .nan, normalizedY: 0)
            Issue.record("NaN 应被拒绝")
        } catch let error as GeometryError {
            if case .normalizedOutOfRange(let axis, let value) = error {
                #expect(axis == "x")
                #expect(value.isNaN)
            } else {
                Issue.record("错误类型不符：\(error)")
            }
        } catch {
            Issue.record("错误类型不符：\(error)")
        }
        #expect(throws: GeometryError.normalizedOutOfRange(axis: "y", value: .infinity)) {
            try geometry.globalPoint(normalizedX: 0, normalizedY: .infinity)
        }
    }

    @Test("几何参数非法时构造失败")
    func rejectsInvalidGeometry() {
        #expect(throws: GeometryError.invalidDisplay("宽高必须为正数")) {
            try DisplayGeometry(displayID: 1, originX: 0, originY: 0, width: 0, height: 956, pixelWidth: 1440, pixelHeight: 937)
        }
        #expect(throws: GeometryError.invalidDisplay("像素尺寸必须为正数")) {
            try DisplayGeometry(displayID: 1, originX: 0, originY: 0, width: 1470, height: 956, pixelWidth: 0, pixelHeight: 937)
        }
        #expect(throws: GeometryError.invalidDisplay("原点必须是有限数值")) {
            try DisplayGeometry(displayID: 1, originX: .nan, originY: 0, width: 1470, height: 956, pixelWidth: 1440, pixelHeight: 937)
        }
    }

    @Test("DisplayGeometry 可 Codable 往返")
    func codableRoundTrip() throws {
        let geometry = testGeometry(originX: -100, originY: 25.5, width: 1280, height: 720, pixelWidth: 1280, pixelHeight: 720)
        let data = try JSONEncoder().encode(geometry)
        let decoded = try JSONDecoder().decode(DisplayGeometry.self, from: data)
        #expect(decoded == geometry)
    }
}

@Suite("按键组合")
struct KeyComboTests {
    @Test("修饰键顺序被规范化")
    func canonicalizesModifierOrder() throws {
        let combo = try KeyCombo.parse("Shift + Cmd + L")
        #expect(combo.canonical == "cmd+shift+l")
        #expect(combo.display == "Command + Shift + L")

        let alias = try KeyCombo.parse("option+command+space")
        #expect(alias.canonical == "cmd+alt+space")

        let control = try KeyCombo.parse("control+enter")
        #expect(control.canonical == "ctrl+return")
    }

    @Test("危险组合键无论顺序都被拦截")
    func blocksDangerousCombos() throws {
        let emptyTrash = try KeyCombo.parse("delete+shift+cmd")
        #expect(emptyTrash.canonical == "cmd+shift+delete")
        #expect(emptyTrash.isBlocked)
        #expect(emptyTrash.blockReason == "清空废纸篓")

        #expect(try KeyCombo.parse("q+cmd").isBlocked)
        #expect(try KeyCombo.parse("cmd+control+q").isBlocked)
        #expect(try KeyCombo.parse("esc+option+command").isBlocked)
        #expect(try KeyCombo.parse("ctrl+alt+delete").isBlocked)
        #expect(try KeyCombo.parse("cmd+shift+backspace").isBlocked)
    }

    @Test("普通编辑快捷键不被误拦")
    func allowsOrdinaryCombos() throws {
        for combo in ["cmd+c", "cmd+v", "cmd+a", "cmd+s", "cmd+n", "cmd+w", "cmd+z", "cmd+shift+z", "cmd+left", "cmd+delete", "return", "escape", "tab", "delete", "shift+up", "shift+tab"] {
            #expect(try KeyCombo.parse(combo).isBlocked == false, "应放行：\(combo)")
        }
        #expect(try KeyCombo.parse("shift+up").canonical == "shift+up")
    }

    @Test("可能触发第三方全局快捷键或系统功能的组合被拦截")
    func blocksGlobalAndDangerousHotkeys() throws {
        // 截图/录屏等第三方工具常用的 Option 组合。
        #expect(try KeyCombo.parse("option+a").isBlocked)
        #expect(try KeyCombo.parse("alt+shift+s").isBlocked)
        #expect(try KeyCombo.parse("cmd+option+a").isBlocked)
        // Control 及系统级组合键。
        #expect(try KeyCombo.parse("ctrl+space").isBlocked)
        #expect(try KeyCombo.parse("cmd+space").isBlocked)
        #expect(try KeyCombo.parse("cmd+tab").isBlocked)
        #expect(try KeyCombo.parse("cmd+shift+3").isBlocked)
        #expect(try KeyCombo.parse("cmd+shift+4").isBlocked)
        #expect(try KeyCombo.parse("cmd+shift+5").isBlocked)
        // 模型曾用过且会撞全局快捷键的 Cmd+Shift+字母。
        #expect(try KeyCombo.parse("cmd+shift+d").isBlocked)
        #expect(try KeyCombo.parse("cmd+shift+t").isBlocked)
        #expect(try KeyCombo.parse("cmd+q").isBlocked)
        // 单字母/数字键不走 key，文本请用 type。
        #expect(try KeyCombo.parse("a").isBlocked)
    }

    @Test("非法按键组合给出明确错误")
    func rejectsMalformedCombos() {
        #expect(throws: KeyComboError.empty) { try KeyCombo.parse("   ") }
        #expect(throws: KeyComboError.missingKey) { try KeyCombo.parse("cmd+shift") }
        #expect(throws: KeyComboError.multipleKeys("a+b")) { try KeyCombo.parse("cmd+a+b") }
        #expect(throws: KeyComboError.emptyComponent) { try KeyCombo.parse("cmd++a") }
        #expect(throws: KeyComboError.unsupportedKey("super")) { try KeyCombo.parse("super+a") }
        #expect(throws: KeyComboError.unsupportedKey("f13")) { try KeyCombo.parse("cmd+f13") }
        #expect(throws: KeyComboError.unsupportedKey("中")) { try KeyCombo.parse("cmd+中") }
    }

    @Test("用于展示的非法组合只回显截断后的原文")
    func displayNameForRaw() {
        #expect(KeyCombo.displayName(forRaw: "cmd + l") == "Command + L")
        let longInvalid = String(repeating: "x", count: 80)
        let display = KeyCombo.displayName(forRaw: longInvalid)
        #expect(display.count == 24)
        #expect(display == String(repeating: "x", count: 24))
        #expect(KeyCombo.displayName(forRaw: "") == "（空按键）")
    }
}
