import AppKit
import CoreGraphics
import SayDoCore

final class VirtualCursorPanel: NSPanel {
    // 与 HUDPanel 相同：这些 override 会被 AppKit 经 ObjC 直接调用，必须 nonisolated，
    // 否则本机 Swift 运行时的 @MainActor 执行器检查会在 ObjC 入口崩溃。
    nonisolated override var canBecomeKey: Bool { false }
    nonisolated override var canBecomeMain: Bool { false }
}

struct VirtualCursorPulse {
    let point: CGPoint
    let kind: PointerActionKind
    let start: Double
}

/// 虚拟鼠标：独立于系统指针的薄荷色箭头 + 「SayDo」标签浮层。
///
/// - 浮层不激活、不成为 key window、`ignoresMouseEvents = true`，用户始终可以用自己的鼠标点 HUD 的「允许这一步」；
/// - 系统指针完全不动，用户鼠标与虚拟鼠标互不影响；
/// - 采屏时 `ScreenFrameSource` 会排除 SayDo 自己的窗口，虚拟鼠标不会出现在给模型的截图里。
@MainActor
final class VirtualCursorController: NSObject, PointerOverlay {
    private let panel: VirtualCursorPanel
    private let cursorView: VirtualCursorView
    private var currentDisplayID: CGDirectDisplayID?
    private var hideTask: Task<Void, Never>?
    private var pulseTask: Task<Void, Never>?

    override init() {
        let screenFrame = NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let panel = VirtualCursorPanel(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.acceptsMouseMovedEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        let view = VirtualCursorView(frame: NSRect(origin: .zero, size: screenFrame.size))
        view.autoresizingMask = [.width, .height]
        panel.contentView = view

        self.panel = panel
        self.cursorView = view
        super.init()
    }

    // MARK: - PointerOverlay

    func movePointer(to point: CGPoint) async {
        guard let info = Self.displayInfo(for: point) else { return }
        hideTask?.cancel()
        hideTask = nil

        if panel.frame != info.screen.frame {
            panel.setFrame(info.screen.frame, display: false)
            cursorView.frame = NSRect(origin: .zero, size: info.screen.frame.size)
            cursorView.pointerPoint = nil
            cursorView.pulses.removeAll()
        }
        let sameDisplay = currentDisplayID == info.displayID
        currentDisplayID = info.displayID
        let target = info.local
        let from = sameDisplay ? cursorView.pointerPoint : nil

        if !panel.isVisible {
            panel.orderFrontRegardless()
        }

        guard let startPoint = from,
              startPoint != target,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            cursorView.pointerPoint = target
            cursorView.needsDisplay = true
            return
        }

        let started = ProcessInfo.processInfo.systemUptime
        let duration = 0.14
        while true {
            let progress = min(1.0, (ProcessInfo.processInfo.systemUptime - started) / duration)
            let eased = 1 - pow(1 - progress, 3)
            cursorView.pointerPoint = CGPoint(
                x: startPoint.x + (target.x - startPoint.x) * CGFloat(eased),
                y: startPoint.y + (target.y - startPoint.y) * CGFloat(eased)
            )
            cursorView.needsDisplay = true
            if progress >= 1 { break }
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        cursorView.pointerPoint = target
        cursorView.needsDisplay = true
    }

    func flashPointer(_ kind: PointerActionKind) async {
        hideTask?.cancel()
        hideTask = nil
        guard let point = cursorView.pointerPoint else { return }

        let now = ProcessInfo.processInfo.systemUptime
        cursorView.pressedUntil = now + 0.09
        let count = kind == .doubleClick ? 2 : 1
        for index in 0..<count {
            cursorView.pulses.append(
                VirtualCursorPulse(
                    point: point,
                    kind: kind,
                    start: now + Double(index) * 0.09
                )
            )
        }
        cursorView.needsDisplay = true
        startPulseAnimation(duration: kind == .doubleClick ? 0.52 : 0.44)
        try? await Task.sleep(nanoseconds: 80_000_000)
        cursorView.needsDisplay = true
        scheduleHide()
    }

    func hidePointer() {
        hideTask?.cancel()
        hideTask = nil
        pulseTask?.cancel()
        pulseTask = nil
        cursorView.pointerPoint = nil
        cursorView.pulses.removeAll()
        cursorView.needsDisplay = true
        panel.orderOut(nil)
        currentDisplayID = nil
    }

    // MARK: - Animation

    private func startPulseAnimation(duration: Double) {
        pulseTask?.cancel()
        pulseTask = Task { @MainActor [weak self] in
            let started = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                guard let self else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                self.cursorView.pulses.removeAll { elapsed - $0.start > 0.42 }
                self.cursorView.needsDisplay = true
                if elapsed >= duration { break }
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
            guard let self, !Task.isCancelled else { return }
            self.cursorView.pulses.removeAll()
            self.cursorView.needsDisplay = true
        }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            self?.hidePointer()
        }
    }

    // MARK: - Geometry

    /// 找到包含该全局 CG 点的显示器，并把点换算成该屏内“左上原点”的本地坐标。
    private static func displayInfo(
        for point: CGPoint
    ) -> (screen: NSScreen, displayID: CGDirectDisplayID, local: CGPoint)? {
        var fallback: (screen: NSScreen, displayID: CGDirectDisplayID, distance: CGFloat)?
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let displayID = CGDirectDisplayID(number.uint32Value)
            let bounds = CGDisplayBounds(displayID)
            if bounds.contains(point) {
                return (
                    screen,
                    displayID,
                    CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)
                )
            }
            let dx = max(max(bounds.minX - point.x, 0), point.x - bounds.maxX)
            let dy = max(max(bounds.minY - point.y, 0), point.y - bounds.maxY)
            let distance = dx * dx + dy * dy
            if fallback == nil || distance < fallback!.distance {
                fallback = (screen, displayID, distance)
            }
        }
        guard let fallback else { return nil }
        let bounds = CGDisplayBounds(fallback.displayID)
        return (
            fallback.screen,
            fallback.displayID,
            CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)
        )
    }
}

// MARK: - View

final class VirtualCursorView: NSView {
    var pointerPoint: CGPoint?
    var pressedUntil: Double = 0
    var pulses: [VirtualCursorPulse] = []

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var isOpaque: Bool { false }

    // 与面板一致的深青 + 薄荷配色：薄荷箭头配深青描边，在浅色/深色背景上都清晰可辨。
    private static let agentMint = NSColor(srgbRed: 0.23, green: 0.91, blue: 0.72, alpha: 1)
    private static let agentInk = NSColor(srgbRed: 0.035, green: 0.117, blue: 0.14, alpha: 1)
    private static let agentOrange = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.25, alpha: 1)
    private static let agentCyan = NSColor(srgbRed: 0.20, green: 0.76, blue: 1.0, alpha: 1)

    private static func color(for kind: PointerActionKind) -> NSColor {
        switch kind {
        case .click, .doubleClick: return agentMint
        case .rightClick: return agentOrange
        case .scroll: return agentCyan
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let now = ProcessInfo.processInfo.systemUptime
        for pulse in pulses {
            let elapsed = now - pulse.start
            guard elapsed >= 0, elapsed < 0.42 else { continue }
            let t = CGFloat(min(1.0, elapsed / 0.42))
            let eased = 1 - pow(1 - t, 2)
            let radius = 5 + 26 * eased
            let alpha = (1 - t) * 0.9
            let ring = NSBezierPath(
                ovalIn: NSRect(
                    x: pulse.point.x - radius,
                    y: pulse.point.y - radius,
                    width: radius * 2,
                    height: radius * 2
                )
            )
            ring.lineWidth = 2.4
            Self.color(for: pulse.kind).withAlphaComponent(alpha).setStroke()
            ring.stroke()
        }

        guard let point = pointerPoint else { return }
        let pressed = now < pressedUntil
        drawArrow(at: point, scale: pressed ? 0.86 : 1.0)
        drawLabel(at: point)
    }

    private func drawArrow(at point: CGPoint, scale: CGFloat) {
        let path = NSBezierPath()
        func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: point.x + x * scale, y: point.y + y * scale)
        }
        path.move(to: p(0, 0))
        path.line(to: p(0, 21))
        path.line(to: p(5.2, 16.6))
        path.line(to: p(9.0, 25.2))
        path.line(to: p(12.4, 23.7))
        path.line(to: p(8.6, 15.2))
        path.line(to: p(15.6, 15.2))
        path.close()

        // 薄荷柔光底 + 深青描边，让虚拟鼠标与系统黑/白箭头一眼可辨。
        let glow = NSBezierPath()
        glow.append(path)
        glow.lineWidth = 6.5
        glow.lineJoinStyle = .round
        Self.agentMint.withAlphaComponent(0.28).setStroke()
        glow.stroke()

        Self.agentMint.setFill()
        path.fill()
        Self.agentInk.setStroke()
        path.lineWidth = 1.8
        path.lineJoinStyle = .round
        path.stroke()

        let tip = NSBezierPath(
            ovalIn: NSRect(x: point.x - 2.1, y: point.y - 2.1, width: 4.2, height: 4.2)
        )
        NSColor.white.setFill()
        tip.fill()
    }

    private func drawLabel(at point: CGPoint) {
        let text = "SayDo"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: Self.agentMint,
        ]
        let textSize = (text as NSString).size(withAttributes: attributes)
        let paddingX: CGFloat = 6
        let rect = NSRect(
            x: point.x + 17,
            y: point.y + 25,
            width: textSize.width + paddingX * 2,
            height: textSize.height + 3
        )
        let pill = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        Self.agentInk.withAlphaComponent(0.94).setFill()
        pill.fill()
        Self.agentMint.withAlphaComponent(0.65).setStroke()
        pill.lineWidth = 0.8
        pill.stroke()
        (text as NSString).draw(
            at: NSPoint(x: rect.minX + paddingX, y: rect.minY + 1.5),
            withAttributes: attributes
        )
    }
}
