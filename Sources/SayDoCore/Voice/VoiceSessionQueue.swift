import Foundation

public enum VoiceSegmentStatus: String, Sendable, Equatable {
    case queued
    case running
    case awaitingApproval
    case completed
    case failed
    case cancelled
    /// 运行中到达的最新分句：已并入当前正在执行的任务指令一起执行，不再单独排队。
    case merged

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled, .merged: return true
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

    /// 口头语/口水词（「嗯」「啊」「哦」…）：单独成段或夹在句首句尾时对任务没有意义，
    /// 若把它当成新指令，会让正在执行的任务被无意义地“转向”重规划。
    private static let fillerCharacters: Set<Character> = [
        "嗯", "唔", "啊", "哦", "噢", "喔", "呃", "额", "诶", "哎", "唉", "呀", "哈", "嘿", "喂",
    ]

    /// 去掉句首/句尾的口头语和标点；整句都是口头语时返回空串。
    /// 例：「嗯，新建待办重命名为买牛奶。」→「新建待办重命名为买牛奶」；「嗯」→ 空。
    public static func stripFillers(_ text: String) -> String {
        let punctuation = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        func isNoise(_ character: Character) -> Bool {
            if fillerCharacters.contains(character) { return true }
            return character.unicodeScalars.allSatisfy { punctuation.contains($0) }
        }
        let characters = Array(text)
        var start = 0
        var end = characters.count
        while start < end, isNoise(characters[start]) { start += 1 }
        while end > start, isNoise(characters[end - 1]) { end -= 1 }
        return String(characters[start..<end])
    }

    /// 运行中用户说的「追问/元话语」（「你还在做吗」「你在干什么」「好了吗」…）：是对助理状态的询问，
    /// 不是任务内容，不应并入正在执行的任务指令，也不应把任务目标改掉。
    public static func isFollowUpQuestion(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let patterns = [
            "你在干什么", "你在做什么", "你在干嘛", "你在做啥", "在干什么", "在做什么", "在干嘛",
            "你还在", "还在做这个", "还在做吗", "还在弄", "还在忙",
            "好了吗", "好了没", "好了没有", "完成了吗", "完成没", "做完了吗", "做完了没", "弄完了吗",
            "怎么样了", "进展如何", "进度如何",
        ]
        return patterns.contains { trimmed.contains($0) }
    }

    /// 从最近一个已完成分句之后到 `id`（含）的指令文本：把尚未成功完成的片段拼成完整指令。
    ///
    /// 同一句话被切碎成「创建一个待办」「叫买牛奶」时，中间一段若被最新语音取代（或并入当前任务），
    /// 最新一段的指令应是「创建一个待办，叫买牛奶」，而不是孤立的「叫买牛奶」。
    /// 已并入前一个任务（`.merged`）的片段归属它前面的任务：前面任务已完成时，它的内容也已执行过，不再重复拼接。
    /// 追问/元话语（「你在干什么」）会被跳过，不混进任务指令。
    public func pendingInstruction(upTo id: UUID) -> String {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return "" }
        var start = 0
        if index > 0 {
            var i = index - 1
            while i >= 0 {
                let status = segments[i].status
                if status == .merged {
                    i -= 1
                    continue
                }
                if status == .completed {
                    var boundary = i + 1
                    while boundary < index, segments[boundary].status == .merged { boundary += 1 }
                    start = boundary
                    break
                }
                i -= 1
            }
        }
        let pieces = segments[start...index].map(\.text)
        let taskPieces = pieces.filter { !Self.isFollowUpQuestion($0) }
        guard !taskPieces.isEmpty else { return pieces.joined(separator: "，") }
        return taskPieces.joined(separator: "，")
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
            case .merged:
                outcome = "已并入当前任务一起执行"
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
        !segments.isEmpty && segments.allSatisfy { $0.status == .completed || $0.status == .merged }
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

    /// 新分句并入当前正在执行的任务（运行中转向）：它随当前任务一起执行，不再单独排队。
    public mutating func markMerged(_ id: UUID, detail: String? = nil) {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        segments[index].status = .merged
        segments[index].detail = detail ?? "已并入当前任务指令"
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
