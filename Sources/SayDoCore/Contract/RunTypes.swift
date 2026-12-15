import Foundation

public enum RunMode: String, Codable, CaseIterable, Sendable {
    /// 只展示计划并标注，不注入任何事件。
    case annotate
    /// 每份计划执行前都先由用户允许（最严格）。
    case confirm
    /// 默认：普通操作直接执行，只有危险操作（风险 ≥ L2）才先询问用户。
    case auto

    public var title: String {
        switch self {
        case .annotate: return "标注"
        case .confirm: return "步步确认"
        case .auto: return "仅危险确认"
        }
    }

    public var explanation: String {
        switch self {
        case .annotate: return "只展示计划，不操作电脑"
        case .confirm: return "每份计划执行前都先询问你"
        case .auto: return "普通操作直接执行，只有保存、发送、删除、支付等危险操作才先询问你"
        }
    }
}

public enum RiskLevel: Int, Codable, CaseIterable, Sendable, Comparable {
    case l0 = 0
    case l1 = 1
    case l2 = 2
    case l3 = 3

    public static func < (lhs: RiskLevel, rhs: RiskLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var title: String {
        switch self {
        case .l0: return "L0 无副作用"
        case .l1: return "L1 可撤销"
        case .l2: return "L2 需确认"
        case .l3: return "L3 资金/身份"
        }
    }
}

public enum RunStatus: Sendable, Equatable {
    case completed(summary: String?)
    case annotated
    case cancelled(reason: String)
    case blocked(reason: String)
    /// 任务停在需要人工处理的位置（登录/扫码/验证码/授权弹窗），等待用户手动处理。
    case needsUser(reason: String)
    case failed(message: String)

    public var isCompleted: Bool {
        if case .completed = self { return true }
        return false
    }

    public var title: String {
        switch self {
        case .completed: return "任务完成"
        case .annotated: return "标注完成"
        case .cancelled: return "已停止"
        case .blocked: return "已拦截"
        case .needsUser: return "需要你手动处理"
        case .failed: return "未完成"
        }
    }

    public var detail: String {
        switch self {
        case .completed(let summary):
            let text = summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? "模型报告任务已完成。" : text
        case .annotated:
            return "当前是标注模式，没有向桌面注入任何操作。"
        case .cancelled(let reason):
            return reason
        case .blocked(let reason):
            return reason
        case .needsUser(let reason):
            let text = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? "需要你手动完成登录或验证后继续。" : text
        case .failed(let message):
            return message
        }
    }
}

public struct RunOutcome: Sendable, Equatable {
    public let status: RunStatus
    public let steps: Int
    public let planCount: Int
    public let executedActions: Int
    public let elapsedMs: Double
    public let modelID: String

    public init(
        status: RunStatus,
        steps: Int,
        planCount: Int,
        executedActions: Int,
        elapsedMs: Double,
        modelID: String
    ) {
        self.status = status
        self.steps = steps
        self.planCount = planCount
        self.executedActions = executedActions
        self.elapsedMs = elapsedMs
        self.modelID = modelID
    }
}

public enum SayDoError: Error, Equatable, LocalizedError, Sendable {
    case emptyInstruction
    case accessibilityPermissionRequired
    case screenRecordingPermissionRequired
    case cancelled
    case cycleDetected
    case stepLimitReached(Int)

    public var errorDescription: String? {
        switch self {
        case .emptyInstruction:
            return "任务指令不能为空。"
        case .accessibilityPermissionRequired:
            return "缺少辅助功能权限，请先在权限引导中授权后再执行。"
        case .screenRecordingPermissionRequired:
            return "缺少屏幕录制权限，请先在权限引导中授权并重启 SayDo。"
        case .cancelled:
            return "任务已取消。"
        case .cycleDetected:
            return "检测到连续重复动作，已停止以避免死循环。"
        case .stepLimitReached(let limit):
            return "达到最大步数 \(limit)，任务仍未完成。"
        }
    }
}
