import AppKit
import Combine
import SayDoCore
import SwiftUI

final class HUDPanel: NSPanel {
    // 注意：这两个 override 会被 AppKit 直接从 ObjC（如菜单跟踪结束后的 key window 恢复）调用。
    // 必须声明为 nonisolated，避免 Swift 运行时在 ObjC 入口做 @MainActor 执行器检查
    // （本机环境会以 _checkExpectedExecutor → EXC_BAD_ACCESS 崩溃）。
    nonisolated override var canBecomeKey: Bool { true }
    nonisolated override var canBecomeMain: Bool { false }
}

/// 语音聆听态右上角的悬浮切换按钮面板：只覆盖按钮本身，不拦截整块语音 HUD 下方的模型点击，
/// 也永远不成为 key window，避免抢走目标应用的键盘焦点。
final class HUDVoiceTogglePanel: NSPanel {
    nonisolated override var canBecomeKey: Bool { false }
    nonisolated override var canBecomeMain: Bool { false }
}

/// 独立小面板里的语音切换按钮（取消 / 完成）：直接用 draw 绘制圆形底与图标，
/// 非 key 窗口里的第一次点击也能立即生效。
final class HUDVoiceToggleButton: NSView {
    var onActivate: (@MainActor () -> Void)?
    private var finishes = false
    private var hovered = false
    private var trackingArea: NSTrackingArea?

    init(size: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    nonisolated override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    nonisolated override var isOpaque: Bool { false }

    /// 直接把按下当作激活，不依赖窗口 key 状态，非激活浮动面板也能一次点中。
    override func mouseDown(with event: NSEvent) {
        let handler = onActivate
        Task { @MainActor in handler?() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func configure(finishes: Bool) {
        if self.finishes != finishes {
            self.finishes = finishes
            needsDisplay = true
        }
        toolTip = finishes ? "结束聆听并执行 · Esc 取消" : "取消语音聆听 · Esc 取消"
        setAccessibilityLabel(finishes ? "结束语音聆听" : "取消语音聆听")
    }

    private var accentColor: NSColor {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let hex: UInt32 = dark ? 0x85F6D0 : 0x006555
        return NSColor(
            srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255,
            alpha: 1
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        let accent = accentColor
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
        accent.withAlphaComponent(hovered ? 0.30 : 0.16).setFill()
        circle.fill()
        accent.withAlphaComponent(hovered ? 0.95 : 0.65).setStroke()
        circle.lineWidth = 1
        circle.stroke()

        let symbolName = finishes ? "checkmark" : "xmark"
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .bold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [accent]))
        guard let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return }
        let iconSize = image.size
        let target = NSRect(
            x: (bounds.width - iconSize.width) / 2,
            y: (bounds.height - iconSize.height) / 2,
            width: iconSize.width,
            height: iconSize.height
        )
        image.draw(in: target)
    }
}

@MainActor
final class HUDController {
    private let model: AppModel
    private let panel: HUDPanel
    private let voiceTogglePanel: HUDVoiceTogglePanel
    private let voiceToggleButton: HUDVoiceToggleButton
    private var cachedVoiceToggleVisible = false
    private var cancellables: Set<AnyCancellable> = []
    /// 与 HUDView 内容边距（16pt）及右上角预留空间（44pt）保持一致的按钮尺寸与内边距。
    private static let voiceToggleSize: CGFloat = 34
    private static let voiceToggleInset: CGFloat = 16

    /// 一轮会话固定在这一台显示器上：打开指令框时按“前台应用窗口所在屏优先、其次鼠标所在屏”选一次，
    /// 之后执行过程中鼠标/点击移动到别的显示器也不会带着 HUD 来回跳。
    private var pinnedDisplayID: CGDirectDisplayID?

    init(model: AppModel) {
        self.model = model
        let panel = HUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 510, height: 180),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.animationBehavior = .utilityWindow
        panel.isReleasedWhenClosed = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isExcludedFromWindowsMenu = true
        panel.contentView = NSHostingView(rootView: HUDView(model: model))
        self.panel = panel

        // 语音聆听态的悬浮切换按钮（取消 / 完成）：独立小面板，只覆盖按钮本身。
        let toggleSize = Self.voiceToggleSize
        let togglePanel = HUDVoiceTogglePanel(
            contentRect: NSRect(x: 0, y: 0, width: toggleSize, height: toggleSize),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        togglePanel.isFloatingPanel = true
        // 比主 HUD 面板高一级：主面板在语音分句执行开始时会被重新 orderFront，同级会被盖住。
        togglePanel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        togglePanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        togglePanel.hidesOnDeactivate = false
        togglePanel.isOpaque = false
        togglePanel.backgroundColor = .clear
        togglePanel.hasShadow = false
        togglePanel.isMovableByWindowBackground = false
        togglePanel.animationBehavior = .utilityWindow
        togglePanel.isReleasedWhenClosed = false
        togglePanel.isExcludedFromWindowsMenu = true
        togglePanel.ignoresMouseEvents = false
        let toggleButton = HUDVoiceToggleButton(size: toggleSize)
        toggleButton.frame = NSRect(x: 0, y: 0, width: toggleSize, height: toggleSize)
        toggleButton.onActivate = { [weak model] in
            model?.toggleVoiceButton?()
        }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: toggleSize, height: toggleSize))
        container.addSubview(toggleButton)
        togglePanel.contentView = container
        self.voiceTogglePanel = togglePanel
        self.voiceToggleButton = toggleButton

        model.hudLayoutChanged = { [weak self] phase in
            self?.layout(for: phase)
        }
        // 语音阶段切换（preparing→listening→finalizing）与取消后回 idle 不会改 hudPhase，
        // 单独监听 voice 的显示条件来显示/隐藏悬浮按钮。
        // 注意：@Published 在 willSet 阶段发出新值，此时 model.voice 仍是旧值，
        // 所以直接把新值传进刷新方法，避免读到滞后的状态。
        model.$voice
            .sink { [weak self] voice in
                self?.refreshVoiceToggle(voice: voice)
            }
            .store(in: &cancellables)
    }

    /// 从全局热键或菜单栏打开指令输入：面板临时成为 key window，不激活整个应用。
    func showCommand() {
        guard !model.isRunning else { return }
        pinScreenForSession()
        model.prepareForCommandEntry()
        guard model.hudPhase == .command else { return }
        layout(for: .command)
        panel.makeKeyAndOrderFront(nil)
        DiagnosticLog.info(
            "hud",
            "showCommand pinnedDisplay=\(pinnedDisplayID.map { String($0) } ?? "nil") frame=\(Self.describe(panel.frame)) panelKey=\(panel.isKeyWindow) frontmost=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "nil")"
        )
    }

    /// 运行中只把 HUD 浮在最前，不抢目标应用的 key 状态。
    func presentRunningHUD() {
        guard model.hudPhase != .hidden else { return }
        layout(for: model.hudPhase)
        panel.orderFrontRegardless()
        // 主面板重新置前后，确保语音切换按钮仍浮在它上方。
        refreshVoiceToggle()
        DiagnosticLog.info(
            "hud",
            "presentRunning phase=\(model.hudPhase) frame=\(Self.describe(panel.frame)) panelKey=\(panel.isKeyWindow) ignoresMouse=\(panel.ignoresMouseEvents) frontmost=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "nil")"
        )
    }

    func hide() {
        panel.orderOut(nil)
        hideVoiceToggle()
        panel.ignoresMouseEvents = false
        pinnedDisplayID = nil
        DiagnosticLog.info("hud", "hide panelKey=\(panel.isKeyWindow)")
    }

    // MARK: - Layout

    private func layout(for phase: HUDPhase) {
        if phase == .hidden {
            panel.orderOut(nil)
            hideVoiceToggle()
            return
        }

        let screen = pinnedScreen
        let size = contentSize(for: phase)
        let frame = NSRect(
            origin: origin(for: phase, size: size, screen: screen),
            size: size
        )

        // 执行/语音阶段面板完全鼠标穿透：即使某个动作坐标恰好落在 HUD 覆盖区域，
        // 点击也会落到目标应用上，而不是被 HUD 拦下；语音聆听也不抢键盘焦点。
        panel.ignoresMouseEvents = (phase == .running || phase == .voice)
        panel.setFrame(frame, display: true)

        if phase == .command {
            panel.makeKeyAndOrderFront(nil)
        } else if phase == .voice {
            if panel.isKeyWindow {
                panel.resignKey()
            }
            panel.orderFrontRegardless()
        } else if panel.isVisible {
            panel.orderFrontRegardless()
        }
        refreshVoiceToggle()
        DiagnosticLog.debug(
            "hud",
            "layout phase=\(phase) frame=\(Self.describe(frame)) screenVisible=\(Self.describe(screen.visibleFrame)) panelKey=\(panel.isKeyWindow) ignoresMouse=\(panel.ignoresMouseEvents)"
        )
    }

    // MARK: - Voice toggle button (取消 / 完成)

    private func hideVoiceToggle() {
        if voiceTogglePanel.isVisible {
            voiceTogglePanel.orderOut(nil)
            DiagnosticLog.debug("hud", "voice toggle hidden")
        }
        cachedVoiceToggleVisible = false
    }

    private func refreshVoiceToggle(voice: VoiceDisplay? = nil) {
        let current = voice ?? model.voice
        let show = model.hudPhase == .voice && current.showsToggle
        guard show else {
            hideVoiceToggle()
            return
        }
        let hudFrame = panel.frame
        let size = Self.voiceToggleSize
        let inset = Self.voiceToggleInset
        // HUDView 右上角预留的位置（Cocoa 坐标原点在左下，顶部是 maxY）。
        let frame = NSRect(
            x: hudFrame.maxX - inset - size,
            y: hudFrame.maxY - inset - size,
            width: size,
            height: size
        )
        if voiceTogglePanel.frame != frame {
            voiceTogglePanel.setFrame(frame, display: true)
        }
        let finishes = model.voiceClickToggleFinishes
        voiceToggleButton.configure(finishes: finishes)
        voiceTogglePanel.orderFrontRegardless()
        if !cachedVoiceToggleVisible {
            cachedVoiceToggleVisible = true
            DiagnosticLog.info(
                "hud",
                "voice toggle shown finishes=\(finishes) frame=\(Self.describe(frame))"
            )
        }
    }

    private static func describe(_ rect: NSRect) -> String {
        "\(Int(rect.width))x\(Int(rect.height))@(\(Int(rect.minX)),\(Int(rect.minY)))"
    }

    private func origin(for phase: HUDPhase, size: NSSize, screen: NSScreen) -> NSPoint {
        let visible = screen.visibleFrame
        let anchor: HUDPlacementAnchor
        switch phase {
        case .hidden, .command, .voice:
            // 指令输入/语音聆听：屏幕上沿居中，类似启动器。
            anchor = .topCenter
        case .running, .finished:
            // 执行/结果：屏幕下沿居中，细长条，不随步骤移动。
            anchor = .bottomCenter
        case .reviewing, .annotated:
            // 确认/标注：四角里挑遮挡最少的位置（优先避开前台应用窗口与计划动作点）。
            anchor = .reviewCorner
        }

        if anchor == .reviewCorner {
            return HUDPlacement.origin(
                anchor: anchor,
                in: visible,
                size: size,
                actionTargets: actionTargets(in: screen.frame),
                appWindowRects: DisplayResolver.frontmostAppWindowRects()
            )
        }
        return HUDPlacement.origin(anchor: anchor, in: visible, size: size)
    }

    private func contentSize(for phase: HUDPhase) -> NSSize {
        switch phase {
        case .hidden:
            return NSSize(width: 600, height: 180)
        case .command:
            return NSSize(width: 600, height: model.permissionsReady ? 172 : 226)
        case .voice:
            return NSSize(width: 560, height: 200)
        case .running:
            return NSSize(width: 540, height: 56)
        case .reviewing, .annotated:
            // 按动作条数、说明折行与降级/总结提示估算内容高度，避免确认卡片底部大片留白或文字被裁掉。
            let actionCount = model.currentPlan?.approvalSummaries.count ?? 1
            let rowCount = min(max(actionCount, 1), 5)
            let charsPerLine = 38.0
            let note = model.currentPlan?.plan.note ?? ""
            let noteLines = max(1, Int(ceil(Double(note.count) / charsPerLine)))
            let noteExtra = CGFloat(noteLines - 1) * 17
            let downgrade = model.currentPlan?.review.downgradeReason ?? ""
            let downgradeExtra: CGFloat = downgrade.isEmpty ? 0 : 46
            let summary = model.currentPlan?.plan.isDone == true ? (model.currentPlan?.plan.summary ?? "") : ""
            let summaryLines = max(1, Int(ceil(Double(summary.count) / charsPerLine)))
            let summaryExtra: CGFloat = summary.isEmpty ? 0 : CGFloat(summaryLines) * 17 + 10
            let scopedExtra: CGFloat = model.currentPlan?.isScopedApproval == true ? 20 : 0
            let height = 176 + CGFloat(rowCount) * 31 + noteExtra + downgradeExtra + summaryExtra + scopedExtra
            return NSSize(width: 580, height: min(height, 540))
        case .finished:
            return NSSize(width: 560, height: 216)
        }
    }

    // MARK: - Pinned screen

    private func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private func pinScreenForSession() {
        pinnedDisplayID = DisplayResolver.preferredDisplayIDForCurrentContext()
    }

    private var pinnedScreen: NSScreen {
        if let id = pinnedDisplayID,
           let screen = NSScreen.screens.first(where: { displayID(of: $0) == id }) {
            return screen
        }
        // 固定屏幕被拔掉或还没固定时，回退到主屏并重新固定。
        let fallback = NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
        pinnedDisplayID = displayID(of: fallback)
        return fallback
    }

    // MARK: - Placement hints

    /// 把计划里带坐标的动作换算成当前屏幕的 Cocoa 全局坐标（归一化 0..1000，相对整块显示器画面）。
    private func actionTargets(in screenFrame: NSRect) -> [NSPoint] {
        guard let plan = model.currentPlan else { return [] }
        var points: [NSPoint] = []
        for reviewed in plan.review.actions {
            switch reviewed.action {
            case .tap(let x, let y, _, _), .scroll(let x, let y, _, _):
                let nx = min(max(CGFloat(x) / 1000.0, 0), 1)
                let ny = min(max(CGFloat(y) / 1000.0, 0), 1)
                points.append(
                    NSPoint(
                        x: screenFrame.minX + nx * screenFrame.width,
                        y: screenFrame.maxY - ny * screenFrame.height
                    )
                )
            case .tapElement, .type, .key, .openApp, .menu, .wait, .needUser, .done:
                break
            }
        }
        return points
    }
}
