import Foundation

public enum MouseButton: String, Codable, Sendable, Equatable {
    case left
    case right
}

/// 模型被允许提出的动作。动作只描述用户界面操作，不包含 Shell、脚本或代码执行。
public enum PlannedAction: Sendable, Equatable {
    case tap(x: Double, y: Double, button: MouseButton, count: Int)
    /// 按模型所见的元素清单序号点击（`#N`，从 1 开始）：坐标由原生层从元素清单精确解析，不依赖模型估坐标。
    case tapElement(id: Int, button: MouseButton, count: Int)
    case type(text: String)
    case key(combo: String)
    case scroll(x: Double, y: Double, dx: Double, dy: Double)
    /// 打开或切换到指定应用（应用名或 bundle id），由原生层通过 LaunchServices 完成，不依赖 Spotlight 等系统快捷键。
    case openApp(name: String)
    /// 通过辅助功能直接触发当前应用的菜单项（从菜单栏标题到菜单项文字的 2–4 级路径），不按快捷键、不猜坐标。
    case menu(path: [String])
    case wait(ms: Int)
    /// 需要用户手动处理（登录/扫码/验证码/授权弹窗）时由模型发出，系统暂停等待用户处理完再继续。
    case needUser(reason: String)
    case done

    public var opName: String {
        switch self {
        case .tap: return "tap"
        case .tapElement: return "tap_element"
        case .type: return "type"
        case .key: return "key"
        case .scroll: return "scroll"
        case .openApp: return "open"
        case .menu: return "menu"
        case .wait: return "wait"
        case .needUser: return "need_user"
        case .done: return "done"
        }
    }

    public var isNeedUser: Bool {
        if case .needUser = self { return true }
        return false
    }

    /// 给界面和日志用的脱敏摘要：绝不包含输入的原始文本。
    public var displaySummary: String {
        switch self {
        case .tap(let x, let y, let button, let count):
            let prefix: String
            if button == .right {
                prefix = "右键点击"
            } else if count >= 2 {
                prefix = "双击"
            } else {
                prefix = "点击"
            }
            return "\(prefix) (\(Int(x.rounded())), \(Int(y.rounded())))"
        case .tapElement(let id, let button, let count):
            let prefix: String
            if button == .right {
                prefix = "右键点击"
            } else if count >= 2 {
                prefix = "双击"
            } else {
                prefix = "点击"
            }
            return "\(prefix)元素 #\(id)"
        case .type(let text):
            return "输入文本（\(text.count) 字）"
        case .key(let combo):
            return "按 \(KeyCombo.displayName(forRaw: combo))"
        case .scroll(_, _, let dx, let dy):
            return "滚动 (dx \(Int(dx.rounded())), dy \(Int(dy.rounded())))"
        case .openApp(let name):
            return "打开应用「\(name)」"
        case .menu(let path):
            let joined = path.joined(separator: " › ")
            let shown = joined.count > 48 ? String(joined.prefix(48)) + "…" : joined
            return "菜单「\(shown)」"
        case .wait(let ms):
            return "等待 \(ms) 毫秒"
        case .needUser(let reason):
            let shown = reason.count > 36 ? String(reason.prefix(36)) + "…" : reason
            return "需要你手动处理：\(shown)"
        case .done:
            return "结束任务"
        }
    }
}

public struct ProposedPlan: Sendable, Equatable {
    public let version: Int
    public let note: String
    /// 模型对“这份计划本身”后果的自评风险（0–3）。只用于把确认门槛提高，不能降低策略判定。
    public let risk: RiskLevel
    public let actions: [PlannedAction]
    public let summary: String?

    public init(
        version: Int = 1,
        note: String = "",
        risk: RiskLevel = .l0,
        actions: [PlannedAction],
        summary: String? = nil
    ) {
        self.version = version
        self.note = note
        self.risk = risk
        self.actions = actions
        self.summary = summary
    }

    public var isDone: Bool {
        actions.last == .done
    }

    /// 模型请求用户手动处理（登录/验证/扫码等）的原因；没有则为 nil。
    public var needUserReason: String? {
        for action in actions {
            if case .needUser(let reason) = action { return reason }
        }
        return nil
    }

    /// 实际需要注入的动作，不含终止符 done 与需要用户手动处理的 need_user 标记。
    public var executableActions: [PlannedAction] {
        actions.filter { action in
            if action == .done || action.isNeedUser { return false }
            return true
        }
    }
}
