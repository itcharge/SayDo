import CoreFoundation
import Foundation

public enum PlanDecodingError: Error, Equatable, LocalizedError, Sendable {
    case emptyResponse
    case invalidJSON(String)
    case notObject
    case unsupportedVersion(Int)
    case missingField(String)
    case invalidField(String)
    case unknownOperation(String)
    case tooManyActions(Int)
    case emptyPlan
    case actionsAfterDone
    case missingSummary

    public var errorDescription: String? {
        switch self {
        case .emptyResponse:
            return "模型返回了空内容。"
        case .invalidJSON(let detail):
            return "模型输出不是合法 JSON：\(detail)"
        case .notObject:
            return "模型输出的顶层必须是 JSON 对象。"
        case .unsupportedVersion(let version):
            return "不支持的计划版本：\(version)"
        case .missingField(let field):
            return "计划缺少字段：\(field)"
        case .invalidField(let field):
            return "计划字段格式无效：\(field)"
        case .unknownOperation(let op):
            return "不支持的动作：\(op)"
        case .tooManyActions(let count):
            return "单次计划动作过多（\(count) 项）。"
        case .emptyPlan:
            return "计划里没有任何动作。"
        case .actionsAfterDone:
            return "done 必须是最后一个动作。"
        case .missingSummary:
            return "done 计划缺少完成总结。"
        }
    }
}

/// 把模型返回的原始文本解码成严格受限的动作计划；不执行任何动作。
public struct PlanDecoder: Sendable {
    public let maxActions: Int

    public init(maxActions: Int = 6) {
        self.maxActions = max(1, maxActions)
    }

    public func decode(_ rawText: String) throws -> ProposedPlan {
        let object = try Self.extractJSONObject(from: rawText)

        let version = try Self.optionalInteger(object["version"], field: "version") ?? 1
        guard version == 1 else { throw PlanDecodingError.unsupportedVersion(version) }

        let note: String
        if let rawNote = object["note"], !(rawNote is NSNull) {
            guard let value = rawNote as? String else {
                throw PlanDecodingError.invalidField("note")
            }
            note = value
        } else {
            note = ""
        }

        let riskRaw = try Self.optionalInteger(object["risk"], field: "risk") ?? 0
        guard let risk = RiskLevel(rawValue: riskRaw) else {
            throw PlanDecodingError.invalidField("risk")
        }

        guard let rawActionsValue = object["actions"], !(rawActionsValue is NSNull) else {
            throw PlanDecodingError.missingField("actions")
        }
        guard let rawActions = rawActionsValue as? [Any] else {
            throw PlanDecodingError.invalidField("actions")
        }
        guard !rawActions.isEmpty else { throw PlanDecodingError.emptyPlan }
        guard rawActions.count <= maxActions else {
            throw PlanDecodingError.tooManyActions(rawActions.count)
        }

        var actions: [PlannedAction] = []
        var sawDone = false
        for (index, item) in rawActions.enumerated() {
            guard let dictionary = item as? [String: Any] else {
                throw PlanDecodingError.invalidField("actions[\(index)]")
            }
            guard let rawOp = dictionary["op"], !(rawOp is NSNull) else {
                throw PlanDecodingError.missingField("actions[\(index)].op")
            }
            guard let op = rawOp as? String else {
                throw PlanDecodingError.invalidField("actions[\(index)].op")
            }

            if sawDone {
                throw PlanDecodingError.actionsAfterDone
            }
            let action = try decodeAction(op: op, dictionary: dictionary, index: index)
            if action == .done {
                guard index == rawActions.count - 1 else {
                    throw PlanDecodingError.actionsAfterDone
                }
                sawDone = true
            }
            actions.append(action)
        }

        let summary: String?
        if sawDone {
            guard let rawSummary = object["summary"], !(rawSummary is NSNull) else {
                throw PlanDecodingError.missingSummary
            }
            guard let value = rawSummary as? String else {
                throw PlanDecodingError.invalidField("summary")
            }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw PlanDecodingError.missingSummary }
            summary = trimmed
        } else if let rawSummary = object["summary"], !(rawSummary is NSNull) {
            guard let value = rawSummary as? String else {
                throw PlanDecodingError.invalidField("summary")
            }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            summary = trimmed.isEmpty ? nil : trimmed
        } else {
            summary = nil
        }

        return ProposedPlan(version: version, note: note, risk: risk, actions: actions, summary: summary)
    }

    /// 解码单个动作对象（供流式提前提取与完整计划解码共用，规则保持一致）。
    func decodeAction(
        op: String,
        dictionary: [String: Any],
        index: Int
    ) throws -> PlannedAction {
        let prefix = "actions[\(index)]"
        switch op {
        case "tap":
            let x = try Self.requiredNumber(dictionary["x"], field: "\(prefix).x")
            let y = try Self.requiredNumber(dictionary["y"], field: "\(prefix).y")
            let button: MouseButton
            if let rawButton = dictionary["button"], !(rawButton is NSNull) {
                guard let value = rawButton as? String, let parsed = MouseButton(rawValue: value) else {
                    throw PlanDecodingError.invalidField("\(prefix).button")
                }
                button = parsed
            } else {
                button = .left
            }
            let count = try Self.optionalInteger(dictionary["count"], field: "\(prefix).count") ?? 1
            guard count == 1 || count == 2 else {
                throw PlanDecodingError.invalidField("\(prefix).count")
            }
            return .tap(x: x, y: y, button: button, count: count)

        case "tap_element":
            guard let rawID = dictionary["id"], !(rawID is NSNull) else {
                throw PlanDecodingError.missingField("\(prefix).id")
            }
            let id = try Self.integer(rawID, field: "\(prefix).id")
            guard id >= 1, id <= 200 else {
                throw PlanDecodingError.invalidField("\(prefix).id")
            }
            let button: MouseButton
            if let rawButton = dictionary["button"], !(rawButton is NSNull) {
                guard let value = rawButton as? String, let parsed = MouseButton(rawValue: value) else {
                    throw PlanDecodingError.invalidField("\(prefix).button")
                }
                button = parsed
            } else {
                button = .left
            }
            let count = try Self.optionalInteger(dictionary["count"], field: "\(prefix).count") ?? 1
            guard count == 1 || count == 2 else {
                throw PlanDecodingError.invalidField("\(prefix).count")
            }
            return .tapElement(id: id, button: button, count: count)

        case "type":
            guard let rawText = dictionary["text"], !(rawText is NSNull) else {
                throw PlanDecodingError.missingField("\(prefix).text")
            }
            guard let text = rawText as? String else {
                throw PlanDecodingError.invalidField("\(prefix).text")
            }
            guard !text.isEmpty else {
                throw PlanDecodingError.invalidField("\(prefix).text")
            }
            return .type(text: text)

        case "key":
            guard let rawCombo = dictionary["combo"], !(rawCombo is NSNull) else {
                throw PlanDecodingError.missingField("\(prefix).combo")
            }
            guard let combo = rawCombo as? String, !combo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw PlanDecodingError.invalidField("\(prefix).combo")
            }
            return .key(combo: combo)

        case "scroll":
            let x = try Self.requiredNumber(dictionary["x"], field: "\(prefix).x")
            let y = try Self.requiredNumber(dictionary["y"], field: "\(prefix).y")
            let dx = try Self.requiredNumber(dictionary["dx"], field: "\(prefix).dx")
            let dy = try Self.requiredNumber(dictionary["dy"], field: "\(prefix).dy")
            return .scroll(x: x, y: y, dx: dx, dy: dy)

        case "open":
            guard let rawApp = dictionary["app"], !(rawApp is NSNull) else {
                throw PlanDecodingError.missingField("\(prefix).app")
            }
            guard let app = rawApp as? String else {
                throw PlanDecodingError.invalidField("\(prefix).app")
            }
            let trimmed = app.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 80,
                  !trimmed.contains("/"), !trimmed.contains("\\"),
                  !trimmed.contains("\0"), trimmed != ".", trimmed != ".." else {
                throw PlanDecodingError.invalidField("\(prefix).app")
            }
            return .openApp(name: trimmed)

        case "menu":
            guard let rawPath = dictionary["path"], !(rawPath is NSNull) else {
                throw PlanDecodingError.missingField("\(prefix).path")
            }
            guard let rawItems = rawPath as? [Any], (2...4).contains(rawItems.count) else {
                throw PlanDecodingError.invalidField("\(prefix).path")
            }
            var path: [String] = []
            for (itemIndex, rawItem) in rawItems.enumerated() {
                guard let component = rawItem as? String else {
                    throw PlanDecodingError.invalidField("\(prefix).path[\(itemIndex)]")
                }
                let trimmed = component.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed.count <= 80,
                      !trimmed.contains("\n"), !trimmed.contains("\r"), !trimmed.contains("\0"),
                      trimmed != ".", trimmed != ".." else {
                    throw PlanDecodingError.invalidField("\(prefix).path[\(itemIndex)]")
                }
                path.append(trimmed)
            }
            return .menu(path: path)

        case "wait":
            guard let rawMs = dictionary["ms"], !(rawMs is NSNull) else {
                throw PlanDecodingError.missingField("\(prefix).ms")
            }
            let ms = try Self.integer(rawMs, field: "\(prefix).ms")
            return .wait(ms: ms)

        case "need_user":
            guard let rawReason = dictionary["reason"], !(rawReason is NSNull) else {
                throw PlanDecodingError.missingField("\(prefix).reason")
            }
            guard let reason = rawReason as? String else {
                throw PlanDecodingError.invalidField("\(prefix).reason")
            }
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.count <= 200,
                  !trimmed.contains("\n"),
                  !trimmed.contains("\r"),
                  !trimmed.contains("\0") else {
                throw PlanDecodingError.invalidField("\(prefix).reason")
            }
            return .needUser(reason: trimmed)

        case "done":
            return .done

        default:
            throw PlanDecodingError.unknownOperation(String(op.prefix(32)))
        }
    }

    // MARK: - JSON extraction

    private static func extractJSONObject(from rawText: String) throws -> [String: Any] {
        var text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw PlanDecodingError.emptyResponse }

        if text.hasPrefix("```") {
            var lines = text.components(separatedBy: .newlines)
            if !lines.isEmpty {
                lines.removeFirst()
            }
            if let last = lines.last, last.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                lines.removeLast()
            }
            text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let data = text.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            guard let object = parsed as? [String: Any] else {
                throw PlanDecodingError.notObject
            }
            return object
        }

        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else {
            throw PlanDecodingError.invalidJSON("找不到 JSON 对象")
        }
        let candidate = String(text[start...end])
        guard let data = candidate.data(using: .utf8) else {
            throw PlanDecodingError.invalidJSON("文本编码失败")
        }
        do {
            let parsed = try JSONSerialization.jsonObject(with: data)
            guard let object = parsed as? [String: Any] else {
                throw PlanDecodingError.notObject
            }
            return object
        } catch let error as PlanDecodingError {
            throw error
        } catch {
            throw PlanDecodingError.invalidJSON(String(describing: error).prefix(80).description)
        }
    }

    // MARK: - Strict field helpers

    private static func isBooleanNumber(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func requiredNumber(_ value: Any?, field: String) throws -> Double {
        guard let value, !(value is NSNull) else {
            throw PlanDecodingError.missingField(field)
        }
        return try number(value, field: field)
    }

    private static func number(_ value: Any, field: String) throws -> Double {
        guard let number = value as? NSNumber, !isBooleanNumber(number) else {
            throw PlanDecodingError.invalidField(field)
        }
        let result = number.doubleValue
        guard result.isFinite else {
            throw PlanDecodingError.invalidField(field)
        }
        return result
    }

    private static func optionalInteger(_ value: Any?, field: String) throws -> Int? {
        guard let value, !(value is NSNull) else { return nil }
        return try integer(value, field: field)
    }

    private static func integer(_ value: Any, field: String) throws -> Int {
        let doubleValue = try number(value, field: field)
        let rounded = doubleValue.rounded()
        guard abs(doubleValue - rounded) < 0.000_001,
              rounded >= Double(Int.min),
              rounded <= Double(Int.max) else {
            throw PlanDecodingError.invalidField(field)
        }
        return Int(rounded)
    }
}
