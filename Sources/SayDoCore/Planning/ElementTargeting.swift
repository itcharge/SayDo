import Foundation

/// 元素引用解析结果：把模型输出的 `tap_element`（`#N`）解析成坐标点击，并记录每个动作对应的元素。
public enum ElementResolutionOutcome: Sendable, Equatable {
    case resolved(plan: ProposedPlan, referencedElements: [Int: AXElementSummary])
    /// 引用了不存在的元素编号；调用方应把原因反馈给模型重新规划，而不是执行。
    case rejected(reason: String)
}

/// 元素定位与目标复核的共享纯函数：策略风险地板、`#N` 元素解析、确认后目标复核都走这里。
public enum ElementTargeting {
    /// 坐标点击与元素清单条目关联的最大归一化距离（约 28/1000）。
    public static let nearestRadius: Double = 28
    /// 确认后复核时允许的目标位置漂移（归一化坐标 0..1000）。
    public static let verificationTolerance: Double = 20

    /// 坐标附近最近的可交互元素（归一化坐标）。
    public static func nearestElement(
        x: Double,
        y: Double,
        in elements: [AXElementSummary],
        maxDistance: Double = ElementTargeting.nearestRadius
    ) -> AXElementSummary? {
        guard x.isFinite, y.isFinite else { return nil }
        var best: (element: AXElementSummary, distance: Double)?
        for element in elements {
            let dx = Double(element.normalizedX) - x
            let dy = Double(element.normalizedY) - y
            let distance = (dx * dx + dy * dy).squareRoot()
            guard distance <= maxDistance else { continue }
            if best == nil || distance < best!.distance {
                best = (element, distance)
            }
        }
        return best?.element
    }

    /// 把计划里的 `tap_element(id: ...)` 解析成该元素精确坐标的 `.tap`。
    /// 元素编号从 1 开始，对应交给模型的清单序号；越界或为 0 时拒绝整份计划。
    public static func resolve(plan: ProposedPlan, windowElements: [AXElementSummary]) -> ElementResolutionOutcome {
        var actions: [PlannedAction] = []
        var referenced: [Int: AXElementSummary] = [:]
        for (index, action) in plan.actions.enumerated() {
            guard case .tapElement(let id, let button, let count) = action else {
                actions.append(action)
                continue
            }
            guard id >= 1, id <= windowElements.count else {
                return .rejected(
                    reason: "第 \(index + 1) 个动作引用了不存在的元素 #\(id)（当前元素清单共 \(windowElements.count) 项）"
                )
            }
            let element = windowElements[id - 1]
            referenced[index] = element
            actions.append(
                .tap(
                    x: Double(element.normalizedX),
                    y: Double(element.normalizedY),
                    button: button,
                    count: count
                )
            )
        }
        guard !referenced.isEmpty else {
            return .resolved(plan: plan, referencedElements: [:])
        }
        let resolved = ProposedPlan(
            version: plan.version,
            note: plan.note,
            risk: plan.risk,
            actions: actions,
            summary: plan.summary
        )
        return .resolved(plan: resolved, referencedElements: referenced)
    }

    /// 确认通过后、执行前复核：目标控件在全新元素清单里必须仍以相同角色/文字/对话框上下文出现在原位附近。
    ///
    /// - 先看 `referencedElements`（`#N` 元素引用直接绑定的元素）；
    /// - 否则按坐标找规划时的最近元素作为目标锚点；
    /// - 没有锚点（纯截图估坐标）或复核清单为空时不做判定（`currentElements` 为空表示无法确认，返回失败原因由调用方决定重试）。
    /// 返回 nil 表示通过；否则返回面向上层反馈的中文原因。
    public static func verificationFailure(
        plan: ProposedPlan,
        referencedElements: [Int: AXElementSummary],
        plannedElements: [AXElementSummary],
        currentElements: [AXElementSummary],
        actionIndexes: Set<Int>? = nil
    ) -> String? {
        guard !currentElements.isEmpty else {
            return "当前窗口的控件清单为空（窗口可能已关闭、切换或被遮挡）"
        }
        for (index, action) in plan.actions.enumerated() {
            if let actionIndexes, !actionIndexes.contains(index) { continue }
            let expected: AXElementSummary?
            switch action {
            case .tap(let x, let y, _, _):
                expected = referencedElements[index] ?? nearestElement(x: x, y: y, in: plannedElements)
            case .tapElement:
                expected = referencedElements[index]
            case .type, .key, .scroll, .openApp, .menu, .wait, .needUser, .done:
                expected = nil
            }
            guard let expected else { continue }
            let stillThere = currentElements.contains { candidate in
                candidate.role == expected.role &&
                candidate.label == expected.label &&
                candidate.dialogTitle == expected.dialogTitle &&
                hypot(
                    Double(candidate.normalizedX - expected.normalizedX),
                    Double(candidate.normalizedY - expected.normalizedY)
                ) <= verificationTolerance
            }
            if !stillThere {
                return "第 \(index + 1) 个动作的目标控件 [\(expected.role)]「\(expected.label)」在等待确认期间已移动、消失或所在对话框已变化"
            }
        }
        return nil
    }
}
