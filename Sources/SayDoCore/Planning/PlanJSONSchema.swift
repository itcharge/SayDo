import Foundation

/// 规划器输出的严格 JSON Schema（响应格式 `response_format: json_schema, strict: true`）。
///
/// 与 `PlanDecoder` 的解码规则保持一致：顶层字段固定、动作按 op 分支、每个对象
/// `additionalProperties: false` 且所有字段都在 `required` 中（严格模式要求）。
public enum PlanJSONSchema {
    public static let schemaName = "saydo_plan"

    public static func schema(maxActions: Int) -> [String: Any] {
        let clamped = max(1, min(12, maxActions))
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["version", "risk", "note", "actions", "summary"],
            "properties": [
                "version": ["type": "integer", "enum": [1]],
                "risk": ["type": "integer", "enum": [0, 1, 2, 3]],
                "note": ["type": "string"],
                "summary": ["type": ["string", "null"]],
                "actions": [
                    "type": "array",
                    "minItems": 1,
                    "maxItems": clamped,
                    "items": [
                        "anyOf": actionSchemas(),
                    ],
                ],
            ],
        ]
    }

    /// 供 `CompletionRequest.responseJSONSchema` 使用的紧凑 JSON 字符串。
    public static func jsonString(maxActions: Int) -> String {
        let object = schema(maxActions: maxActions)
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    private static func actionSchemas() -> [[String: Any]] {
        [
            object(
                op: "tap",
                properties: [
                    "x": number(),
                    "y": number(),
                    "button": ["type": "string", "enum": ["left", "right"]],
                    "count": ["type": "integer", "enum": [1, 2]],
                ]
            ),
            object(
                op: "tap_element",
                properties: [
                    "id": ["type": "integer", "minimum": 1, "maximum": 200],
                    "button": ["type": "string", "enum": ["left", "right"]],
                    "count": ["type": "integer", "enum": [1, 2]],
                ]
            ),
            object(
                op: "type",
                properties: [
                    "text": ["type": "string", "minLength": 1],
                ]
            ),
            object(
                op: "key",
                properties: [
                    "combo": ["type": "string", "minLength": 1],
                ]
            ),
            object(
                op: "scroll",
                properties: [
                    "x": number(),
                    "y": number(),
                    "dx": ["type": "number", "minimum": -50, "maximum": 50],
                    "dy": ["type": "number", "minimum": -50, "maximum": 50],
                ]
            ),
            object(
                op: "open",
                properties: [
                    "app": ["type": "string", "minLength": 1, "maxLength": 80],
                ]
            ),
            object(
                op: "menu",
                properties: [
                    "path": [
                        "type": "array",
                        "minItems": 2,
                        "maxItems": 4,
                        "items": ["type": "string", "minLength": 1, "maxLength": 80],
                    ],
                ]
            ),
            object(
                op: "wait",
                properties: [
                    "ms": ["type": "integer", "minimum": 50, "maximum": 3000],
                ]
            ),
            object(
                op: "need_user",
                properties: [
                    "reason": ["type": "string", "minLength": 1, "maxLength": 200],
                ]
            ),
            object(op: "done", properties: [:]),
        ]
    }

    private static func object(op: String, properties: [String: Any]) -> [String: Any] {
        var allProperties = properties
        allProperties["op"] = ["type": "string", "enum": [op]]
        let required = ["op"] + properties.keys.sorted()
        return [
            "type": "object",
            "additionalProperties": false,
            "required": required,
            "properties": allProperties,
        ]
    }

    private static func number() -> [String: Any] {
        ["type": "number", "minimum": 0, "maximum": 1000]
    }
}
