import Foundation

public enum VoiceSegmentStatus: String, Sendable, Equatable {
    case queued
    case running
    case awaitingApproval
    case completed
    case failed
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled: return true
        case .queued, .running, .awaitingApproval: return false
        }
    }
}

public struct VoiceSegment: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let text: String
    public var status: VoiceSegmentStatus
    public var detail: String?

    public init(id: UUID = UUID(), text: String, status: VoiceSegmentStatus = .queued, detail: String? = nil) {
        self.id = id
        self.text = text
        self.status = status
        self.detail = detail
    }
}

/// 一次语音任务的串行分句队列。
/// 危险操作等待确认时仍占用 activeID，因此后续分句不会越过确认闸门。
public struct VoiceSessionQueue: Sendable, Equatable {
    public private(set) var segments: [VoiceSegment] = []
    public private(set) var activeID: UUID?

    public init() {}

    public mutating func reset() {
        segments = []
        activeID = nil
    }

    /// 加入一个待执行分句；返回分句 ID。
    @discardableResult
    public mutating func enqueue(_ text: String) -> UUID {
        let segment = VoiceSegment(text: text)
        segments.append(segment)
        return segment.id
    }

    /// 截至指定分句（含）为止的累积指令文本。
    ///
    /// 同一次语音里的分句往往只是同一句话被停顿切开的片段（「打开微信」「找到」「摇钱树」），
    /// 逐段单独执行会丢失上下文；执行第 N 段时把前 N 段拼成完整指令交给模型，配合前序进度继续推进。
    public func cumulativeInstruction(upTo id: UUID) -> String {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return "" }
        return segments.prefix(index + 1).map(\.text).joined(separator: "，")
    }

    /// 截至指定分句之前的前序分句执行情况（含每段结果），供下一段的规划作为“已完成的前序结果”。
    public func priorContext(upTo id: UUID) -> String {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return "" }
        let previous = segments.prefix(index).suffix(8)
        let lines = previous.map { item -> String in
            let position = (segments.firstIndex(where: { $0.id == item.id }) ?? 0) + 1
            let detail = item.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let trimmedDetail = detail.count > 120 ? String(detail.prefix(120)) + "…" : detail
            let outcome: String
            switch item.status {
            case .completed:
                outcome = trimmedDetail.isEmpty ? "已完成" : "已完成（结果：\(trimmedDetail)）"
            case .failed:
                outcome = trimmedDetail.isEmpty ? "未完成" : "未完成（\(trimmedDetail)）"
            case .cancelled:
                outcome = "已取消"
            case .queued, .running, .awaitingApproval:
                outcome = "进行中"
            }
            return "第 \(position) 段「\(item.text)」\(outcome)"
        }
        return lines.joined(separator: "\n")
    }

    /// 只有当前没有运行中/待确认的分句时才返回下一段。
    public var nextQueued: VoiceSegment? {
        guard activeID == nil else { return nil }
        return segments.first { $0.status == .queued }
    }

    public var activeSegment: VoiceSegment? {
        guard let activeID else { return nil }
        return segments.first { $0.id == activeID }
    }

    public var awaitingApprovalID: UUID? {
        segments.first { $0.status == .awaitingApproval }?.id
    }

    public var pendingCount: Int {
        segments.filter { $0.status == .queued }.count
    }

    public var completedCount: Int {
        segments.filter { $0.status == .completed }.count
    }

    public var hasUnfinished: Bool {
        segments.contains { !$0.status.isTerminal }
    }

    public var allCompleted: Bool {
        !segments.isEmpty && segments.allSatisfy { $0.status == .completed }
    }

    public mutating func markRunning(_ id: UUID) {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        segments[index].status = .running
        activeID = id
    }

    public mutating func markAwaitingApproval(_ id: UUID) {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        segments[index].status = .awaitingApproval
        activeID = id
    }

    public mutating func markCompleted(_ id: UUID, detail: String? = nil) {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        segments[index].status = .completed
        segments[index].detail = detail
        if activeID == id { activeID = nil }
    }

    public mutating func markFailed(_ id: UUID, detail: String? = nil) {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        segments[index].status = .failed
        segments[index].detail = detail
        if activeID == id { activeID = nil }
    }

    public mutating func markCancelled(_ id: UUID, detail: String? = nil) {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        segments[index].status = .cancelled
        segments[index].detail = detail ?? "已取消"
        if activeID == id { activeID = nil }
    }

    /// 取消所有未完成分句（含运行中/待确认），已完成的保持原样。
    @discardableResult
    public mutating func cancelAllUnfinished(detail: String? = "已取消") -> Int {
        var count = 0
        for index in segments.indices where !segments[index].status.isTerminal {
            segments[index].status = .cancelled
            segments[index].detail = detail
            count += 1
        }
        activeID = nil
        return count
    }

    /// 只取消仍在排队的后续分句，不打扰当前运行中/待确认分句。
    @discardableResult
    public mutating func cancelQueued(detail: String? = "已取消") -> Int {
        var count = 0
        for index in segments.indices where segments[index].status == .queued {
            segments[index].status = .cancelled
            segments[index].detail = detail
            count += 1
        }
        return count
    }
}
