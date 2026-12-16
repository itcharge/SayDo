import Foundation

/// 本地快速路径命中的单步计划：简单明确的命令不调用模型，直接基于当前窗口元素清单生成动作；
/// 仍然完整经过原生策略与确认流程（危险控件、危险按键照样提升风险并询问）。
public struct LocalRoute: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case click
        case open
        case scroll
        case key
        case type
    }

    public let kind: Kind
    public let plan: ProposedPlan
    /// 执行成功后的脱敏结果说明（不包含输入的敏感原文）。
    public let completionSummary: String

    public init(kind: Kind, plan: ProposedPlan, completionSummary: String) {
        self.kind = kind
        self.plan = plan
        self.completionSummary = completionSummary
    }
}

/// 本地命令路由（确定性、零模型调用、零 token）：
/// 只识别「点击某控件 / 打开某应用 / 向上或向下滚动 / 按单个导航键 / 输入一小段普通文本」这类单动作命令，
/// 目标有歧义、含多个动作或任何不确定情况一律返回 nil，交给模型规划。
public enum LocalCommandRouter {
    public static func route(instruction: String, windowElements: [AXElementSummary]) -> LocalRoute? {
        let raw = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.count <= 120 else { return nil }
        guard !raw.contains("\n"), !raw.contains("\r") else { return nil }
        let text = trimTrailingPunctuation(raw)
        guard !text.isEmpty else { return nil }
        // 「先…再…」「然后」「并且」这类多步或带条件的句子交给模型。
        if containsMultiStepMarker(text) { return nil }

        if let route = routeClick(text, elements: windowElements) { return route }
        if let route = routeOpen(text) { return route }
        if let route = routeScroll(text) { return route }
        if let route = routeKey(text) { return route }
        if let route = routeType(text) { return route }
        return nil
    }

    // MARK: - Click

    private static func routeClick(_ text: String, elements: [AXElementSummary]) -> LocalRoute? {
        let stripped = stripPoliteness(text)
        guard !elements.isEmpty else { return nil }

        let lower = stripped.lowercased()
        var remainder: String?
        var button: MouseButton = .left
        var count = 1

        let englishPrefixes: [(prefix: String, button: MouseButton, count: Int)] = [
            ("double click ", .left, 2),
            ("double-click ", .left, 2),
            ("right click ", .right, 1),
            ("right-click ", .right, 1),
            ("click on ", .left, 1),
            ("click ", .left, 1),
            ("tap ", .left, 1),
            ("press ", .left, 1),
            ("select ", .left, 1),
        ]
        for item in englishPrefixes where lower.hasPrefix(item.prefix) {
            button = item.button
            count = item.count
            remainder = String(stripped.dropFirst(item.prefix.count))
            break
        }
        if remainder == nil {
            let chinesePrefixes: [(prefix: String, button: MouseButton, count: Int)] = [
                ("右键点击", .right, 1),
                ("右键单击", .right, 1),
                ("右击", .right, 1),
                ("双击", .left, 2),
                ("轻点两下", .left, 2),
                ("点击", .left, 1),
                ("轻点", .left, 1),
                ("点一下", .left, 1),
                ("点选", .left, 1),
                ("点开", .left, 1),
            ]
            for item in chinesePrefixes where stripped.hasPrefix(item.prefix) {
                button = item.button
                count = item.count
                remainder = String(stripped.dropFirst(item.prefix.count))
                break
            }
        }
        guard var target = remainder?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty else {
            return nil
        }
        // 去掉「点击 一下 搜索框」里的「一下」与常见英文冠词。
        for filler in ["一下", "那个", "这个", "the ", "a ", "an "] {
            if target.hasPrefix(filler), target.count > filler.count {
                target = String(target.dropFirst(filler.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        // 去掉包裹的引号/括号，以及「按钮/链接」等后缀（原样优先，去后缀作为备选）。
        let candidates = clickTargetCandidates(target)
        for candidate in candidates {
            guard let (id, element) = matchUniqueElement(candidate, in: elements) else { continue }
            let action = PlannedAction.tapElement(id: id, button: button, count: count)
            let verb: String
            if button == .right { verb = "已右键点击" } else if count == 2 { verb = "已双击" } else { verb = "已点击" }
            return LocalRoute(
                kind: .click,
                plan: ProposedPlan(
                    version: 1,
                    note: "本地快速路径：\(verb)控件「\(element.label)」",
                    risk: .l0,
                    actions: [action],
                    summary: nil
                ),
                completionSummary: "\(verb)「\(element.label)」。"
            )
        }
        return nil
    }

    private static func clickTargetCandidates(_ raw: String) -> [String] {
        var results: [String] = []
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let unwrapped = trimSurroundingQuotes(trimmed)
        if !unwrapped.isEmpty { results.append(unwrapped) }
        for suffix in ["按钮", "按钮吧", "链接", "图标", "标签页", "标签", "选项", "输入框", "搜索框", "文本框", " button", " link", " tab", " icon", " field", " box"] where unwrapped.lowercased().hasSuffix(suffix) {
            let stripped = String(unwrapped.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if !stripped.isEmpty, !results.contains(stripped) { results.append(stripped) }
        }
        return results
    }

    /// 只在目标能唯一确定时命中：先精确匹配，再单向包含匹配；重复标签（多处在同一文字）视为歧义。
    private static func matchUniqueElement(
        _ target: String,
        in elements: [AXElementSummary]
    ) -> (id: Int, element: AXElementSummary)? {
        let needle = normalizeLabel(target)
        guard needle.count >= 1 else { return nil }
        let exactIndexes = elements.indices.filter { normalizeLabel(elements[$0].label) == needle }
        if !exactIndexes.isEmpty {
            let unique = deduplicated(elements, indexes: exactIndexes)
            guard unique.count == 1 else { return nil }
            return unique[0]
        }
        guard needle.count >= 2 else { return nil }
        let containedIndexes = elements.indices.filter { normalizeLabel(elements[$0].label).contains(needle) }
        let unique = deduplicated(elements, indexes: containedIndexes)
        guard unique.count == 1 else { return nil }
        return unique[0]
    }

    /// 同一文字且位置相近的条目视为同一个控件；不同位置的同名控件保留多个（表示歧义）。
    private static func deduplicated(
        _ elements: [AXElementSummary],
        indexes: [Int]
    ) -> [(id: Int, element: AXElementSummary)] {
        var result: [(id: Int, element: AXElementSummary)] = []
        for index in indexes {
            let item = elements[index]
            let duplicate = result.contains { existing in
                existing.element.role == item.role && existing.element.label == item.label &&
                abs(existing.element.normalizedX - item.normalizedX) <= 8 &&
                abs(existing.element.normalizedY - item.normalizedY) <= 8
            }
            if !duplicate {
                result.append((id: index + 1, element: item))
            }
        }
        return result
    }

    // MARK: - Open app

    private static func routeOpen(_ text: String) -> LocalRoute? {
        let stripped = stripPoliteness(text)
        let lower = stripped.lowercased()
        let prefixes = ["打开应用", "打开", "启动", "切换到", "切到", "回到", "open app ", "open ", "launch ", "switch to "]
        var target: String?
        for prefix in prefixes {
            if prefix.hasSuffix(" ") || prefix.allSatisfy({ $0.isASCII }) {
                guard lower.hasPrefix(prefix) else { continue }
                target = String(stripped.dropFirst(prefix.count))
            } else {
                guard stripped.hasPrefix(prefix) else { continue }
                target = String(stripped.dropFirst(prefix.count))
            }
            break
        }
        guard var name = target?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        name = trimSurroundingQuotes(name)
        for suffix in ["应用", " app", " App"] where name.hasSuffix(suffix) && name.count > suffix.count {
            name = String(name.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
        }
        guard !name.isEmpty, name.count <= 30 else { return nil }
        guard !name.contains("/"), !name.contains("\\"), !name.contains(":"), !name.contains("\0") else { return nil }
        // 「打开文件/文件夹/窗口/页面/弹窗」等需要界面操作，交给模型。
        let uiWords = [
            "文件", "文件夹", "窗口", "页面", "网页", "网站", "弹窗", "对话框", "菜单", "链接", "标签",
            "网址", "搜索", "查找", "下载", "登录", "注册", "它是", "它", "什么", "吗",
        ]
        guard !uiWords.contains(where: { name.contains($0) }) else { return nil }
        guard !name.contains(".") || name.hasPrefix("com.") else { return nil }
        return LocalRoute(
            kind: .open,
            plan: ProposedPlan(
                version: 1,
                note: "本地快速路径：打开应用「\(name)」",
                risk: .l0,
                actions: [.openApp(name: name)],
                summary: nil
            ),
            completionSummary: "已打开应用「\(name)」。"
        )
    }

    // MARK: - Scroll

    private static func routeScroll(_ text: String) -> LocalRoute? {
        let stripped = stripPoliteness(text)
        let lower = stripped.lowercased()
        let isScrollCommand: Bool
        if stripped.contains("滚动") || stripped.contains("往下翻") || stripped.contains("往上翻") ||
            stripped.contains("往下滑") || stripped.contains("往上滑") ||
            lower.hasPrefix("scroll") || lower.hasPrefix("page up") || lower.hasPrefix("page down") {
            isScrollCommand = true
        } else {
            isScrollCommand = false
        }
        guard isScrollCommand else { return nil }
        let up = stripped.contains("向上") || stripped.contains("往上") || stripped.contains("上滚") ||
            lower.contains("scroll up") || lower.contains("page up")
        let down = stripped.contains("向下") || stripped.contains("往下") || stripped.contains("下滚") ||
            stripped.contains("下翻") || stripped.contains("下滑") ||
            lower.contains("scroll down") || lower.contains("page down")
        guard up != down else { return nil }
        let delta = up ? 5.0 : -5.0
        return LocalRoute(
            kind: .scroll,
            plan: ProposedPlan(
                version: 1,
                note: "本地快速路径：向\(up ? "上" : "下")滚动",
                risk: .l0,
                actions: [.scroll(x: 500, y: 500, dx: 0, dy: delta)],
                summary: nil
            ),
            completionSummary: "已向\(up ? "上" : "下")滚动。"
        )
    }

    // MARK: - Key

    private static let keyAliases: [String: String] = [
        "回车": "return", "回车键": "return", "enter": "return", "return": "return",
        "esc": "escape", "escape": "escape", "esc键": "escape",
        "tab": "tab", "tab键": "tab",
        "空格": "space", "空格键": "space", "space": "space",
        "删除": "delete", "删除键": "delete", "delete": "delete", "backspace": "delete",
    ]

    private static func routeKey(_ text: String) -> LocalRoute? {
        var stripped = stripPoliteness(text).lowercased()
        for prefix in ["按一下", "按下", "按", "press ", "hit "] where stripped.hasPrefix(prefix) {
            stripped = String(stripped.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        guard let combo = Self.keyAliases[stripped] else { return nil }
        return LocalRoute(
            kind: .key,
            plan: ProposedPlan(
                version: 1,
                note: "本地快速路径：按 \(KeyCombo.displayName(forRaw: combo))",
                risk: .l0,
                actions: [.key(combo: combo)],
                summary: nil
            ),
            completionSummary: "已按 \(KeyCombo.displayName(forRaw: combo))。"
        )
    }

    // MARK: - Type

    private static func routeType(_ text: String) -> LocalRoute? {
        let stripped = stripPoliteness(text)
        let lower = stripped.lowercased()
        var remainder: String?
        if let range = stripped.range(of: "输入") , stripped.hasPrefix("输入") {
            remainder = String(stripped[range.upperBound...])
        } else if stripped.hasPrefix("键入") {
            remainder = String(stripped.dropFirst("键入".count))
        } else if lower.hasPrefix("type ") {
            remainder = String(stripped.dropFirst("type ".count))
        }
        guard var content = remainder?.trimmingCharacters(in: .whitespacesAndNewlines), !content.isEmpty else { return nil }
        for prefix in ["文本", "文字", "内容"] where content.hasPrefix(prefix) && content.count > prefix.count {
            // 「输入文本 hello」这类说法保留后面的内容。
            let candidate = String(content.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if !candidate.isEmpty { content = candidate }
            break
        }
        content = trimSurroundingQuotes(content)
        guard !content.isEmpty, content.count <= 200 else { return nil }
        guard !content.contains("\n"), !content.contains("\r"), !content.contains("\0") else { return nil }
        // 含敏感/危险语义的文本交给模型与策略层，不在快速路径里直接输入。
        guard PolicyEngine.classifyTask(content) == .l0 else { return nil }
        // 看起来像指令模板/多步描述（含标点分句）的文本交给模型。
        let sentencePunctuation = CharacterSet(charactersIn: "。,；;？?！!")
        if content.unicodeScalars.contains(where: { sentencePunctuation.contains($0) }) { return nil }
        return LocalRoute(
            kind: .type,
            plan: ProposedPlan(
                version: 1,
                note: "本地快速路径：输入 \(content.count) 字文本",
                risk: .l0,
                actions: [.type(text: content)],
                summary: nil
            ),
            completionSummary: "已输入 \(content.count) 字文本。"
        )
    }

    // MARK: - Text helpers

    private static func trimTrailingPunctuation(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let trailing = CharacterSet(charactersIn: "。！？!?，,；;～~ ")
        while let last = value.last, String(last).rangeOfCharacter(from: trailing) != nil {
            value.removeLast()
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func trimSurroundingQuotes(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairs: [(Character, Character)] = [
            ("「", "」"), ("『", "』"), ("“", "”"), ("‘", "’"), ("\"", "\""), ("'", "'"),
        ]
        var changed = true
        while changed, value.count >= 2 {
            changed = false
            for (open, close) in pairs where value.first == open && value.last == close {
                value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }
        return value
    }

    private static func stripPoliteness(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let chinese = ["请你帮我", "请帮我", "能不能帮我", "可以帮我", "你能帮我", "请你", "麻烦你", "麻烦", "帮我", "帮忙", "请", "你能", "能不能", "可以"]
        let english = ["can you ", "could you ", "would you ", "will you ", "please "]
        var changed = true
        while changed {
            changed = false
            for prefix in chinese where value.hasPrefix(prefix) {
                let next = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if !next.isEmpty {
                    value = next
                    changed = true
                    break
                }
            }
            guard !changed else { continue }
            let lower = value.lowercased()
            for prefix in english where lower.hasPrefix(prefix) {
                let next = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if !next.isEmpty {
                    value = next
                    changed = true
                    break
                }
            }
        }
        // 中文请求常带「，」或「：」引出目标，例如「帮我点击一下：下载」。
        for separator in ["：", ":"] {
            if let range = value.range(of: separator) {
                let head = String(value[..<range.lowerBound])
                let tail = String(value[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !tail.isEmpty, head.contains("点击") || head.contains("打开") || head.contains("输入") {
                    value = stripPoliteness(head) + tail
                }
            }
        }
        return value
    }

    private static func containsMultiStepMarker(_ text: String) -> Bool {
        let markers = ["然后", "接着", "并且", "再把", "再点击", "再打开", "先打开", "先点击", "再输入", "再按", " after that", " then ", " and then "]
        let lower = text.lowercased()
        return markers.contains { lower.contains($0) }
    }

    private static func normalizeLabel(_ label: String) -> String {
        let collapsed = label
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
        return collapsed.trimmingCharacters(in: CharacterSet(charactersIn: "「」『』“”‘’\"'"))
    }
}
