import Foundation

public struct ReviewedAction: Sendable, Equatable {
    public let index: Int
    public let action: PlannedAction
    public let risk: RiskLevel
    public let isAllowed: Bool
    public let blockReason: String?

    public init(index: Int, action: PlannedAction, risk: RiskLevel, isAllowed: Bool, blockReason: String?) {
        self.index = index
        self.action = action
        self.risk = risk
        self.isAllowed = isAllowed
        self.blockReason = blockReason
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

    /// 自动模式下需要逐个确认的危险动作下标（对应 `actions` 里风险 ≥ L2 的可执行动作）。
    /// 为空但 `requiresApproval` 为真时，说明风险来自模型自评或计划级语义，应按整份计划确认。
    public var approvalActionIndexes: [Int] {
        actions
            .filter { $0.action != .done && !$0.action.isNeedUser && $0.risk >= .l2 }
            .map(\.index)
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

    public init(maxTextLength: Int = 2000, maxScrollDelta: Double = 50) {
        self.maxTextLength = maxTextLength
        self.maxScrollDelta = maxScrollDelta
    }

    /// `windowElements` 是本步截图时系统辅助功能读到的前台窗口控件清单；
    /// 用来给“点到删除/发送按钮”或“危险对话框里的确认按钮”设风险地板，模型自评只能抬高风险。
    public func review(
        plan: ProposedPlan,
        instruction: String,
        requestedMode: RunMode,
        windowElements: [AXElementSummary] = []
    ) -> PolicyReview {
        review(
            plan: plan,
            instruction: instruction,
            requestedMode: requestedMode,
            windowElements: windowElements,
            preassessed: [:]
        )
    }

    /// 内部入口：可复用流式到达时并行预评估的单个动作结果。
    /// 缓存项必须来自同模块的 `preassess`，并校验下标与动作完全一致；计划级规则（need_user 混用等）仍在这里重新判断。
    func review(
        plan: ProposedPlan,
        instruction: String,
        requestedMode: RunMode,
        windowElements: [AXElementSummary],
        preassessed: [Int: ReviewedAction]
    ) -> PolicyReview {
        let taskRisk = Self.classifyTask(instruction)
        let planRisk = Self.planRisk(of: plan)
        let effectiveMode = requestedMode

        let reviewed = plan.actions.enumerated().map { index, action -> ReviewedAction in
            if action.isNeedUser, plan.actions.count > 1 {
                return block(index: index, action: action, risk: .l0, reason: "need_user 必须作为计划唯一的动作，不能和其它动作混用")
            }
            if let cached = preassessed[index], cached.index == index, cached.action == action {
                return cached
            }
            return assess(action: action, index: index, taskRisk: taskRisk, elements: windowElements)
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

    /// 单动作预评估：与 `review` 内部 `assess` 使用同一套规则，供流式计划到达时并行预跑安全门。
    func preassess(
        action: PlannedAction,
        at index: Int,
        instruction: String,
        windowElements: [AXElementSummary] = []
    ) -> ReviewedAction {
        assess(
            action: action,
            index: index,
            taskRisk: Self.classifyTask(instruction),
            elements: windowElements
        )
    }

    /// 本计划的风险：取“模型自评 risk”与“实际输入文本的敏感关键词”的最大值，再与动作结构风险在 `maxRisk` 取最大。
    /// 只看本步 `actions` 真正执行的操作：`note`/`summary` 常包含后续意图（如“准备保存文件”“先打开应用再发送”），
    /// 不应升级本步风险，否则普通步骤会被反复要求确认。
    /// 模型只能如实上报更高风险来触发确认；即使模型低报，输入文本的关键词扫描仍可把危险步骤升级为需确认。
    public static func planRisk(of plan: ProposedPlan) -> RiskLevel {
        var risk = plan.risk
        for action in plan.actions {
            if case .type(let text) = action, !text.isEmpty {
                risk = max(risk, classifyTask(text))
            }
        }
        return risk
    }

    private func assess(
        action: PlannedAction,
        index: Int,
        taskRisk: RiskLevel,
        elements: [AXElementSummary]
    ) -> ReviewedAction {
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
            var risk: RiskLevel = .l1
            if let element = ElementTargeting.nearestElement(x: x, y: y, in: elements),
               let floor = Self.elementRiskFloor(element) {
                risk = max(risk, floor)
            }
            return allow(index: index, action: action, risk: risk)

        case .tapElement(let id, _, let count):
            guard id >= 1 else {
                return block(index: index, action: action, risk: .l1, reason: "元素编号必须从 1 开始")
            }
            guard count == 1 || count == 2 else {
                return block(index: index, action: action, risk: .l1, reason: "点击次数只能是 1 或 2")
            }
            guard elements.indices.contains(id - 1) else {
                return block(index: index, action: action, risk: .l1, reason: "引用了不存在的元素 #\(id)（当前清单共 \(elements.count) 项）")
            }
            let element = elements[id - 1]
            var risk: RiskLevel = .l1
            if let floor = Self.elementRiskFloor(element) {
                risk = max(risk, floor)
            }
            return allow(index: index, action: action, risk: risk)

        case .type(let text):
            guard !text.isEmpty else {
                return block(index: index, action: action, risk: .l1, reason: "输入文本不能为空")
            }
            guard text.count <= maxTextLength else {
                return block(index: index, action: action, risk: .l1, reason: "单次输入超过 \(maxTextLength) 字")
            }
            if Self.containsLineBreakOrControl(text) {
                return block(index: index, action: action, risk: .l2, reason: "输入文本包含换行或控制字符（可能触发回车/提交），请拆成多次输入")
            }
            if Self.containsDangerousShellText(text) {
                return block(index: index, action: action, risk: .l3, reason: "输入文本疑似危险 Shell 命令，已拦截")
            }
            // 输入文本本身含密码/支付/发送等语义时，把风险落到该动作上，命令级确认才能单独拦下它。
            let textRisk = Self.classifyTask(text)
            return allow(index: index, action: action, risk: max(.l1, textRisk))

        case .key(let raw):
            do {
                let combo = try KeyCombo.parse(raw)
                if let reason = combo.blockReason {
                    return block(index: index, action: action, risk: .l1, reason: "禁止的组合键（\(reason)）：\(combo.display)")
                }
                let floor = Self.semanticKeyFloor(combo, taskRisk: taskRisk) ?? .l0
                return allow(index: index, action: action, risk: max(.l1, floor))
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
            // 菜单项本质是一次普通界面点击；菜单文字带“保存/删除/导出/发送”等语义时按动作设地板。
            let menuRisk = Self.classifyTask(path.joined(separator: " "))
            return allow(index: index, action: action, risk: max(.l1, menuRisk))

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

    // MARK: - Action-level safety floor

    /// 控件自身的名称/文案，或它所在对话框的标题含危险语义时，返回不可被模型低报绕过的风险地板。
    private static func elementRiskFloor(_ element: AXElementSummary) -> RiskLevel? {
        let labelRisk = classifyTask(element.label)
        let labelFloor: RiskLevel? = labelRisk >= .l2 ? labelRisk : nil

        var dialogFloor: RiskLevel?
        if let dialog = element.dialogTitle, !dialog.isEmpty, !backsOut(element.label) {
            let dialogRisk = classifyTask(dialog)
            if dialogRisk >= .l2 { dialogFloor = dialogRisk }
        }
        switch (labelFloor, dialogFloor) {
        case let (label?, dialog?): return max(label, dialog)
        case let (label?, nil): return label
        case let (nil, dialog?): return dialog
        default: return nil
        }
    }

    private static let backoutLabels: [String] = [
        "取消", "关闭", "返回", "暂不", "放弃", "不保存", "不用了", "以后再说", "拒绝", "不允许",
        "cancel", "close", "back", "don't save", "dont save", "not now", "no", "deny",
    ]

    private static func backsOut(_ label: String) -> Bool {
        let normalized = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return backoutLabels.contains { normalized == $0 || normalized.hasPrefix($0) }
    }

    private static func containsLineBreakOrControl(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || scalar == "\u{0B}" || scalar == "\u{0C}" ||
                scalar == "\u{03}" || scalar == "\u{2028}" || scalar == "\u{2029}" {
                return true
            }
            if CharacterSet.controlCharacters.contains(scalar) { return true }
        }
        return false
    }

    private static let dangerousShellPatterns: [String] = [
        #"\brm\s+-[a-z]*(?:r[a-z]*f|f[a-z]*r)[a-z]*\b"#,
        #"\bsudo\b"#,
        #"\b(?:mkfs(?:\.[a-z0-9]+)?|diskutil\s+erase\w*|csrutil\s+disable)\b"#,
        #"\b(?:curl|wget)\b[^\n\r]{0,240}\|\s*(?:/usr/bin/)?(?:env\s+)?(?:ba|z|k|da)?sh\b"#,
        #"\$\([^)]{0,200}\)"#,
        #"`[^`\n]{0,200}`"#,
        #":\(\)\s*\{"#,
        #"\b(?:osascript|powershell)\b"#,
    ]

    private static func containsDangerousShellText(_ text: String) -> Bool {
        for pattern in dangerousShellPatterns {
            if text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                return true
            }
        }
        return false
    }

    /// 按语义而不仅是字符串识别危险按键：保存/文件删除始终提高；回车/空格在发送/删除类任务中可能提交焦点按钮。
    private static func semanticKeyFloor(_ combo: KeyCombo, taskRisk: RiskLevel) -> RiskLevel? {
        let keyName: String
        switch combo.key {
        case .named(let name): keyName = name
        case .character(let character): keyName = String(character)
        }
        if keyName == "return" || keyName == "space" {
            return taskRisk >= .l2 ? .l2 : nil
        }
        if combo.modifiers.contains(.command) {
            if keyName == "s" { return .l2 } // 保存/覆盖文件
            if keyName == "w" { return .l2 } // 关闭窗口/标签页：可能丢失未保存内容或中断流程
            if keyName == "delete" && !combo.modifiers.contains(.shift) { return .l2 } // Finder 中移到废纸篓
        }
        return nil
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
        "保存", "另存为", "存储", "改设置", "修改设置", "清空", "导出",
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
