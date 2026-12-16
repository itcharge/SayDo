import Foundation

/// 流式解析时提前解出的单个动作；只用于并行安全门预评估，不会绕过完整计划校验直接执行。
public struct PlanActionEvent: Sendable, Equatable {
    public let index: Int
    public let action: PlannedAction

    public init(index: Int, action: PlannedAction) {
        self.index = index
        self.action = action
    }
}

/// 从流式模型输出中增量提取 `actions` 数组里已经完整的动作对象并解码。
/// 最终计划仍由 `PlanDecoder` 对完整回复严格校验后才生效；这里只是把安全门评估提前到生成过程中。
public actor PlanActionStreamParser {
    private let decoder: PlanDecoder
    private let maxActions: Int
    private var bytes: [UInt8] = []
    private var actionsStart: Int?
    private var scanPosition = 0
    private var emittedCount = 0
    private var stopped = false

    public init(maxActions: Int = 6) {
        let clamped = max(1, maxActions)
        self.maxActions = clamped
        self.decoder = PlanDecoder(maxActions: clamped)
    }

    /// 追加一段模型输出增量，返回本次新解出的完整动作（按顺序、下标从 0 开始）。
    public func append(_ delta: String) -> [PlanActionEvent] {
        guard !stopped, !delta.isEmpty else { return [] }
        bytes.append(contentsOf: delta.utf8)

        if actionsStart == nil {
            guard let start = Self.findActionsArrayStart(in: bytes) else { return [] }
            actionsStart = start
            scanPosition = start
        }
        guard let start = actionsStart else { return [] }

        var events: [PlanActionEvent] = []
        var position = max(scanPosition, start)
        while emittedCount < maxActions {
            let next = Self.nextNonSeparator(in: bytes, from: position)
            guard next < bytes.count else {
                position = next
                break
            }
            let marker = bytes[next]
            if marker == 0x5D { // ']'：actions 数组已结束
                position = next + 1
                stopped = true
                break
            }
            guard marker == 0x7B else { // '{'
                position = next
                break
            }
            guard let end = Self.matchingBrace(in: bytes, from: next) else {
                // 对象还没收全，等下一段增量。
                position = next
                break
            }
            let objectData = Data(bytes[next...end])
            do {
                guard let object = try JSONSerialization.jsonObject(with: objectData) as? [String: Any],
                      let op = object["op"] as? String else {
                    stopped = true
                    break
                }
                let action = try decoder.decodeAction(op: op, dictionary: object, index: emittedCount)
                events.append(PlanActionEvent(index: emittedCount, action: action))
                emittedCount += 1
                position = end + 1
            } catch {
                // 单个动作非法：停止提前发射，交给完整解码器统一报错，不会执行任何动作。
                stopped = true
                break
            }
        }
        scanPosition = position
        return events
    }

    // MARK: - JSON scanning

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func nextNonSeparator(in bytes: [UInt8], from position: Int) -> Int {
        var cursor = max(0, position)
        while cursor < bytes.count {
            let byte = bytes[cursor]
            if isWhitespace(byte) || byte == 0x2C { // ','
                cursor += 1
            } else {
                break
            }
        }
        return cursor
    }

    /// 找到顶层 `"actions"` 键后的 `[`，返回数组内容起始字节下标。
    private static func findActionsArrayStart(in bytes: [UInt8]) -> Int? {
        let key = Array("\"actions\"".utf8)
        guard bytes.count >= key.count + 2 else { return nil }
        var index = 0
        while index + key.count <= bytes.count {
            if bytes[index] == key[0], bytes[index..<(index + key.count)].elementsEqual(key) {
                var cursor = index + key.count
                while cursor < bytes.count, isWhitespace(bytes[cursor]) { cursor += 1 }
                guard cursor < bytes.count else { return nil }
                if bytes[cursor] == 0x3A { // ':'
                    cursor += 1
                    while cursor < bytes.count, isWhitespace(bytes[cursor]) { cursor += 1 }
                    guard cursor < bytes.count else { return nil }
                    if bytes[cursor] == 0x5B { return cursor + 1 } // '['
                }
                index = cursor + 1
                continue
            }
            index += 1
        }
        return nil
    }

    /// 从 `{` 开始找配对的 `}`（跳过字符串内的括号与转义）；对象尚未收全时返回 nil。
    private static func matchingBrace(in bytes: [UInt8], from start: Int) -> Int? {
        guard start < bytes.count, bytes[start] == 0x7B else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C { // '\'
                    escaped = true
                } else if byte == 0x22 { // '"'
                    inString = false
                }
            } else if byte == 0x22 {
                inString = true
            } else if byte == 0x7B || byte == 0x5B {
                depth += 1
            } else if byte == 0x7D || byte == 0x5D {
                depth -= 1
                if depth == 0 { return index }
            }
            index += 1
        }
        return nil
    }
}
