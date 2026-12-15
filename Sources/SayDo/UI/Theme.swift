import AppKit
import SwiftUI

/// SayDo 统一视觉语言：深青 + 薄荷配色、玻璃面板、胶囊控件与柔和圆角。
/// 所有颜色都按系统外观自适应（浅色深青、深色浅薄荷），不使用固定主题色。
enum Theme {
    static let panelRadius: CGFloat = 26
    static let cardRadius: CGFloat = 16
    static let wordmark = Font.system(size: 16, weight: .semibold)
    static let heading = Font.system(size: 15, weight: .semibold)
    static let body = Font.system(size: 13)
    static let detail = Font.system(size: 12)
    static let control = Font.system(size: 12, weight: .medium)
    static let shortcut = Font.system(size: 11, weight: .medium, design: .rounded)

    static let ink = Color(red: 0.035, green: 0.117, blue: 0.14)
    static let mint = Color(red: 0.49, green: 0.96, blue: 0.81)

    static let accent = adaptive(light: 0x006555, dark: 0x85F6D0)
    static let key = adaptive(light: 0x017462, dark: 0x84EFC9)
    static let onKey = adaptive(light: 0xFFFFFF, dark: 0x092525)
    static let red = adaptive(light: 0xAB2534, dark: 0xFFA6A1)
    static let orange = adaptive(light: 0xA85A00, dark: 0xFFC078)
    static let green = adaptive(light: 0x0E7A4B, dark: 0x7EE6B2)

    static let dim = Color.primary.opacity(0.7)
    static let line = Color.primary.opacity(0.125)
    static let well = Color.primary.opacity(0.055)
    static let base = adaptive(light: 0xF2F5F6, dark: 0x1D2225)
    static let inset = adaptive(light: 0xFFFFFF, dark: 0x070D14)
    static let selected = adaptive(light: 0xFFFFFF, dark: 0x576164)

    static func adaptive(light: UInt32, dark: UInt32) -> Color {
        adaptiveColor(light: light, dark: dark)
    }

    private static func adaptiveColor(light: UInt32, dark: UInt32) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
                return NSColor(
                    srgbRed: CGFloat((hex >> 16) & 255) / 255,
                    green: CGFloat((hex >> 8) & 255) / 255,
                    blue: CGFloat(hex & 255) / 255,
                    alpha: 1
                )
            }
        )
    }
}

// MARK: - 面板表面

/// 玻璃/毛玻璃面板：macOS 26 用系统 Liquid Glass，旧系统回退到 NSVisualEffectView，
/// 开启“降低透明度”时使用不透明底色。边框为左上受光的渐变描边。
struct PanelSurface: ViewModifier {
    var radius: CGFloat = Theme.panelRadius
    var snapshot: Bool = false
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var appearance

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
    }

    @ViewBuilder private func material(_ content: Content) -> some View {
        if solid || snapshot {
            content.background(Theme.base, in: shape)
        } else if #available(macOS 26, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background { FrostedPanel(cornerRadius: radius).clipShape(shape) }
        }
    }

    func body(content: Content) -> some View {
        material(content)
            .overlay {
                shape.strokeBorder(
                    contrast == .increased
                        ? AnyShapeStyle(Color.primary.opacity(0.55))
                        : AnyShapeStyle(
                            LinearGradient(
                                colors: [
                                    .white.opacity(appearance == .dark ? 0.32 : 0.8),
                                    Theme.line,
                                    .white.opacity(0.23),
                                ],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            )
                        ),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
            }
    }
}

private struct FrostedPanel: NSViewRepresentable {
    var cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .popover
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

extension View {
    /// 面板背景：薄荷色径向柔光 + 玻璃表面。
    func sayClickPanel(radius: CGFloat = Theme.panelRadius) -> some View {
        self
            .background {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(
                        RadialGradient(
                            colors: [Theme.mint.opacity(0.16), .clear],
                            center: .topLeading, startRadius: 0, endRadius: 320
                        )
                    )
            }
            .modifier(PanelSurface(radius: radius))
    }
}

// MARK: - 基础控件

/// 32pt 圆形图标按钮，悬停时出现淡色圆底。
struct GlyphButton: View {
    let icon: String
    let label: String
    var action: () -> Void
    @State private var hovered = false

    init(_ icon: String, _ label: String, action: @escaping () -> Void) {
        self.icon = icon
        self.label = label
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(hovered ? Color.primary : Theme.dim)
                .frame(width: 30, height: 30)
                .background(Color.primary.opacity(hovered ? 0.09 : 0), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// 胶囊按钮样式：主按钮为薄荷/深青实心，危险按钮为红色浅底，普通按钮为淡色底。
struct PillButtonStyle: ButtonStyle {
    var mode: Mode = .normal
    var compact = false

    enum Mode {
        case normal
        case primary
        case danger
    }

    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 11.5 : 12, weight: .semibold))
            .padding(.horizontal, compact ? 11 : 14)
            .frame(height: compact ? 28 : 32)
            .foregroundStyle(foreground)
            .background(background, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    contrast == .increased ? Color.primary : Theme.line,
                    lineWidth: 0.75
                )
            )
            .contentShape(Capsule())
            .opacity(!enabled ? 0.42 : (configuration.isPressed ? 0.68 : 1))
    }

    private var foreground: Color {
        switch mode {
        case .primary: return Theme.onKey
        case .danger: return Theme.red
        case .normal: return Color.primary
        }
    }

    private var background: Color {
        switch mode {
        case .primary: return Theme.key
        case .danger: return Theme.red.opacity(0.12)
        case .normal: return Color.primary.opacity(0.08)
        }
    }
}

/// 轻量文字按钮（无底色，用于“查看/权限引导”等次要入口）。
struct QuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 6)
            .frame(height: 26)
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.42 : (configuration.isPressed ? 0.6 : 1))
    }
}

/// 快捷键提示键帽，例如 ⌘D / Enter / Esc。
struct ShortcutKey: View {
    let value: String
    init(_ value: String) { self.value = value }

    var body: some View {
        Text(value)
            .font(Theme.shortcut)
            .foregroundStyle(Theme.dim)
            .padding(.horizontal, 6)
            .frame(height: 21)
            .background(Theme.well, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Theme.line, lineWidth: 0.75)
            )
    }
}

/// 小标签胶囊（模式、风险、步骤等）。
struct CapsuleTag: View {
    let text: String
    var icon: String?
    var tint: Color?

    init(_ text: String, icon: String? = nil, tint: Color? = nil) {
        self.text = text
        self.icon = icon
        self.tint = tint
    }

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon).font(.system(size: 10, weight: .semibold))
            }
            Text(text).font(.system(size: 11, weight: .medium)).lineLimit(1)
        }
        .foregroundStyle(tint ?? Theme.dim)
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background((tint ?? Color.primary).opacity(tint == nil ? 0.06 : 0.10), in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.line, lineWidth: 0.75))
    }
}

/// 主按钮用的圆形浮起控制（用于指令输入框的发送/主操作）。
struct RoundControl: View {
    var primary = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Circle()
            .fill(primary ? Theme.key.gradient : Theme.well.gradient)
            .overlay {
                Circle().strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(primary ? 0.48 : 0.16),
                            contrast == .increased ? Color.primary : Theme.line,
                        ],
                        startPoint: .top, endPoint: .bottom
                    ),
                    lineWidth: 1
                )
            }
            .shadow(color: primary ? Theme.key.opacity(0.20) : .clear, radius: 5, y: 2)
    }
}

// MARK: - 品牌图标

/// SayDo 圆形波形标：执行中显示律动波形；降低动态效果时保持静态。
struct BrandOrb: View {
    var size: CGFloat = 34
    var active = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: [Theme.key, Theme.accent],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                )
            Circle()
                .fill(
                    LinearGradient(
                        colors: [.white.opacity(0.38), .clear],
                        startPoint: .top, endPoint: .center
                    )
                )
            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.55), .white.opacity(0.08)],
                        startPoint: .top, endPoint: .bottom
                    ),
                    lineWidth: 0.8
                )
            bars
        }
        .frame(width: size, height: size)
        .shadow(color: Theme.key.opacity(0.28), radius: 4, y: 2)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var bars: some View {
        if active && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                Canvas { ctx, canvasSize in
                    let count = 4
                    let barWidth = canvasSize.width * 0.16
                    let gap = canvasSize.width * 0.12
                    let total = CGFloat(count) * barWidth + CGFloat(count - 1) * gap
                    let startX = (canvasSize.width - total) / 2
                    for index in 0..<count {
                        let phase = t * (4.2 + Double(index) * 0.7) + Double(index) * 1.3
                        let amplitude = 0.28 + 0.52 * abs(sin(phase))
                        let height = canvasSize.height * CGFloat(amplitude)
                        let rect = CGRect(
                            x: startX + CGFloat(index) * (barWidth + gap),
                            y: (canvasSize.height - height) / 2,
                            width: barWidth,
                            height: height
                        )
                        ctx.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(Theme.onKey))
                    }
                }
            }
            .frame(width: size * 0.46, height: size * 0.40)
        } else {
            Image(systemName: "waveform")
                .font(.system(size: size * 0.40, weight: .semibold))
                .foregroundStyle(Theme.onKey)
        }
    }
}
