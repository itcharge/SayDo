import Foundation
@testable import SayDoCore

func testGeometry(
    displayID: UInt32 = 1,
    originX: Double = 0,
    originY: Double = 0,
    width: Double = 1470,
    height: Double = 956,
    pixelWidth: Int = 1440,
    pixelHeight: Int = 937
) -> DisplayGeometry {
    do {
        return try DisplayGeometry(
            displayID: displayID,
            originX: originX,
            originY: originY,
            width: width,
            height: height,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        )
    } catch {
        preconditionFailure("测试几何构造失败：\(error)")
    }
}

func testFrame(
    sequence: UInt64 = 1,
    imageData: Data = Data([0xFF, 0xD8, 0xFF, 0xD9]),
    geometry: DisplayGeometry? = nil
) -> FrameSnapshot {
    FrameSnapshot(
        sequence: sequence,
        capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
        imageData: imageData,
        geometry: geometry ?? testGeometry()
    )
}

func testReplayProfile(vision: Bool = true) -> ModelProfile {
    ModelProfile(
        id: "replay-test",
        title: "Replay Test",
        adapter: .replay,
        baseURL: ModelProfile.builtInURL("https://example.invalid"),
        modelID: "replay-model",
        keychainAccount: "replay-test",
        capabilities: ModelCapabilities(vision: vision, jsonObjectMode: true),
        imagePolicy: ImagePolicy(maxSide: 1280, jpegQuality: 0.7, detail: .low),
        reasoning: .off,
        thinkingParameter: .none,
        limits: ModelLimits(timeout: 5, maxOutputTokens: 512, maxRetries: 0, retryBaseDelay: 0, retryJitter: 0),
        dataBoundary: .local
    )
}

func testDeepSeekProfile(
    maxRetries: Int = 1,
    retryBaseDelay: TimeInterval = 0,
    retryJitter: TimeInterval = 0
) -> ModelProfile {
    var profile = ModelProfile.deepSeekFlash
    profile.limits.maxRetries = maxRetries
    profile.limits.retryBaseDelay = retryBaseDelay
    profile.limits.retryJitter = retryJitter
    return profile
}

enum TestFailure: Error, LocalizedError, Equatable, Sendable {
    case boom

    var errorDescription: String? { "测试执行失败" }
}

actor RecordingExecutor: ActionExecuting {
    private(set) var actions: [PlannedAction] = []
    private(set) var dryRunFlags: [Bool] = []
    private let failAtZeroBasedIndex: Int?
    private let failure: TestFailure
    private let noEffectAtZeroBasedIndex: Int?
    private let noEffectReason: String

    init(
        failAtZeroBasedIndex: Int? = nil,
        failure: TestFailure = .boom,
        noEffectAtZeroBasedIndex: Int? = nil,
        noEffectReason: String = "目标控件处于禁用状态"
    ) {
        self.failAtZeroBasedIndex = failAtZeroBasedIndex
        self.failure = failure
        self.noEffectAtZeroBasedIndex = noEffectAtZeroBasedIndex
        self.noEffectReason = noEffectReason
    }

    func execute(_ action: PlannedAction, using frame: FrameSnapshot, dryRun: Bool) async throws -> ActionOutcome {
        actions.append(action)
        dryRunFlags.append(dryRun)
        if let failAtZeroBasedIndex, actions.count - 1 == failAtZeroBasedIndex {
            throw failure
        }
        if let noEffectAtZeroBasedIndex, actions.count - 1 == noEffectAtZeroBasedIndex {
            return ActionOutcome(noEffectReason: noEffectReason, targetDescription: "[AXButton]「测试按钮」")
        }
        return ActionOutcome()
    }

    func recordedActions() -> [PlannedAction] { actions }
    func recordedDryRunFlags() -> [Bool] { dryRunFlags }
}

actor RecoveringExecutor: ActionExecuting {
    private var pendingFailures: [ActionExecutionError]
    private(set) var actions: [PlannedAction] = []

    init(failures: [ActionExecutionError] = []) {
        self.pendingFailures = failures
    }

    func execute(_ action: PlannedAction, using frame: FrameSnapshot, dryRun: Bool) async throws -> ActionOutcome {
        actions.append(action)
        if !pendingFailures.isEmpty {
            throw pendingFailures.removeFirst()
        }
        return ActionOutcome()
    }

    func recordedActions() -> [PlannedAction] { actions }
}

actor ScriptedApprover: PlanApproving {
    private var decisions: [ApprovalDecision]
    private(set) var requests: [ApprovalRequest] = []

    init(_ decisions: [ApprovalDecision] = []) {
        self.decisions = decisions
    }

    func requestApproval(_ request: ApprovalRequest) async -> ApprovalDecision {
        requests.append(request)
        guard !decisions.isEmpty else { return .deny }
        return decisions.removeFirst()
    }

    func requestedCount() -> Int { requests.count }
    func recordedRequests() -> [ApprovalRequest] { requests }
}

actor ScriptedFrameSource: FrameProviding {
    private let frames: [FrameSnapshot]
    private let failAtZeroBasedIndex: Int?
    private let failure: FrameCaptureError
    private(set) var captureCount = 0

    init(frames: [FrameSnapshot], failAtZeroBasedIndex: Int? = nil, failure: FrameCaptureError = .captureFailed("脚本化失败")) {
        self.frames = frames
        self.failAtZeroBasedIndex = failAtZeroBasedIndex
        self.failure = failure
    }

    func capture() async throws -> FrameSnapshot {
        let index = captureCount
        captureCount += 1
        if let failAtZeroBasedIndex, index == failAtZeroBasedIndex {
            throw failure
        }
        if frames.isEmpty {
            return testFrame(sequence: UInt64(index + 1))
        }
        return frames[min(index, frames.count - 1)]
    }

    func recordedCaptureCount() -> Int { captureCount }
}

actor EventCollector {
    private(set) var events: [RunEvent] = []

    func record(_ event: RunEvent) {
        events.append(event)
    }

    func recordedEvents() -> [RunEvent] { events }
}

actor MemoryTraceSink: TraceSink {
    private(set) var records: [TraceRecord] = []

    func append(_ record: TraceRecord) async {
        records.append(record)
    }

    func recordedRecords() -> [TraceRecord] { records }
}

enum StubStep: Sendable {
    case response(status: Int, body: String, headers: [String: String] = [:])
    case fail(URLError.Code)
    case cancel
}

final class StubHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [StubStep]
    private var recordedRequests: [URLRequest] = []

    init(steps: [StubStep]) {
        self.steps = steps
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPResponse) {
        let step: StubStep? = lock.withLock {
            recordedRequests.append(request)
            guard !steps.isEmpty else { return nil }
            return steps.removeFirst()
        }
        guard let step else {
            throw URLError(.badServerResponse)
        }
        switch step {
        case .response(let status, let body, let headers):
            return (Data(body.utf8), HTTPResponse(statusCode: status, headers: headers))
        case .fail(let code):
            throw URLError(code)
        case .cancel:
            throw CancellationError()
        }
    }

    func requests() -> [URLRequest] {
        lock.withLock { recordedRequests }
    }

    func requestCount() -> Int {
        lock.withLock { recordedRequests.count }
    }
}

final class InMemoryAPIKeyStore: APIKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]
    private var _saveCount = 0

    init(_ values: [String: String] = [:]) {
        self.values = values
    }

    func apiKey(for account: String) throws -> String? {
        lock.withLock { values[account] }
    }

    func saveAPIKey(_ key: String, for account: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw APIKeyStoreError.emptyKey }
        lock.withLock {
            values[account] = trimmed
            _saveCount += 1
        }
    }

    func deleteAPIKey(for account: String) throws {
        lock.withLock {
            _ = values.removeValue(forKey: account)
        }
    }

    func saveCount() -> Int {
        lock.withLock { _saveCount }
    }
}

func jsonObject(from data: Data?) throws -> [String: Any] {
    guard let data else { return [:] }
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return [:]
    }
    return object
}

struct VerifierCall: Sendable, Equatable {
    let instruction: String
    let summary: String
    let frame: FrameSnapshot
}

actor ScriptedCompletionVerifier: CompletionVerifying {
    private var checks: [CompletionCheck]
    private(set) var calls: [VerifierCall] = []

    init(_ checks: [CompletionCheck] = []) {
        self.checks = checks
    }

    func verify(instruction: String, summary: String, frame: FrameSnapshot) async -> CompletionCheck {
        calls.append(VerifierCall(instruction: instruction, summary: summary, frame: frame))
        guard !checks.isEmpty else { return .unavailable(reason: "未编排校验结果") }
        return checks.removeFirst()
    }

    func recordedCalls() -> [VerifierCall] { calls }
    func callCount() -> Int { calls.count }
}

/// 流式回放客户端：把脚本化 JSON 按固定字符数切片回调，验证流式解析与安全门预评估。
actor ChunkedReplayModelClient: ModelClient {
    private var queue: [String]
    private(set) var recorded: [CompletionRequest] = []
    private let chunkSize: Int

    init(scriptedJSON: [String], chunkSize: Int = 13) {
        self.queue = scriptedJSON
        self.chunkSize = max(1, chunkSize)
    }

    func complete(_ request: CompletionRequest) async throws -> CompletionReply {
        try await next(request)
    }

    func completeStreaming(
        _ request: CompletionRequest,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> CompletionReply {
        let reply = try await next(request)
        let characters = Array(reply.content)
        var offset = 0
        while offset < characters.count {
            try Task.checkCancellation()
            let end = min(offset + chunkSize, characters.count)
            await onDelta(String(characters[offset..<end]))
            offset = end
        }
        return reply
    }

    private func next(_ request: CompletionRequest) async throws -> CompletionReply {
        try Task.checkCancellation()
        recorded.append(request)
        guard !queue.isEmpty else {
            throw ModelClientError.invalidResponse("流式回放脚本已用完")
        }
        let content = queue.removeFirst()
        return CompletionReply(content: content, finishReason: "stop")
    }

    func recordedRequests() -> [CompletionRequest] { recorded }
    func remainingCount() -> Int { queue.count }
}

func validPlanJSON(actions: String, summary: String? = nil, note: String = "测试计划", risk: Int? = nil) -> String {
    let riskField = risk.map { "\"risk\":\($0)," } ?? ""
    if let summary {
        return "{\"version\":1,\(riskField)\"note\":\"\(note)\",\"actions\":[\(actions)],\"summary\":\"\(summary)\"}"
    }
    return "{\"version\":1,\(riskField)\"note\":\"\(note)\",\"actions\":[\(actions)]}"
}

/// 测试用窗口元素清单来源：返回固定清单，不读取真实 AX 树。
struct StaticWindowElementProvider: WindowElementProviding {
    let list: [AXElementSummary]

    func elements(using geometry: DisplayGeometry) async -> [AXElementSummary] {
        list
    }
}
