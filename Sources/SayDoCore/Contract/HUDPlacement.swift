import CoreGraphics

/// HUD 在固定显示器上的锚点策略。
public enum HUDPlacementAnchor: Sendable, Equatable {
    /// 指令输入：屏幕上沿居中。
    case topCenter
    /// 执行/结果：屏幕下沿居中，细长条不遮挡主内容。
    case bottomCenter
    /// 确认/标注：在四角中挑遮挡最少的位置。
    case reviewCorner
}

/// 纯几何的 HUD 定位计算，便于单测；不依赖 AppKit 或真实屏幕。
public enum HUDPlacement {
    public static let topInset: CGFloat = 16
    public static let bottomInset: CGFloat = 12
    public static let edgeMargin: CGFloat = 14
    public static let clampInset: CGFloat = 8

    public static func origin(
        anchor: HUDPlacementAnchor,
        in visibleFrame: CGRect,
        size: CGSize,
        actionTargets: [CGPoint] = [],
        appWindowRects: [CGRect] = []
    ) -> CGPoint {
        switch anchor {
        case .topCenter:
            return clamped(
                CGPoint(
                    x: visibleFrame.midX - size.width / 2,
                    y: visibleFrame.maxY - size.height - topInset
                ),
                in: visibleFrame,
                size: size
            )
        case .bottomCenter:
            return clamped(
                CGPoint(
                    x: visibleFrame.midX - size.width / 2,
                    y: visibleFrame.minY + bottomInset
                ),
                in: visibleFrame,
                size: size
            )
        case .reviewCorner:
            return reviewOrigin(
                in: visibleFrame,
                size: size,
                actionTargets: actionTargets,
                appWindowRects: appWindowRects
            )
        }
    }

    /// 四个角落按“与前台应用窗口重叠面积最小 → 与计划动作点距离最大”择优。
    /// 平局顺序：右上、右下、左上、左下。
    private static func reviewOrigin(
        in visibleFrame: CGRect,
        size: CGSize,
        actionTargets: [CGPoint],
        appWindowRects: [CGRect]
    ) -> CGPoint {
        let margin = edgeMargin
        guard size.width + margin * 2 <= visibleFrame.width,
              size.height + margin * 2 <= visibleFrame.height else {
            return clamped(
                CGPoint(
                    x: visibleFrame.midX - size.width / 2,
                    y: visibleFrame.midY - size.height / 2
                ),
                in: visibleFrame,
                size: size
            )
        }

        let candidates: [CGPoint] = [
            CGPoint(x: visibleFrame.maxX - size.width - margin, y: visibleFrame.maxY - size.height - margin),
            CGPoint(x: visibleFrame.maxX - size.width - margin, y: visibleFrame.minY + margin),
            CGPoint(x: visibleFrame.minX + margin, y: visibleFrame.maxY - size.height - margin),
            CGPoint(x: visibleFrame.minX + margin, y: visibleFrame.minY + margin),
        ]

        var bestOrigin = candidates[0]
        var bestOverlap = CGFloat.greatestFiniteMagnitude
        var bestClearance = -CGFloat.greatestFiniteMagnitude

        for candidate in candidates {
            let rect = CGRect(origin: candidate, size: size)
            let overlap = appWindowRects.reduce(CGFloat(0)) { total, windowRect in
                total + intersectionArea(rect, windowRect)
            }
            let clearance = actionTargets.isEmpty
                ? 0
                : actionTargets.map { distance(from: $0, to: rect) }.min() ?? 0

            let smallerOverlap = overlap < bestOverlap - 1
            let sameOverlap = abs(overlap - bestOverlap) <= 1
            if smallerOverlap || (sameOverlap && clearance > bestClearance) {
                bestOrigin = candidate
                bestOverlap = overlap
                bestClearance = clearance
            }
        }
        return bestOrigin
    }

    private static func clamped(_ origin: CGPoint, in visibleFrame: CGRect, size: CGSize) -> CGPoint {
        let minX = visibleFrame.minX + clampInset
        let maxX = max(minX, visibleFrame.maxX - size.width - clampInset)
        let minY = visibleFrame.minY + clampInset
        let maxY = max(minY, visibleFrame.maxY - size.height - clampInset)
        return CGPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }

    private static func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull, !intersection.isEmpty else { return 0 }
        return intersection.width * intersection.height
    }

    private static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(max(rect.minX - point.x, point.x - rect.maxX), 0)
        let dy = max(max(rect.minY - point.y, point.y - rect.maxY), 0)
        return hypot(dx, dy)
    }
}
