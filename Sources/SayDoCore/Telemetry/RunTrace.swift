import Foundation

public enum TraceKind: String, Codable, Sendable {
    case runStarted = "run_started"
    case phase
    case plan
    case approval
    case action
    case runFinished = "run_finished"
}

/// 只记录动作类型、耗时和结果类别；不包含截图、输入文本、OCR 全文、模型原文或任务指令。
public struct TraceRecord: Codable, Sendable, Equatable {
    public let runID: String
    public let at: Date
    public let kind: TraceKind
    public let step: Int?
    public let detail: String?
    public let durationMs: Double?

    public init(
        runID: String,
        at: Date = Date(),
        kind: TraceKind,
        step: Int? = nil,
        detail: String? = nil,
        durationMs: Double? = nil
    ) {
        self.runID = runID
        self.at = at
        self.kind = kind
        self.step = step
        self.detail = detail
        self.durationMs = durationMs
    }
}

public protocol TraceSink: Sendable {
    func append(_ record: TraceRecord) async
}

/// 以 JSONL 追加写入本地文件；写入失败不打断任务（指标不是关键路径）。
public actor JSONLTraceSink: TraceSink {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func append(_ record: TraceRecord) async {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var data = try encoder.encode(record)
            data.append(0x0A)

            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            // 指标落盘失败不应影响用户任务，也不向 UI 抛出敏感路径。
        }
    }
}

public actor NullTraceSink: TraceSink {
    public init() {}
    public func append(_ record: TraceRecord) async {}
}
