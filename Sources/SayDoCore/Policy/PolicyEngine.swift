import Foundation

public struct ReviewedAction: Sendable, Equatable {
    public let index: Int
    public let action: PlannedAction
    public let risk: RiskLevel
    public let isAllowed: Bool
    public let blockReason: String?
    /// 本地影响评估命中的类别与控件文字（仅用于需要确认的动作展示，不改变模型输出）。
    public let impact: ImpactKind
    public let impactLabel: String?

    public init(
        index: Int,
        action: PlannedAction,
        risk: RiskLevel,
        isAllowed: Bool,
        blockReason: String?,
        impact: ImpactKind = .none,
        impactLabel: String? = nil
    ) {
        self.index = index
        self.action = action
        self.risk = risk
        self.isAllowed = isAllowed
        self.blockReason = blockReason
        self.impact = impact
        self.impactLabel = impactLabel
    }
}

public struct PolicyReview: Sendable, Equatable {
    public let requestedMode: RunMode
    public let effectiveMode: RunMode
    public let downgradeReason: String?
    /// 任务级风险（由用户指令关键词识别，仅作展示与基线参考）。
    public let taskRisk: RiskLevel
    /// 本计划的风险（模型自评 risk、计划说明/输入文本关键词、动作结构风险三者取最大）。
    public let planRisk: RiskLevel
    public let actions: [ReviewedAction]
    public let requiresApproval: Bool

    public init(
        requestedMode: RunMode,
        effectiveMode: RunMode,
        downgradeReason: String?,
        taskRisk: RiskLevel,
        planRisk: RiskLevel = .l0,
        actions: [ReviewedAction],
        requiresApproval: Bool
    ) {
        self.requestedMode = requestedMode
        self.effectiveMode = effectiveMode
        self.downgradeReason = downgradeReason
        self.taskRisk = taskRisk
        self.planRisk = planRisk
        self.actions = actions
        self.requiresApproval = requiresApproval
    }

    public var isAllowed: Bool {
        actions.allSatisfy(\.isAllowed)
    }

    public var blockedActions: [ReviewedAction] {
        actions.filter { !$0.isAllowed }
    }

    public var executableActions: [PlannedAction] {
        actions.map(\.action).filter { $0 != .done && !$0.isNeedUser }
    }

    public var maxRisk: RiskLevel {
        max(planRisk, actions.map(\.risk).max() ?? .l0)
    }

    public var blockMessage: String {
        let blocked = blockedActions
        guard !blocked.isEmpty else { return "" }
        return blocked
            .map { "第 \($0.index + 1) 个动作：\($0.blockReason ?? "未通过策略校验")" }
            .joined(separator: "；")
    }
}

/// 原生策略层：判断动作是否允许，以及是否需要用户确认。模型输出不可信，必须全部经过这里。
public struct PolicyEngine: Sendable {
    public let maxTextLength: Int
    public let maxScrollDelta: Double
    public let impactEvaluator: ImpactEvaluator

    public init(
        maxTextLength: Int = 2000,
        maxScrollDelta: Double = 50,
        impactEvaluator: ImpactEvaluator = ImpactEvaluator()
    ) {
        self.maxTextLength = maxTextLength
        self.maxScrollDelta = maxScrollDelta
        self.impactEvaluator = impactEvaluator
    }

    public func review(
        plan: ProposedPlan,
        instruction: String,
        requestedMode: RunMode,
        context: PolicyContext = PolicyContext()
    ) -> PolicyReview {
        let taskRisk = Self.classifyTask(instruction)
        let planRisk = Self.planRisk(of: plan)
        let effectiveMode = requestedMode

        let reviewed = plan.actions.enumerated().map { index, action -> ReviewedAction in
            if action.isNeedUser, plan.actions.count > 1 {
                return block(index: index, action: action, risk: .l0, reason: "need_user 必须作为计划唯一的动作，不能和其它动作混用")
            }
            let base = assess(action: action, index: index)
            guard base.isAllowed else { return base }
            // 本地影响评估只能把风险调高，不能调低模型自评或结构风险。
            let match = impactEvaluator.match(for: action, context: context)
            let risk = max(base.risk, impactEvaluator.risk(for: match.kind))
            return ReviewedAction(
                index: index,
                action: action,
                risk: risk,
                isAllowed: true,
                blockReason: nil,
                impact: match.kind,
                impactLabel: match.label
            )
        }
        let allAllowed = reviewed.allSatisfy(\.isAllowed)
        let hasExecutableAction = plan.executableActions.isEmpty == false
        let needsApproval: Bool
        switch effectiveMode {
        case .annotate:
            needsApproval = false
        case .confirm:
            // 逐步确认模式：每份有动作的计划都要用户允许。
            needsApproval = true
        case .auto:
            // 默认模式：只对危险计划请求确认——模型自评风险、计划说明/输入文本中的危险关键词、
            // 以及动作结构风险，任一达到 L2 及以上即确认；普通点击、输入、滚动、等待不打扰用户。
            needsApproval = planRisk >= .l2 || reviewed.contains { $0.risk >= .l2 }
        }

        return PolicyReview(
            requestedMode: requestedMode,
            effectiveMode: effectiveMode,
            downgradeReason: nil,
            taskRisk: taskRisk,
            planRisk: planRisk,
            actions: reviewed,
            requiresApproval: allAllowed && hasExecutableAction && needsApproval
        )
    }

    /// 本计划的风险：取「模型自评 risk」与「输入文本里的敏感身份信息（L3）」的最大值，再与动作级风险在 `maxRisk` 取最大。
    /// 只看本步 `actions` 真正执行的操作：`note`/`summary` 常包含后续意图（如“准备保存文件”“先打开应用再发送”），
    /// 不应升级本步风险，否则普通步骤会被反复要求确认。
    /// 输入文本里的普通动作词（发送/保存/删除等）不再做关键词扫描——它们由本地影响评估按控件、应用类别与换行语义判定，
    /// 避免「输入一句话里提到发送」就被误弹确认，同时模型低报风险时仍由本地判定兜底。
    public static func planRisk(of plan: ProposedPlan) -> RiskLevel {
        var risk = plan.risk
        for action in plan.actions {
            if case .type(let text) = action, !text.isEmpty {
                risk = max(risk, sensitiveTextRisk(text))
            }
        }
        return risk
    }

    /// 输入文本里的敏感身份信息（密码/验证码/银行卡/私钥等）仍按 L3 处理；其余文本不提升风险。
    public static func sensitiveTextRisk(_ text: String) -> RiskLevel {
        let lower = text.lowercased()
        if l3ChineseTerms.contains(where: { lower.contains($0) }) {
            return .l3
        }
        let tokens = englishTokens(in: lower)
        if !tokens.isEmpty,
           matchesEnglish(tokens: tokens, words: l3EnglishWords) || containsAny(phrase: l3EnglishPhrases, tokens: tokens) {
            return .l3
        }
        return .l0
    }

    private func assess(action: PlannedAction, index: Int) -> ReviewedAction {
        switch action {
        case .done:
            return allow(index: index, action: action, risk: .l0)

        case .needUser(let reason):
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 200 else {
                return block(index: index, action: action, risk: .l0, reason: "need_user 需要填写简短原因")
            }
            return allow(index: index, action: action, risk: .l0)

        case .wait(let ms):
            guard (50...3000).contains(ms) else {
                return block(index: index, action: action, risk: .l0, reason: "等待时长需在 50–3000 毫秒之间")
            }
            return allow(index: index, action: action, risk: .l0)

        case .tap(let x, let y, _, let count):
            if let reason = coordinateProblem(x: x, y: y) {
                return block(index: index, action: action, risk: .l1, reason: reason)
            }
            guard count == 1 || count == 2 else {
                return block(index: index, action: action, risk: .l1, reason: "点击次数只能是 1 或 2")
            }
            return allow(index: index, action: action, risk: .l1)

        case .tapTarget(let targetIndex, _, let count):
            guard (1...999).contains(targetIndex) else {
                return block(index: index, action: action, risk: .l1, reason: "控件编号需在 1–999 之间")
            }
            guard count == 1 || count == 2 else {
                return block(index: index, action: action, risk: .l1, reason: "点击次数只能是 1 或 2")
            }
            return allow(index: index, action: action, risk: .l1)

        case .type(let text):
            guard !text.isEmpty else {
                return block(index: index, action: action, risk: .l1, reason: "输入文本不能为空")
            }
            guard text.count <= maxTextLength else {
                return block(index: index, action: action, risk: .l1, reason: "单次输入超过 \(maxTextLength) 字")
            }
            return allow(index: index, action: action, risk: .l1)

        case .key(let raw):
            do {
                let combo = try KeyCombo.parse(raw)
                if let reason = combo.blockReason {
                    return block(index: index, action: action, risk: .l1, reason: "禁止的组合键（\(reason)）：\(combo.display)")
                }
                return allow(index: index, action: action, risk: .l1)
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? "无法解析"
                return block(index: index, action: action, risk: .l1, reason: "按键组合无效：\(message)")
            }

        case .openApp(let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 80,
                  !trimmed.contains("/"), !trimmed.contains("\\"),
                  !trimmed.contains("\0") else {
                return block(index: index, action: action, risk: .l1, reason: "应用名无效")
            }
            return allow(index: index, action: action, risk: .l1)

        case .menu(let path):
            guard (2...4).contains(path.count) else {
                return block(index: index, action: action, risk: .l1, reason: "菜单路径需包含 2–4 级（菜单栏标题到菜单项）")
            }
            for component in path {
                let trimmed = component.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed.count <= 80,
                      !trimmed.contains("\n"), !trimmed.contains("\r"), !trimmed.contains("\0"),
                      trimmed != ".", trimmed != ".." else {
                    return block(index: index, action: action, risk: .l1, reason: "菜单路径包含无效项")
                }
            }
            // 菜单项本质是一次普通界面点击（可能触发保存/删除等后果时由模型自评 risk 升级确认），结构风险按 L1。
            return allow(index: index, action: action, risk: .l1)

        case .scroll(let x, let y, let dx, let dy):
            if let reason = coordinateProblem(x: x, y: y) {
                return block(index: index, action: action, risk: .l0, reason: reason)
            }
            guard abs(dx) <= maxScrollDelta, abs(dy) <= maxScrollDelta else {
                return block(index: index, action: action, risk: .l0, reason: "单次滚动幅度不能超过 \(Int(maxScrollDelta)) 行")
            }
            guard dx != 0 || dy != 0 else {
                return block(index: index, action: action, risk: .l0, reason: "滚动量不能同时为 0")
            }
            return allow(index: index, action: action, risk: .l0)
        }
    }

    private func coordinateProblem(x: Double, y: Double) -> String? {
        guard x.isFinite, (0.0...1000.0).contains(x) else {
            return "x 超出 0..1000 范围"
        }
        guard y.isFinite, (0.0...1000.0).contains(y) else {
            return "y 超出 0..1000 范围"
        }
        return nil
    }

    private func allow(index: Int, action: PlannedAction, risk: RiskLevel) -> ReviewedAction {
        ReviewedAction(index: index, action: action, risk: risk, isAllowed: true, blockReason: nil)
    }

    private func block(index: Int, action: PlannedAction, risk: RiskLevel, reason: String) -> ReviewedAction {
        ReviewedAction(index: index, action: action, risk: risk, isAllowed: false, blockReason: reason)
    }

    // MARK: - Task risk

    private static let l3ChineseTerms = [
        "支付", "付款", "转账", "汇款", "购买", "下单", "结算", "充值", "提现",
        "密码", "验证码", "银行卡", "卡号", "身份证", "私钥", "助记词",
        "永久删除", "格式化", "恢复出厂", "清空回收站", "清空废纸篓",
        "退出登录", "注销账号", "注销账户",
    ]

    private static let l3EnglishWords: Set<String> = [
        "pay", "pays", "paying", "paid", "payment", "payments", "transfer", "remit", "purchase",
        "purchasing", "checkout", "password", "passwords", "passcode", "passcodes", "otp", "otps",
        "cvv", "cvvs", "pin", "pins", "seed", "mnemonic", "format", "erase", "erasing", "wipe",
        "wiping", "credential", "credentials",
    ]

    private static let l3EnglishPhrases: [[String]] = [
        ["log", "out"], ["logging", "out"], ["sign", "out"], ["signing", "out"],
        ["factory", "reset"], ["permanently", "delete"], ["permanently", "deleting"],
        ["private", "key"], ["credit", "card"], ["bank", "account"], ["delete", "account"],
        ["deleting", "account"], ["empty", "trash"],
    ]

    private static let l2ChineseTerms = [
        "发送", "发给", "发邮件", "发消息", "回复邮件", "提交", "上传",
        "删除", "移除", "覆盖", "安装", "授权", "共享", "分享", "发布",
        "保存", "改设置", "修改设置", "清空", "导出",
    ]

    private static let l2EnglishWords: Set<String> = [
        "send", "resend", "submit", "upload", "delete", "deleting", "remove", "removing", "overwrite",
        "overwriting", "install", "share", "sharing", "publish", "post", "save", "saving",
        "reply", "replies", "replied", "comment", "empty", "export", "grant", "revoke", "revoking",
    ]

    private static let l2EnglishPhrases: [[String]] = [
        ["send", "email"], ["send", "message"], ["reply", "all"],
    ]

    /// 任务级风险底线。保守优先：拿不准时向上归类，宁可多一次确认。
    /// 英文词按词根前缀匹配（长度 ≥ 4），覆盖 sending / deleting / sharing 等变化，避免派生词漏判。
    public static func classifyTask(_ instruction: String) -> RiskLevel {
        let lower = instruction.lowercased()
        if l3ChineseTerms.contains(where: { lower.contains($0) }) {
            return .l3
        }
        let tokens = englishTokens(in: lower)
        if !tokens.isEmpty {
            if matchesEnglish(tokens: tokens, words: l3EnglishWords) || containsAny(phrase: l3EnglishPhrases, tokens: tokens) {
                return .l3
            }
        }

        if l2ChineseTerms.contains(where: { lower.contains($0) }) {
            return .l2
        }
        if !tokens.isEmpty {
            if matchesEnglish(tokens: tokens, words: l2EnglishWords) || containsAny(phrase: l2EnglishPhrases, tokens: tokens) {
                return .l2
            }
        }
        return .l0
    }

    private static func matchesEnglish(tokens: [String], words: Set<String>) -> Bool {
        for token in tokens {
            if words.contains(token) {
                return true
            }
            for word in words where word.count >= 4 && token.hasPrefix(word) {
                return true
            }
        }
        return false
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

    private static func containsAny(phrase phrases: [[String]], tokens: [String]) -> Bool {
        for phrase in phrases where !phrase.isEmpty && phrase.count <= tokens.count {
            for start in 0...(tokens.count - phrase.count) {
                if Array(tokens[start..<(start + phrase.count)]) == phrase {
                    return true
                }
            }
        }
        return false
    }
}
