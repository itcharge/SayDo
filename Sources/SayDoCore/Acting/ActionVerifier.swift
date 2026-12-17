import CoreGraphics
import Foundation

/// 动作执行后的验证器：判断动作是否在界面上产生了可见效果。
public protocol PostActionVerifying: Sendable {
    /// - Parameters:
    ///   - action: 刚执行完的动作。
    ///   - before: 该动作执行前的对比基线帧。
    func verify(action: PlannedAction, before: FrameSnapshot) async -> VerificationResult
}

/// 基于屏幕帧的验证器：动作后先等界面稳定，再采一帧与基线做局部区块对比；
/// 没有变化时再等一小段做第二次采样，仍无变化才判定为 `.unchanged`（避免动画/渲染延迟造成误判）。
public struct FramePatchVerifier: PostActionVerifying {
    private let frameSource: any FrameProviding
    private let matcher: PatchMatcher
    private let settleMs: Int
    private let resampleMs: Int

    public init(
        frameSource: any FrameProviding,
        matcher: PatchMatcher = PatchMatcher(),
        settleMs: Int = 180,
        resampleMs: Int = 120
    ) {
        self.frameSource = frameSource
        self.matcher = matcher
        self.settleMs = max(0, settleMs)
        self.resampleMs = max(0, resampleMs)
    }

    public func verify(action: PlannedAction, before: FrameSnapshot) async -> VerificationResult {
        guard Self.isVerifiable(action) else {
            return VerificationResult(outcome: .changed, observed: nil)
        }
        let point = Self.focusPoint(of: action)

        guard let first = await captureFrame() else {
            // 采不到验证帧时不贸然判「没变化」，避免把正常动作误报成失败。
            return VerificationResult(outcome: .changed, observed: nil)
        }
        if matcher.hasVisibleChange(before: before, after: first, atNormalized: point) {
            return VerificationResult(outcome: .changed, observed: first)
        }

        await sleep(milliseconds: resampleMs)
        guard let second = await captureFrame() else {
            return VerificationResult(outcome: .changed, observed: first)
        }
        if matcher.hasVisibleChange(before: before, after: second, atNormalized: point) {
            return VerificationResult(outcome: .changed, observed: second)
        }
        return VerificationResult(outcome: .unchanged, observed: second)
    }

    /// 只有会改变界面状态的输入类动作需要验证；`wait` 只是等待、`open` 会切换应用（下一步自然采到新画面）。
    public static func isVerifiable(_ action: PlannedAction) -> Bool {
        switch action {
        case .tap, .tapTarget, .type, .key, .scroll, .menu:
            return true
        case .openApp, .wait, .needUser, .done:
            return false
        }
    }

    /// 点击/滚动按落点做局部对比；输入、按键、菜单按整幅对比。
    public static func focusPoint(of action: PlannedAction) -> CGPoint? {
        switch action {
        case .tap(let x, let y, _, _):
            return CGPoint(x: x, y: y)
        case .scroll(let x, let y, _, _):
            return CGPoint(x: x, y: y)
        case .tapTarget, .type, .key, .menu, .openApp, .wait, .needUser, .done:
            return nil
        }
    }

    private func captureFrame() async -> FrameSnapshot? {
        await sleep(milliseconds: settleMs)
        return try? await frameSource.capture()
    }

    private func sleep(milliseconds: Int) async {
        guard milliseconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000)
    }
}
