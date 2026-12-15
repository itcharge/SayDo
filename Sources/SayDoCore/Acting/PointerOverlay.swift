import CoreGraphics
import Foundation

/// 虚拟鼠标视觉反馈的动作种类。
public enum PointerActionKind: Sendable, Equatable {
    case click
    case rightClick
    case doubleClick
    case scroll
}

/// 壳层实现的虚拟鼠标展示层。
///
/// 约定：
/// - 只做视觉反馈（移动、按下、波纹），绝不移动系统指针，也不接收鼠标事件；
/// - 实现方必须保证浮层 `ignoresMouseEvents = true` 且不会成为 key window，避免干扰用户点击「允许这一步」。
@MainActor
public protocol PointerOverlay: AnyObject, Sendable {
    /// 把虚拟鼠标移动到全局 CG 坐标（左上原点，points）。
    func movePointer(to point: CGPoint) async
    /// 在当前位置播放点击/滚动反馈动画，并短暂等待让反馈可见。
    func flashPointer(_ kind: PointerActionKind) async
    /// 立即隐藏虚拟鼠标。
    func hidePointer()
}
