import Foundation

public enum KeyComboError: Error, Equatable, LocalizedError, Sendable {
    case empty
    case emptyComponent
    case missingKey
    case multipleKeys(String)
    case unsupportedKey(String)

    public var errorDescription: String? {
        switch self {
        case .empty:
            return "按键组合为空"
        case .emptyComponent:
            return "按键组合包含空片段"
        case .missingKey:
            return "按键组合缺少主键"
        case .multipleKeys(let key):
            return "按键组合包含多个主键：\(key)"
        case .unsupportedKey(let value):
            return "不支持的按键：\(value)"
        }
    }
}

/// 解析并规范化模型给出的按键组合。只有白名单内的键可以进入事件注入层。
public struct KeyCombo: Sendable, Equatable {
    public enum Modifier: String, CaseIterable, Sendable, Comparable {
        case command
        case control
        case option
        case shift

        public var token: String {
            switch self {
            case .command: return "cmd"
            case .control: return "ctrl"
            case .option: return "alt"
            case .shift: return "shift"
            }
        }

        public var displayName: String {
            switch self {
            case .command: return "Command"
            case .control: return "Control"
            case .option: return "Option"
            case .shift: return "Shift"
            }
        }

        /// 规范化输出顺序固定，保证同一组合无论顺序如何都得到相同字符串。
        public static func < (lhs: Modifier, rhs: Modifier) -> Bool {
            order(lhs) < order(rhs)
        }

        private static func order(_ modifier: Modifier) -> Int {
            switch modifier {
            case .command: return 0
            case .control: return 1
            case .option: return 2
            case .shift: return 3
            }
        }
    }

    public enum Key: Equatable, Sendable {
        case character(Character)
        case named(String)

        public var token: String {
            switch self {
            case .character(let character): return String(character)
            case .named(let name): return name
            }
        }
    }

    public let modifiers: Set<Modifier>
    public let key: Key

    private init(modifiers: Set<Modifier>, key: Key) {
        self.modifiers = modifiers
        self.key = key
    }

    private static let modifierAliases: [String: Modifier] = [
        "cmd": .command, "command": .command, "⌘": .command,
        "ctrl": .control, "control": .control, "⌃": .control,
        "alt": .option, "opt": .option, "option": .option, "⌥": .option,
        "shift": .shift, "⇧": .shift,
    ]

    private static let keyAliases: [String: String] = [
        "enter": "return",
        "esc": "escape",
        "backspace": "delete",
        "del": "delete",
        "forwarddelete": "forwarddelete",
        "space": "space",
        "tab": "tab",
        "return": "return",
        "escape": "escape",
        "delete": "delete",
        "up": "up",
        "down": "down",
        "left": "left",
        "right": "right",
        "home": "home",
        "end": "end",
        "pageup": "pageup",
        "pagedown": "pagedown",
    ]

    private static let plainCharacterSet = Set("abcdefghijklmnopqrstuvwxyz0123456789")

    /// 明确禁止的组合。键按规范化顺序排列，因此修饰键顺序不影响拦截。
    private static let blockedCombos: [String: String] = [
        "cmd+q": "退出当前应用",
        "cmd+ctrl+q": "锁定屏幕",
        "cmd+alt+escape": "强制退出应用",
        "cmd+shift+delete": "清空废纸篓",
        "ctrl+alt+delete": "系统级中断组合",
    ]

    public static func parse(_ raw: String) throws -> KeyCombo {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw KeyComboError.empty }

        let pieces = trimmed.lowercased().split(separator: "+", omittingEmptySubsequences: false)
        var modifiers = Set<Modifier>()
        var keys: [Key] = []

        for piece in pieces {
            let token = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { throw KeyComboError.emptyComponent }
            if let modifier = modifierAliases[token] {
                modifiers.insert(modifier)
                continue
            }
            if let named = keyAliases[token] {
                keys.append(.named(named))
                continue
            }
            if token.count == 1, let character = token.first, plainCharacterSet.contains(character) {
                keys.append(.character(character))
                continue
            }
            throw KeyComboError.unsupportedKey(token)
        }

        guard !keys.isEmpty else { throw KeyComboError.missingKey }
        guard keys.count == 1, let key = keys.first else {
            throw KeyComboError.multipleKeys(keys.map(\.token).joined(separator: "+"))
        }
        return KeyCombo(modifiers: modifiers, key: key)
    }

    public var canonical: String {
        var parts = modifiers.sorted().map(\.token)
        parts.append(key.token)
        return parts.joined(separator: "+")
    }

    public var display: String {
        var parts = modifiers.sorted().map(\.displayName)
        switch key {
        case .character(let character):
            parts.append(String(character).uppercased())
        case .named(let name):
            switch name {
            case "return": parts.append("Return")
            case "escape": parts.append("Esc")
            case "delete": parts.append("Delete")
            case "forwarddelete": parts.append("Forward Delete")
            case "space": parts.append("Space")
            case "tab": parts.append("Tab")
            case "up": parts.append("↑")
            case "down": parts.append("↓")
            case "left": parts.append("←")
            case "right": parts.append("→")
            case "pageup": parts.append("Page Up")
            case "pagedown": parts.append("Page Down")
            default: parts.append(name.capitalized)
            }
        }
        return parts.joined(separator: " + ")
    }

    /// Command 下允许的字母键：只覆盖文本编辑与常见文件/标签操作，避免触发截图、锁屏等第三方或系统全局快捷键。
    private static let commandCharacters: Set<Character> = ["a", "c", "v", "x", "z", "s", "n", "w", "o", "f", "l", "t", "r"]
    /// 无 Command 时允许的直接按键（可叠加 Shift），只用于导航/确认/删除。
    private static let plainNamedKeys: Set<String> = [
        "return", "escape", "tab", "space", "delete", "forwarddelete",
        "up", "down", "left", "right", "home", "end", "pageup", "pagedown",
    ]

    public var isBlocked: Bool {
        blockReason != nil
    }

    /// 除了明确禁止的危险组合外，只放行白名单内的编辑/导航快捷键：
    /// - 含 Option / Control 的组合一律拒绝：它们最容易和截图/录屏等第三方工具或系统快捷键冲突；
    /// - Command + Shift 只放行 Redo（cmd+shift+z），其余（如 cmd+shift+d、cmd+shift+3/4/5）拒绝；
    /// - Command 只放行常见编辑/文件/标签键，且仅允许方向键与 delete 作为命名键（cmd+space、cmd+tab 等拒绝）。
    public var blockReason: String? {
        if let reason = Self.blockedCombos[canonical] {
            return reason
        }
        if modifiers.contains(.option) {
            return "含 Option 的组合键可能触发截图工具等第三方全局快捷键"
        }
        if modifiers.contains(.control) {
            return "含 Control 的组合键可能触发系统级快捷键"
        }
        let hasCommand = modifiers.contains(.command)
        let hasShift = modifiers.contains(.shift)
        if !hasCommand {
            if case .named(let name) = key, Self.plainNamedKeys.contains(name) {
                return nil
            }
            return "只允许直接按导航/确认键，文本请用 type 动作"
        }
        switch key {
        case .character(let character):
            if hasShift {
                return character == "z" ? nil : "Command + Shift + 字母可能触发全局快捷键，请改为点击界面按钮或菜单"
            }
            return Self.commandCharacters.contains(character)
                ? nil
                : "Command + \(String(character).uppercased()) 不在安全快捷键白名单内"
        case .named(let name):
            if ["left", "right", "up", "down", "delete"].contains(name) {
                return nil
            }
            if ["space", "tab"].contains(name) {
                return "Command + \(name) 会触发系统级切换（聚焦搜索/切换应用等）"
            }
            return "Command + \(name) 不在安全快捷键白名单内"
        }
    }

    /// 给 UI 和日志使用的展示名：解析失败时只回显截断后的原文，不参与执行。
    public static func displayName(forRaw raw: String) -> String {
        if let combo = try? parse(raw) {
            return combo.display
        }
        let clipped = raw.prefix(24)
        return clipped.isEmpty ? "（空按键）" : String(clipped)
    }
}
