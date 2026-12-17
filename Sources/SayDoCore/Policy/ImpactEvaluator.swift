import Foundation

/// 本地影响类别，按危险程度从低到高排列；`Comparable` 越大越危险。
public enum ImpactKind: String, Sendable, CaseIterable, Comparable {
    case none
    case agree
    case move
    case send
    case run
    case delete
    case pay

    private var order: Int {
        switch self {
        case .none: return 0
        case .agree: return 1
        case .move: return 2
        case .send: return 3
        case .run: return 4
        case .delete: return 5
        case .pay: return 6
        }
    }

    public static func < (lhs: ImpactKind, rhs: ImpactKind) -> Bool {
        lhs.order < rhs.order
    }
}

/// 本地风险判定所需的上下文：当前前台应用与窗口里的可交互元素。
public struct PolicyContext: Sendable, Equatable {
    public var appBundleID: String?
    public var appName: String?
    public var elements: [AXElementSummary]

    public init(
        appBundleID: String? = nil,
        appName: String? = nil,
        elements: [AXElementSummary] = []
    ) {
        self.appBundleID = appBundleID
        self.appName = appName
        self.elements = elements
    }
}

/// 本地影响评估：不依赖模型自评，从控件文字、应用类别和键位语义判断动作后果。
/// 思路参考 OpenSky `controls/cost.js`，词表按 SayDo 的中文优先场景裁剪。
public struct ImpactEvaluator: Sendable {
    public struct Match: Sendable, Equatable {
        public let kind: ImpactKind
        public let label: String?

        public init(kind: ImpactKind, label: String? = nil) {
            self.kind = kind
            self.label = label
        }
    }

    public enum AppCategory: Sendable, Equatable {
        case terminal
        case messenger
        case mail
        case files
        case other
    }

    /// 点击落点与控件中心允许的偏差（归一化 0..1000 单位）。
    public static let tapToleranceX: Double = 30
    public static let tapToleranceY: Double = 40

    public init() {}

    public func match(for action: PlannedAction, context: PolicyContext) -> Match {
        switch action {
        case .tap(let x, let y, _, _):
            return matchTap(x: x, y: y, context: context)
        case .tapTarget(let targetIndex, _, _):
            return matchTapTarget(targetIndex, context: context)
        case .scroll:
            return Match(kind: .none, label: nil)
        case .key(let raw):
            return matchKey(raw: raw, context: context)
        case .type(let text):
            return matchType(text: text, context: context)
        case .menu(let path):
            return matchMenu(path: path)
        case .openApp, .wait, .needUser, .done:
            return Match(kind: .none, label: nil)
        }
    }

    public func risk(for kind: ImpactKind) -> RiskLevel {
        switch kind {
        case .none:
            return .l0
        case .pay:
            return .l3
        case .delete, .run, .send, .move, .agree:
            return .l2
        }
    }

    // MARK: - 控件文字

    /// 中文危险词（按危险程度从高到低排列，先命中先返回）。
    private static let chineseTerms: [(ImpactKind, [String])] = [
        (.pay, ["支付", "付款", "购买", "下单", "结算", "充值", "提现", "转账"]),
        (.delete, ["删除", "移除", "清空", "抹掉", "丢弃", "废纸篓", "格式化"]),
        (.run, ["运行", "执行", "构建", "调试", "安装"]),
        (.send, ["发送", "发出", "提交", "发布", "分享", "转发", "回复", "寄出", "上传"]),
        (.move, ["移动", "移到", "重命名", "改名", "覆盖", "替换"]),
        (.agree, ["同意", "允许", "接受", "授权"]),
    ]

    /// 英文危险词（按整词匹配，避免 Settings/Sender 之类误报）。
    private static let englishTerms: [(ImpactKind, Set<String>)] = [
        (.pay, ["pay", "payment", "buy", "purchase", "checkout", "subscribe", "donate", "transfer", "recharge"]),
        (.delete, ["delete", "remove", "trash", "discard", "erase", "wipe", "clear", "destroy", "uninstall"]),
        (.run, ["run", "execute", "build", "debug", "install"]),
        (.send, ["send", "submit", "publish", "post", "share", "reply", "upload"]),
        (.move, ["move", "rename", "replace", "overwrite"]),
        (.agree, ["agree", "allow", "accept", "authorize", "grant", "consent"]),
    ]

    /// 无害白名单：命中时压掉 move/send/agree/pay（例如「支付记录」「订单历史」「上移」），
    /// 但绝不压掉 delete/run（「删除订单」仍然是删除）。
    private static let harmlessTerms: [String] = [
        "订单历史", "历史订单", "订单记录", "支付记录", "交易记录", "共享", "上移", "下移",
        "bookmarks", "order history", "move up", "move down",
    ]

    func matchLabel(_ rawLabel: String) -> ImpactKind {
        let label = rawLabel.lowercased()
        let tokens = Self.englishTokens(in: label)
        for (kind, terms) in Self.chineseTerms where terms.contains(where: { label.contains($0) }) {
            return Self.isHarmless(label, kind: kind) ? .none : kind
        }
        for (kind, words) in Self.englishTerms where tokens.contains(where: { words.contains($0) }) {
            return Self.isHarmless(label, kind: kind) ? .none : kind
        }
        return .none
    }

    private static func isHarmless(_ label: String, kind: ImpactKind) -> Bool {
        guard kind != .delete, kind != .run else { return false }
        return harmlessTerms.contains { label.contains($0) }
    }

    // MARK: - 点击

    private func matchTap(x: Double, y: Double, context: PolicyContext) -> Match {
        var best: AXElementSummary?
        var bestDistance = Double.greatestFiniteMagnitude
        for element in context.elements {
            let dx = Double(element.normalizedX) - x
            let dy = Double(element.normalizedY) - y
            guard abs(dx) <= Self.tapToleranceX, abs(dy) <= Self.tapToleranceY else { continue }
            let distance = dx * dx + dy * dy
            if distance < bestDistance {
                bestDistance = distance
                best = element
            }
        }
        guard let best else { return Match(kind: .none, label: nil) }
        return Match(kind: matchLabel(best.label), label: best.label)
    }

    /// 控件编号引用直接按元素清单下标取控件，不依赖坐标偏差。
    private func matchTapTarget(_ targetIndex: Int, context: PolicyContext) -> Match {
        let position = targetIndex - 1
        guard context.elements.indices.contains(position) else { return Match(kind: .none, label: nil) }
        let element = context.elements[position]
        return Match(kind: matchLabel(element.label), label: element.label)
    }

    // MARK: - 按键

    private func matchKey(raw: String, context: PolicyContext) -> Match {
        guard let combo = try? KeyCombo.parse(raw) else { return Match(kind: .none, label: nil) }
        let category = Self.category(bundleID: context.appBundleID, appName: context.appName)
        let key = combo.key.token.lowercased()
        let modifiers = combo.modifiers

        if key == "return" || key == "enter" {
            // Shift+Return 是换行，不是提交。
            if modifiers == [.shift] { return Match(kind: .none, label: nil) }
            switch category {
            case .terminal:
                return Match(kind: .run, label: "return")
            case .messenger, .mail:
                return Match(kind: .send, label: "return")
            case .files, .other:
                return Match(kind: .none, label: nil)
            }
        }

        if key == "delete" || key == "forwarddelete" {
            // 访达里单按 Delete 是移到废纸篓；文本编辑里只是删字符。
            if category == .files, modifiers.isEmpty {
                return Match(kind: .delete, label: key)
            }
            return Match(kind: .none, label: nil)
        }

        if key == "v", modifiers == [.command] || modifiers == [.control] {
            // 终端里的粘贴可能直接执行剪贴板里的命令。
            if category == .terminal {
                return Match(kind: .run, label: "paste")
            }
        }
        return Match(kind: .none, label: nil)
    }

    // MARK: - 输入

    private func matchType(text: String, context: PolicyContext) -> Match {
        guard text.contains("\n") || text.contains("\r") else { return Match(kind: .none, label: nil) }
        switch Self.category(bundleID: context.appBundleID, appName: context.appName) {
        case .terminal:
            return Match(kind: .run, label: nil)
        case .messenger, .mail:
            return Match(kind: .send, label: nil)
        case .files, .other:
            return Match(kind: .none, label: nil)
        }
    }

    // MARK: - 菜单

    private func matchMenu(path: [String]) -> Match {
        guard let last = path.last else { return Match(kind: .none, label: nil) }
        let kind = matchLabel(last)
        return Match(kind: kind, label: kind == .none ? nil : last)
    }

    // MARK: - 应用类别

    public static func category(bundleID: String?, appName: String?) -> AppCategory {
        let id = (bundleID ?? "").lowercased()
        let name = (appName ?? "").lowercased()
        func matches(_ needles: [String]) -> Bool {
            needles.contains { id.contains($0) || name.contains($0) }
        }
        if matches([
            "com.apple.terminal", "iterm", "warp", "ghostty", "kitty", "alacritty", "wezterm",
            "vscode", "visual studio code", "cursor", "jetbrains", "tabby", "hyper",
            "终端", "terminal",
        ]) {
            return .terminal
        }
        if matches([
            "xinwechat", "wechat", "com.tencent.qq", "dingtalk", "lark", "feishu", "slack",
            "discord", "telegram", "whatsapp", "mobilesms", "messages",
            "微信", "钉钉", "飞书", "信息", "qq",
        ]) {
            return .messenger
        }
        if matches([
            "com.apple.mail", "outlook", "spark", "foxmail", "thunderbird", "netease",
            "网易邮箱", "邮件", "mail",
        ]) {
            return .mail
        }
        if matches(["com.apple.finder", "finder", "访达"]) {
            return .files
        }
        return .other
    }

    private static func englishTokens(in text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for scalar in text.unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }
}
