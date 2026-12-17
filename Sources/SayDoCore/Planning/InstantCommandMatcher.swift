import Foundation

/// 本地命令匹配器：把「打开 Safari」「按回车」「向下滚动」这类简单指令直接翻译成计划 JSON，
/// 不调用模型，省掉一次 1–3 秒的模型往返。
/// 只匹配完整、无歧义的短指令；带复合意图的长句一律交回模型。
public struct InstantCommandMatcher: Sendable {
    public init() {}

    /// 从模型请求的用户文本里提取任务指令（取「用户任务」之后第一个 `<<< ... >>>` 块）。
    public func instruction(fromUserText text: String) -> String? {
        guard let marker = text.range(of: "用户任务") else { return nil }
        let tail = text[marker.upperBound...]
        guard let start = tail.range(of: "<<<")?.upperBound,
              let end = tail.range(of: ">>>", range: start..<tail.endIndex)?.lowerBound else {
            return nil
        }
        let instruction = tail[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        return instruction.isEmpty ? nil : instruction
    }

    public func planJSON(forUserText userText: String) -> String? {
        guard let instruction = instruction(fromUserText: userText) else { return nil }
        return planJSON(forInstruction: instruction)
    }

    /// 匹配本地可执行命令；不匹配返回 nil。
    public func planJSON(forInstruction raw: String) -> String? {
        let instruction = Self.normalize(raw)
        guard !instruction.isEmpty, instruction.count <= 24 else { return nil }
        let lower = instruction.lowercased()

        // 复合意图（多步、带连词）不本地执行，交给模型拆解。
        if Self.containsAny(lower, ["然后", "并且", "并", "接着", "再", "，", ",", "；", ";", " and ", " then ", " with "]) {
            return nil
        }

        if let rest = Self.stripOpenPrefix(from: instruction, lower: lower) {
            guard let app = Self.validatedAppName(rest) else { return nil }
            return Self.openPlan(app: app)
        }
        if let (combo, display) = Self.keyCommand(for: lower) {
            return Self.keyPlan(combo: combo, display: display)
        }
        if let (dy, summary) = Self.scrollCommand(for: lower) {
            return Self.scrollPlan(dy: dy, summary: summary)
        }
        return nil
    }

    // MARK: - 解析

    private static let openPrefixes: [String] = ["打开", "启动", "切换到", "切到", "open ", "launch ", "switch to "]

    private static func normalize(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trailing = CharacterSet(charactersIn: "。．.!！?？")
        while let last = text.unicodeScalars.last, trailing.contains(last) {
            text.removeLast()
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripOpenPrefix(from instruction: String, lower: String) -> String? {
        for prefix in openPrefixes {
            if instruction.hasPrefix(prefix) {
                var rest = String(instruction.dropFirst(prefix.count))
                rest = stripAppSuffix(rest)
                return rest.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if lower.hasPrefix(prefix) {
                // 英文前缀：按小写匹配，但按同样字符数从原文截取，保留应用名大小写。
                var rest = String(instruction.dropFirst(prefix.count))
                rest = stripAppSuffix(rest)
                return rest.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private static func stripAppSuffix(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = result.lowercased()
        for suffix in [" application", " app", "应用"] {
            if lower.hasSuffix(suffix) {
                result = String(result.dropLast(suffix.count))
                break
            }
        }
        return result
    }

    private static let forbiddenAppNameParts = [
        "的", "了", "和", "与", "在", "到", "把", "给", "并", "然后", "搜索", "输入", "点击",
    ]

    /// 语音识别常见的同音词与旧系统应用名归一：识别结果先映射到系统里实际存在的应用名。
    private static let appAliases: [String: String] = [
        "计算机": "计算器",
        "计算器应用": "计算器",
        "系统偏好设置": "系统设置",
        "偏好设置": "系统设置",
        "文本编辑器": "文本编辑",
    ]

    private static func validatedAppName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...24).contains(name.count) else { return nil }
        if forbiddenAppNameParts.contains(where: { name.contains($0) }) { return nil }
        for scalar in name.unicodeScalars {
            if CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar) {
                continue
            }
            if scalar == " " || scalar == "-" || scalar == "_" || scalar == "." {
                continue
            }
            return nil
        }
        return appAliases[name] ?? name
    }

    private static let keyCommands: [String: (combo: String, display: String)] = [
        "回车": ("return", "回车"),
        "按回车": ("return", "回车"),
        "按下回车": ("return", "回车"),
        "按一下回车": ("return", "回车"),
        "return": ("return", "回车"),
        "enter": ("return", "回车"),
        "press enter": ("return", "回车"),
        "press return": ("return", "回车"),
        "esc": ("escape", "Esc"),
        "escape": ("escape", "Esc"),
        "按 esc": ("escape", "Esc"),
        "按esc": ("escape", "Esc"),
        "按 escape": ("escape", "Esc"),
        "tab": ("tab", "Tab"),
        "按 tab": ("tab", "Tab"),
        "按tab": ("tab", "Tab"),
        "空格": ("space", "空格"),
        "按空格": ("space", "空格"),
        "空格键": ("space", "空格"),
        "space": ("space", "空格"),
        "press space": ("space", "空格"),
        "delete": ("delete", "Delete"),
        "press delete": ("delete", "Delete"),
        "删除键": ("delete", "Delete"),
        "按删除": ("delete", "Delete"),
        "按删除键": ("delete", "Delete"),
    ]

    private static func keyCommand(for lower: String) -> (combo: String, display: String)? {
        keyCommands[lower]
    }

    private static let scrollPrefixes = ["请", "帮我", "把页面", "页面", "把", "please "]
    private static let scrollSuffixes = ["一下", "吧"]

    private static func scrollCommand(for lower: String) -> (dy: Int, summary: String)? {
        var text = lower
        var changed = true
        while changed {
            changed = false
            for prefix in scrollPrefixes where text.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                changed = true
            }
            for suffix in scrollSuffixes where text.hasSuffix(suffix) {
                text = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                changed = true
            }
        }
        switch text {
        case "向下滚", "往下滚", "向下滚动", "往下滚动", "向下翻", "往下翻", "scroll down":
            return (-3, "已向下滚动")
        case "向上滚", "往上滚", "向上滚动", "往上滚动", "向上翻", "往上翻", "scroll up":
            return (3, "已向上滚动")
        default:
            return nil
        }
    }

    private static func containsAny(_ text: String, _ needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }

    // MARK: - 计划 JSON

    private static func encodePlan(actions: [[String: Any]], summary: String, note: String) -> String? {
        let object: [String: Any] = [
            "version": 1,
            "risk": 0,
            "note": note,
            "actions": actions + [["op": "done"]],
            "summary": summary,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    private static func openPlan(app: String) -> String? {
        encodePlan(
            actions: [["op": "open", "app": app]],
            summary: "已打开「\(app)」",
            note: "本地命令：打开应用"
        )
    }

    private static func keyPlan(combo: String, display: String) -> String? {
        encodePlan(
            actions: [["op": "key", "combo": combo]],
            summary: "已按 \(display)",
            note: "本地命令：按键"
        )
    }

    private static func scrollPlan(dy: Int, summary: String) -> String? {
        encodePlan(
            actions: [["op": "scroll", "x": 500, "y": 500, "dx": 0, "dy": dy]],
            summary: summary,
            note: "本地命令：滚动"
        )
    }
}

/// 先本地后模型：第一轮如果命中本地命令就直接返回计划，否则原样转发给真正的模型客户端。
public actor LocalFirstModelClient: ModelClient {
    private let inner: any ModelClient
    private let matcher: InstantCommandMatcher
    private var usedLocalPlan = false

    public init(inner: any ModelClient, matcher: InstantCommandMatcher = InstantCommandMatcher()) {
        self.inner = inner
        self.matcher = matcher
    }

    public func complete(_ request: CompletionRequest) async throws -> CompletionReply {
        if !usedLocalPlan, let json = matcher.planJSON(forUserText: request.userText) {
            usedLocalPlan = true
            return CompletionReply(content: json, finishReason: "local")
        }
        return try await inner.complete(request)
    }

    public func didUseLocalPlan() -> Bool { usedLocalPlan }
}
