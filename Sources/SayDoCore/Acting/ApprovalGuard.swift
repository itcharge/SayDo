import AppKit
import CoreGraphics
import Foundation

/// 审批时绑定的现场信息：前台应用 + 目标落点 + 提案时的画面序号。
public struct ApprovalBinding: Sendable, Equatable {
    public let frontmostBundleID: String?
    /// 归一化 0..1000 的落点（取本计划第一个会写界面的点击/滚动动作）；nil 表示按整幅画面比较。
    public let targetPoint: CGPoint?
    public let frameSequence: UInt64

    public init(frontmostBundleID: String?, targetPoint: CGPoint?, frameSequence: UInt64) {
        self.frontmostBundleID = frontmostBundleID
        self.targetPoint = targetPoint
        self.frameSequence = frameSequence
    }
}

public enum ApprovalRecheckOutcome: Sendable, Equatable {
    /// 仍可执行；若带回新帧，执行时以新帧的几何为准。
    case proceed(updatedFrame: FrameSnapshot?)
    /// 审批期间现场已变，本计划作废，原因反馈给模型重新观察。
    case invalidated(reason: String)
}

public protocol FrontmostAppProviding: Sendable {
    func frontmostBundleID() async -> String?
}

public extension FrontmostAppProviding {
    /// 前台应用名称（部分实现可不提供，返回 nil）。
    func frontmostAppName() async -> String? { nil }
}

public protocol ApprovalGuarding: Sendable {
    /// 请求审批前记录现场（前台应用 + 目标落点）。
    func snapshot(for frame: FrameSnapshot, actions: [PlannedAction]) async -> ApprovalBinding
    /// 用户允许后、真正执行前复核现场是否仍与提案一致。
    func recheck(binding: ApprovalBinding, before frame: FrameSnapshot) async -> ApprovalRecheckOutcome
}

/// 真实实现：用 NSWorkspace 读取前台应用，并用最新屏幕帧与提案帧做局部对比。
public struct FrameApprovalGuard: ApprovalGuarding {
    private let frameSource: any FrameProviding
    private let appProvider: any FrontmostAppProviding
    private let matcher: PatchMatcher

    public init(
        frameSource: any FrameProviding,
        appProvider: any FrontmostAppProviding = SystemFrontmostAppProvider(),
        matcher: PatchMatcher = PatchMatcher()
    ) {
        self.frameSource = frameSource
        self.appProvider = appProvider
        self.matcher = matcher
    }

    public func snapshot(for frame: FrameSnapshot, actions: [PlannedAction]) async -> ApprovalBinding {
        let app = await appProvider.frontmostBundleID()
        var targetPoint: CGPoint?
        for action in actions {
            if let point = FramePatchVerifier.focusPoint(of: action) {
                targetPoint = point
                break
            }
        }
        return ApprovalBinding(frontmostBundleID: app, targetPoint: targetPoint, frameSequence: frame.sequence)
    }

    public func recheck(binding: ApprovalBinding, before frame: FrameSnapshot) async -> ApprovalRecheckOutcome {
        let currentApp = await appProvider.frontmostBundleID()
        if let old = binding.frontmostBundleID, let new = currentApp, old != new {
            return .invalidated(reason: "审批等待期间前台应用已从 \(old) 切换到 \(new)")
        }
        guard let fresh = try? await frameSource.capture() else {
            // 采不到复核帧时不贸然作废，交给后续的动作验证兜底。
            return .proceed(updatedFrame: nil)
        }
        if matcher.hasVisibleChange(before: frame, after: fresh, atNormalized: binding.targetPoint) {
            return .invalidated(reason: "审批等待期间目标区域画面已变化")
        }
        return .proceed(updatedFrame: fresh)
    }
}

/// 前台应用来源：读取 NSWorkspace 当前最前面的应用；若最前面的是 SayDo 自己（审批 HUD 持有焦点）则返回 nil。
public struct SystemFrontmostAppProvider: FrontmostAppProviding {
    public init() {}

    public func frontmostBundleID() async -> String? {
        await MainActor.run {
            guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
            if front.processIdentifier == ProcessInfo.processInfo.processIdentifier {
                return nil
            }
            return front.bundleIdentifier
        }
    }

    public func frontmostAppName() async -> String? {
        await MainActor.run {
            guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
            if front.processIdentifier == ProcessInfo.processInfo.processIdentifier {
                return nil
            }
            return front.localizedName
        }
    }
}
