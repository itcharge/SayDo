import Foundation

/// 单次规划请求的流式埋点：只记录耗时与字符数，不包含截图、模型原文或用户任务。
public struct PlanStreamMetrics: Sendable, Equatable {
    /// 从发起请求到流式回复结束（完整文本收齐）的耗时。
    public let requestMs: Double
    /// 从发起请求到收到第一段正文增量。
    public let firstDeltaMs: Double?
    /// 从发起请求到第一个动作对象收全并解码成功。
    public let firstActionMs: Double?
    /// 从发起请求到最后一个动作对象收全并解码成功。
    public let lastActionMs: Double?
    /// 第一个动作解出后，模型还继续生成到回复结束的耗时（核心观测值）。
    public let firstActionToReplyEndMs: Double?
    /// 最后一个动作解出后，模型还继续生成到回复结束的耗时。
    public let lastActionToReplyEndMs: Double?
    /// 完整回复的字符数。
    public let replyChars: Int
    /// 第一个动作解出后，后续仍生成的字符数（近似衡量提前执行后的“剩余生成量”）。
    public let charsAfterFirstAction: Int?
    /// 收到的正文增量片段数。
    public let deltaCount: Int
    /// 流式解析提前解出的动作数。
    public let streamedActionCount: Int
    /// 本次是否走了流式请求（配置开启流式且传入动作回调）。
    public let streamingEnabled: Bool

    public init(
        requestMs: Double,
        firstDeltaMs: Double?,
        firstActionMs: Double?,
        lastActionMs: Double?,
        firstActionToReplyEndMs: Double?,
        lastActionToReplyEndMs: Double?,
        replyChars: Int,
        charsAfterFirstAction: Int?,
        deltaCount: Int,
        streamedActionCount: Int,
        streamingEnabled: Bool
    ) {
        self.requestMs = requestMs
        self.firstDeltaMs = firstDeltaMs
        self.firstActionMs = firstActionMs
        self.lastActionMs = lastActionMs
        self.firstActionToReplyEndMs = firstActionToReplyEndMs
        self.lastActionToReplyEndMs = lastActionToReplyEndMs
        self.replyChars = replyChars
        self.charsAfterFirstAction = charsAfterFirstAction
        self.deltaCount = deltaCount
        self.streamedActionCount = streamedActionCount
        self.streamingEnabled = streamingEnabled
    }

    /// 固定 key=value 形态，便于日志检索与脚本汇总。
    public var logFields: String {
        func ms(_ value: Double?) -> String {
            guard let value else { return "-" }
            return String(format: "%.1f", max(0, value))
        }
        let afterChars = charsAfterFirstAction.map(String.init) ?? "-"
        return "requestMs=\(ms(requestMs)) firstDeltaMs=\(ms(firstDeltaMs)) firstActionMs=\(ms(firstActionMs)) lastActionMs=\(ms(lastActionMs)) firstActionToReplyEndMs=\(ms(firstActionToReplyEndMs)) lastActionToReplyEndMs=\(ms(lastActionToReplyEndMs)) streamedActions=\(streamedActionCount) deltas=\(deltaCount) chars=\(replyChars) charsAfterFirstAction=\(afterChars) streamingEnabled=\(streamingEnabled ? 1 : 0)"
    }
}

/// 收集一次规划请求各阶段的时间点；所有方法由 Planner 的流式回调顺序调用。
actor PlanStreamMetricsCollector {
    private let startedAt: Double
    private var firstDeltaAt: Double?
    private var firstActionAt: Double?
    private var lastActionAt: Double?
    private var deltaCount = 0
    private var charsSoFar = 0
    private var charsAtFirstAction: Int?
    private var actionCount = 0

    init(startedAt: Double) {
        self.startedAt = startedAt
    }

    func recordDelta(at timestamp: Double, chars: Int) {
        if firstDeltaAt == nil {
            firstDeltaAt = timestamp
        }
        deltaCount += 1
        charsSoFar += max(0, chars)
    }

    func recordActions(_ events: [PlanActionEvent], at timestamp: Double) {
        guard !events.isEmpty else { return }
        if firstActionAt == nil {
            firstActionAt = timestamp
            charsAtFirstAction = charsSoFar
        }
        lastActionAt = timestamp
        actionCount += events.count
    }

    func finish(at endAt: Double, replyChars: Int, streamingEnabled: Bool) -> PlanStreamMetrics {
        func elapsedMs(_ timestamp: Double?) -> Double? {
            guard let timestamp else { return nil }
            return max(0, (timestamp - startedAt) * 1000)
        }
        let charsAfterFirst: Int?
        if let charsAtFirstAction {
            charsAfterFirst = max(0, replyChars - charsAtFirstAction)
        } else {
            charsAfterFirst = nil
        }
        return PlanStreamMetrics(
            requestMs: max(0, (endAt - startedAt) * 1000),
            firstDeltaMs: elapsedMs(firstDeltaAt),
            firstActionMs: elapsedMs(firstActionAt),
            lastActionMs: elapsedMs(lastActionAt),
            firstActionToReplyEndMs: firstActionAt.map { max(0, (endAt - $0) * 1000) },
            lastActionToReplyEndMs: lastActionAt.map { max(0, (endAt - $0) * 1000) },
            replyChars: replyChars,
            charsAfterFirstAction: charsAfterFirst,
            deltaCount: deltaCount,
            streamedActionCount: actionCount,
            streamingEnabled: streamingEnabled
        )
    }
}
