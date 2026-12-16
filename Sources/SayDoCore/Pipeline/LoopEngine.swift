import Foundation

public struct RunOptions: Sendable, Equatable {
    public let mode: RunMode
    public let maxSteps: Int
    public let dryRun: Bool
    /// 模型请求用户手动处理（登录/验证）后，等待画面变化的最长时间。
    public let needUserWaitMs: Int
    /// 等待用户处理期间两次截图检查的间隔。
    public let needUserPollMs: Int
    /// 动作执行后等待画面变化的最长时间；超时后按画面未变化继续。0 表示不额外等待。
    public let settleTimeoutMs: Int
    /// 动作后轮询画面变化的间隔。
    public let settlePollMs: Int
    /// 本地快速路径：简单明确的单动作命令（点击某控件/打开应用/滚动/按键/输入）不调用模型，直接由本地规则生成计划。
    /// 仍然完整经过原生策略与用户确认；不确定或有歧义时回退模型。
    public let localFastPath: Bool

    public init(
        mode: RunMode = .auto,
        maxSteps: Int = 40,
        dryRun: Bool = false,
        needUserWaitMs: Int = 60_000,
        needUserPollMs: Int = 1_000,
        settleTimeoutMs: Int = 800,
        settlePollMs: Int = 100,
        localFastPath: Bool = true
    ) {
        self.mode = mode
        self.maxSteps = max(1, min(60, maxSteps))
        self.dryRun = dryRun
        self.needUserWaitMs = max(0, min(300_000, needUserWaitMs))
        self.needUserPollMs = max(1, needUserPollMs)
        self.settleTimeoutMs = max(0, min(3_000, settleTimeoutMs))
        self.settlePollMs = max(10, min(1_000, settlePollMs))
        self.localFastPath = localFastPath
    }
}

public struct PlanPresentation: Sendable, Equatable {
    public let step: Int
    public let plan: ProposedPlan
    public let review: PolicyReview
    /// 本次需要用户确认的动作下标（对应 `review.actions` 的 `index`）；`nil` 表示整份计划一起确认。
    public let approvalIndexes: [Int]?

    public init(step: Int, plan: ProposedPlan, review: PolicyReview, approvalIndexes: [Int]? = nil) {
        self.step = step
        self.plan = plan
        self.review = review
        self.approvalIndexes = approvalIndexes
    }

    public var executableSummaries: [String] {
        review.actions
            .filter { $0.action != .done && !$0.action.isNeedUser }
            .map { $0.action.displaySummary }
    }

    /// 本次真正要用户确认的动作；整份计划确认时即全部可执行动作。
    public var approvalActions: [ReviewedAction] {
        let executable = review.actions.filter { $0.action != .done && !$0.action.isNeedUser }
        guard let approvalIndexes else { return executable }
        return executable.filter { approvalIndexes.contains($0.index) }
    }

    /// 是否只确认计划中的一部分动作（命令级确认，其余普通动作直接执行）。
    public var isScopedApproval: Bool {
        guard let approvalIndexes else { return false }
        let executableCount = review.actions.filter { $0.action != .done && !$0.action.isNeedUser }.count
        return approvalIndexes.count < executableCount
    }

    public var approvalSummaries: [String] {
        approvalActions.map { $0.action.displaySummary }
    }
}

public enum RunPhase: Sendable, Equatable {
    case capturing(step: Int)
    case planning(step: Int)
    case awaitingApproval(step: Int)
    case executing(step: Int, index: Int, total: Int)
    case observingResult(step: Int)
    /// 模型判断必须由人处理（登录/扫码/验证码等），正在等用户处理完（画面变化）后自动继续。
    case waitingForUser(step: Int, reason: String)
}

public enum RunEvent: Sendable, Equatable {
    case phase(RunPhase)
    case plan(PlanPresentation)
    case actionFinished(step: Int, index: Int, action: PlannedAction)
    case finished(RunOutcome)
}

public struct ApprovalRequest: Sendable, Equatable {
    public let runID: String
    public let step: Int
    public let presentation: PlanPresentation

    public init(runID: String, step: Int, presentation: PlanPresentation) {
        self.runID = runID
        self.step = step
        self.presentation = presentation
    }
}

public enum ApprovalDecision: Sendable, Equatable {
    case allowOnce
    case deny
}

public protocol PlanApproving: Sendable {
    func requestApproval(_ request: ApprovalRequest) async -> ApprovalDecision
}

/// 运行状态机：一次观察 → 一次计划 → 原生策略 → （确认）→ 串行执行 → 再观察。
/// 所有状态迁移在 actor 内串行化；取消通过 epoch 立即生效，不依赖异步通知是否及时。
public actor LoopEngine {
    private let frameSource: any FrameProviding
    private let executor: any ActionExecuting
    private let policy: PolicyEngine
    private let trace: any TraceSink
    private let elementProvider: (any WindowElementProviding)?
    private let completionVerifier: (any CompletionVerifying)?
    private let textRecognizer: (any FrameTextRecognizing)?
    private var epoch: UInt64 = 0

    public init(
        frameSource: any FrameProviding,
        executor: any ActionExecuting,
        policy: PolicyEngine = PolicyEngine(),
        trace: any TraceSink = NullTraceSink(),
        elementProvider: (any WindowElementProviding)? = nil,
        completionVerifier: (any CompletionVerifying)? = nil,
        textRecognizer: (any FrameTextRecognizing)? = nil
    ) {
        self.frameSource = frameSource
        self.executor = executor
        self.policy = policy
        self.trace = trace
        self.elementProvider = elementProvider
        self.completionVerifier = completionVerifier
        self.textRecognizer = textRecognizer
    }

    /// 让当前运行失效；下一次事件派发前会看到 epoch 变化并停止。
    public func cancelCurrentRun() {
        epoch &+= 1
    }

    public func run(
        runID: String,
        instruction: String,
        profile: ModelProfile,
        planner: Planner,
        options: RunOptions,
        approver: any PlanApproving,
        priorContext: String = "",
        onEvent: @escaping @Sendable (RunEvent) async -> Void
    ) async -> RunOutcome {
        epoch &+= 1
        let runEpoch = epoch
        let startedAt = Self.uptime()

        let trimmedInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInstruction.isEmpty else {
            DiagnosticLog.warn("run", "拒绝空指令 run=\(runID.prefix(8))")
            return await finish(
                runID: runID,
                status: .failed(message: SayDoError.emptyInstruction.localizedDescription),
                profile: profile,
                startedAt: startedAt,
                steps: 0,
                planCount: 0,
                executedCount: 0,
                onEvent: onEvent
            )
        }

        await trace.append(TraceRecord(
            runID: runID,
            kind: .runStarted,
            detail: "mode=\(options.mode.rawValue) model=\(profile.modelID) adapter=\(profile.adapter.rawValue) maxSteps=\(options.maxSteps) dryRun=\(options.dryRun)"
        ))
        DiagnosticLog.info(
            "run",
            "start run=\(runID.prefix(8)) mode=\(options.mode.rawValue) model=\(profile.modelID) adapter=\(profile.adapter.rawValue) maxSteps=\(options.maxSteps) dryRun=\(options.dryRun) instructionChars=\(trimmedInstruction.count)"
        )

        var steps = 0
        var planCount = 0
        var executedCount = 0
        var history: [StepHistory] = []
        /// 防重复/防原地打转：记录上一步执行前所用画面的指纹与计划签名，以及连续“画面未变化”的步数。
        var lastExecutedFrameDigest: String?
        var lastExecutedPlanSignature: String?
        var unchangedStreak = 0
        var samePlanStreak = 0
        let maxUnchangedSteps = 2
        let maxSamePlanStreak = 2
        var needUserResumes = 0
        let maxNeedUserResumes = 2
        var consecutiveFailureSteps = 0
        let maxConsecutiveFailureSteps = 3
        /// 动作后等待期间若画面已变化，把变化帧留给下一轮直接使用，避免重复采屏。
        var prefetchedFrame: FrameSnapshot?
        /// 最后一次会改变界面的动作执行后，画面是否出现了可见变化：true 变化 / false 超时未变化 / nil 未知（不支持等待或尚未动作）。
        var lastActionScreenChange: Bool?
        var completionRetryCount = 0
        let maxCompletionRetries = 2
        var unchangedDoneRejections = 0
        let maxUnchangedDoneRejections = 2
        /// 已因重复计划给过一次反馈的签名；同一签名再次重复就直接停止。
        var repeatFeedbackSignature: String?
        /// 本地快速路径只在任务开头尝试一次：命中即代表用户指令就是这一步；未命中或失败后交给模型。
        var localFastPathAvailable = options.localFastPath

        runLoop: while steps < options.maxSteps {
            guard isActive(runEpoch) else {
                return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
            }

            let step = steps + 1
            steps = step

            // 1. 观察
            await onEvent(.phase(.capturing(step: step)))
            let captureStarted = Self.uptime()
            let frame: FrameSnapshot
            if let prefetched = prefetchedFrame {
                prefetchedFrame = nil
                frame = prefetched
                DiagnosticLog.debug("capture", "step=\(step) 复用动作后变化帧 seq=\(prefetched.sequence)")
            } else {
                do {
                    frame = try await frameSource.capture()
                } catch {
                    DiagnosticLog.error("capture", "step=\(step) 采屏失败：\(Self.userMessage(for: error))")
                    if !isActive(runEpoch) || Self.isCancellation(error) {
                        return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                    }
                    return await finish(
                        runID: runID,
                        status: .failed(message: Self.userMessage(for: error)),
                        profile: profile,
                        startedAt: startedAt,
                        steps: steps,
                        planCount: planCount,
                        executedCount: executedCount,
                        onEvent: onEvent
                    )
                }
            }
            guard isActive(runEpoch) else {
                return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
            }
            let frameDigest = FrameFingerprint.digest(of: frame.imageData)
            let captureDuration = Self.milliseconds(since: captureStarted)
            await trace.append(TraceRecord(
                runID: runID,
                kind: .phase,
                step: step,
                detail: "capture digest=\(frameDigest)",
                durationMs: captureDuration
            ))
            let screenUnchanged: Bool
            if let previousDigest = lastExecutedFrameDigest {
                screenUnchanged = previousDigest == frameDigest
                if screenUnchanged {
                    unchangedStreak += 1
                } else {
                    unchangedStreak = 0
                }
            } else {
                screenUnchanged = false
            }
            DiagnosticLog.info(
                "capture",
                "step=\(step) seq=\(frame.sequence) display=\(frame.geometry.displayID) \(Int(frame.geometry.width))x\(Int(frame.geometry.height))pt image=\(frame.pixelWidth)x\(frame.pixelHeight) jpeg=\(frame.byteCount)B digest=\(frameDigest) elapsed=\(captureDuration)ms unchangedStreak=\(unchangedStreak)"
            )

            // 2. 规划（本地快速路径 → 模型）
            let planStarted = Self.uptime()
            await onEvent(.phase(.planning(step: step)))
            // 读取当前前台窗口的可交互元素（精确坐标），作为模型定位输入框/按钮的依据，避免靠截图估坐标点偏。
            // AX 读不到（网页画布/Electron 自绘等）时用屏幕文字识别补出带坐标的标签清单。
            var windowElements: [AXElementSummary]
            if let elementProvider {
                windowElements = await elementProvider.elements(using: frame.geometry)
                DiagnosticLog.debug("capture", "step=\(step) windowElements=\(windowElements.count)")
            } else {
                windowElements = []
            }
            if windowElements.isEmpty, let textRecognizer {
                let recognized = await textRecognizer.recognize(in: frame)
                if !recognized.isEmpty {
                    windowElements = recognized
                    DiagnosticLog.info("capture", "step=\(step) AX 清单为空，OCR 兜底生成 \(recognized.count) 项文字标签")
                    await trace.append(TraceRecord(
                        runID: runID,
                        kind: .phase,
                        step: step,
                        detail: "ocr_fallback elements=\(recognized.count)"
                    ))
                }
            }
            guard isActive(runEpoch) else {
                return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
            }

            // 本地快速路径：简单明确的单动作指令（点击唯一控件/打开应用/滚动/按键/输入）直接生成计划，不调用模型；
            // 仍完整经过原生策略与确认流程，任何歧义或失败都回退模型。
            var localRoute: LocalRoute?
            if localFastPathAvailable, history.isEmpty {
                localFastPathAvailable = false
                if let route = LocalCommandRouter.route(instruction: trimmedInstruction, windowElements: windowElements) {
                    localRoute = route
                    DiagnosticLog.info(
                        "plan",
                        "step=\(step) 本地快速路径命中 kind=\(route.kind.rawValue) actions=\(route.plan.actions.count)"
                    )
                }
            }

            var plan: ProposedPlan
            var preassessed: [Int: ReviewedAction] = [:]
            var streamedActionCount = 0
            var planLatencyMs: Double = 0
            var planTokens = 0
            var streamMetricsSuffix = ""
            var streamMetricsForLog: PlanStreamMetrics?
            if let localRoute {
                plan = localRoute.plan
                planCount += 1
                planLatencyMs = Self.milliseconds(since: planStarted)
                await trace.append(TraceRecord(
                    runID: runID,
                    kind: .phase,
                    step: step,
                    detail: "plan_local",
                    durationMs: planLatencyMs
                ))
            } else {
                let plannerResult: PlannerResult
                /// 流式到达的动作在这里并行预跑安全门；完整计划仍由 PolicyEngine 复核后再决定是否执行。
                let streamingGate = StreamingPolicyGate(
                    policy: policy,
                    instruction: trimmedInstruction,
                    windowElements: windowElements
                )
                do {
                    plannerResult = try await planner.plan(
                        instruction: trimmedInstruction,
                        frame: frame,
                        history: history,
                        profile: profile,
                        windowElements: windowElements,
                        priorContext: priorContext,
                        onAction: { event in
                            await streamingGate.submit(event)
                        }
                    )
                } catch {
                    DiagnosticLog.error("plan", "step=\(step) 规划失败：\(Self.userMessage(for: error))")
                    if !isActive(runEpoch) || Self.isCancellation(error) {
                        return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                    }
                    return await finish(
                        runID: runID,
                        status: .failed(message: Self.userMessage(for: error)),
                        profile: profile,
                        startedAt: startedAt,
                        steps: steps,
                        planCount: planCount,
                        executedCount: executedCount,
                        onEvent: onEvent
                    )
                }
                guard isActive(runEpoch) else {
                    return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                }
                await trace.append(TraceRecord(
                    runID: runID,
                    kind: .phase,
                    step: step,
                    detail: "plan",
                    durationMs: Self.milliseconds(since: planStarted)
                ))
                planCount += 1
                plan = plannerResult.plan
                preassessed = await streamingGate.collect()
                streamedActionCount = await streamingGate.submittedCount()
                if streamedActionCount > 0 {
                    DiagnosticLog.debug(
                        "plan",
                        "step=\(step) 流式安全门预评估 actions=\(streamedActionCount) 命中缓存=\(preassessed.count)"
                    )
                }
                planLatencyMs = plannerResult.modelLatencyMs
                planTokens = plannerResult.usage?.totalTokens ?? 0
                streamMetricsSuffix = plannerResult.streamMetrics.map { " stream_metrics[\($0.logFields)]" } ?? ""
                streamMetricsForLog = plannerResult.streamMetrics
            }

            // 3. 原生策略
            // 先把 `tap_element(#N)` 解析成当前清单里对应控件的精确坐标；引用不存在的编号不执行，反馈给模型重新规划。
            var referencedElements: [Int: AXElementSummary] = [:]
            switch ElementTargeting.resolve(plan: plan, windowElements: windowElements) {
            case .resolved(let resolved, let references):
                plan = resolved
                referencedElements = references
            case .rejected(let reason):
                DiagnosticLog.warn("plan", "step=\(step) 元素引用无效：\(reason)，反馈给模型重新规划")
                await trace.append(TraceRecord(
                    runID: runID,
                    kind: .phase,
                    step: step,
                    detail: "element_resolve_rejected"
                ))
                history.append(StepHistory(step: step, actions: [
                    "\(reason)。请只引用本步元素清单里出现过的编号，或改用坐标点击。",
                ]))
                repeatFeedbackSignature = nil
                await onEvent(.phase(.observingResult(step: step)))
                continue runLoop
            }
            let executableActions = plan.executableActions
            let planSignature = executableActions.map { $0.displaySummary }.joined(separator: " | ")
            let review = policy.review(
                plan: plan,
                instruction: trimmedInstruction,
                requestedMode: options.mode,
                windowElements: windowElements,
                preassessed: preassessed
            )
            let presentation = PlanPresentation(step: step, plan: plan, review: review)
            let planSource = localRoute == nil ? "model" : "local"
            await trace.append(TraceRecord(
                runID: runID,
                kind: .plan,
                step: step,
                detail: "source=\(planSource) actions=\(executableActions.count) risk=\(review.maxRisk.rawValue) approval=\(review.requiresApproval) allowed=\(review.isAllowed) downgraded=\(review.effectiveMode != options.mode) tokens=\(planTokens) plan=[\(planSignature)]\(streamMetricsSuffix)",
                durationMs: Self.rounded(planLatencyMs)
            ))
            DiagnosticLog.info(
                "plan",
                "step=\(step) source=\(planSource) latency=\(Self.rounded(planLatencyMs))ms tokens=\(planTokens) done=\(plan.isDone) risk=\(review.maxRisk.rawValue) declaredRisk=\(plan.risk.rawValue) taskRisk=\(review.taskRisk.rawValue) approval=\(review.requiresApproval) allowed=\(review.isAllowed) actions=[\(planSignature)] note=\"\(Self.logSafe(plan.note))\" summary=\"\(Self.logSafe(plan.summary ?? ""))\""
            )
            if let metrics = streamMetricsForLog {
                DiagnosticLog.info("plan", "step=\(step) stream_metrics \(metrics.logFields)")
            }
            await onEvent(.plan(presentation))

            guard review.isAllowed else {
                return await finish(
                    runID: runID,
                    status: .blocked(reason: "策略拦截：\(review.blockMessage)"),
                    profile: profile,
                    startedAt: startedAt,
                    steps: steps,
                    planCount: planCount,
                    executedCount: executedCount,
                    onEvent: onEvent
                )
            }

            if review.effectiveMode == .annotate {
                return await finish(
                    runID: runID,
                    status: .annotated,
                    profile: profile,
                    startedAt: startedAt,
                    steps: steps,
                    planCount: planCount,
                    executedCount: executedCount,
                    onEvent: onEvent
                )
            }

            // 模型判断当前画面必须由人处理（登录、扫码、验证码、授权弹窗）：
            // 不把任务当成完成，也不直接失败停掉；先提示用户手动处理，轮询画面等用户处理完（画面变化）后自动继续。
            if let reason = plan.needUserReason {
                if needUserResumes >= maxNeedUserResumes {
                    DiagnosticLog.warn("loop", "step=\(step) 多次请求用户手动处理后仍未解除：\(Self.logSafe(reason))，停止并提示用户")
                    return await finish(
                        runID: runID,
                        status: .needsUser(reason: reason),
                        profile: profile,
                        startedAt: startedAt,
                        steps: steps,
                        planCount: planCount,
                        executedCount: executedCount,
                        onEvent: onEvent
                    )
                }
                needUserResumes += 1
                await onEvent(.phase(.waitingForUser(step: step, reason: reason)))
                DiagnosticLog.warn("loop", "step=\(step) 需要用户手动处理：\(Self.logSafe(reason))，等待画面变化后自动继续")
                await trace.append(TraceRecord(
                    runID: runID,
                    kind: .phase,
                    step: step,
                    detail: "waitingForUser reason=\(Self.logSafe(reason, limit: 60))"
                ))
                let waitDeadline = Self.uptime() + Double(options.needUserWaitMs) / 1000.0
                var resumed = false
                var resumedFrame: FrameSnapshot?
                while Self.uptime() < waitDeadline {
                    try? await Task.sleep(nanoseconds: UInt64(options.needUserPollMs) * 1_000_000)
                    if !isActive(runEpoch) || Self.cancellationRequested() {
                        return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                    }
                    guard let polled = try? await frameSource.capture() else { continue }
                    let polledDigest = FrameFingerprint.digest(of: polled.imageData)
                    if polledDigest != frameDigest {
                        resumed = true
                        resumedFrame = polled
                        break
                    }
                }
                guard resumed else {
                    DiagnosticLog.warn("loop", "step=\(step) 等待用户手动处理超时：\(Self.logSafe(reason))")
                    return await finish(
                        runID: runID,
                        status: .needsUser(reason: reason),
                        profile: profile,
                        startedAt: startedAt,
                        steps: steps,
                        planCount: planCount,
                        executedCount: executedCount,
                        onEvent: onEvent
                    )
                }
                DiagnosticLog.info("loop", "step=\(step) 画面已变化（用户可能已处理登录/验证），重新观察并继续任务")
                history.append(StepHistory(step: step, actions: [
                    "已等待用户手动处理：\(reason)（画面已变化，请重新观察当前画面继续任务；若仍被登录/验证弹窗或遮罩挡住，请先关闭弹窗，确需人工处理时再次输出 need_user）",
                ]))
                lastExecutedPlanSignature = nil
                samePlanStreak = 0
                unchangedStreak = 0
                repeatFeedbackSignature = nil
                prefetchedFrame = resumedFrame
                await onEvent(.phase(.observingResult(step: step)))
                continue runLoop
            }

            // 防止空转：不重复询问/执行相同的计划；第一次先把“没效果，换方法”反馈给模型，再犯才停止。
            if !plan.isDone, !executableActions.isEmpty {
                if let lastSignature = lastExecutedPlanSignature, planSignature == lastSignature {
                    let repeatedWithoutChange = screenUnchanged
                    let repeatedTooOften = samePlanStreak >= maxSamePlanStreak
                    if repeatedWithoutChange || repeatedTooOften {
                        if repeatFeedbackSignature == planSignature {
                            if repeatedWithoutChange {
                                let ringSummary = await recentFrameDigestsSummary()
                                DiagnosticLog.warn(
                                    "loop",
                                    "step=\(step) 画面 digest=\(frameDigest) 未变化且重复计划已反馈仍未改变（\(planSignature)），停止避免重复确认 ring=[\(ringSummary)]"
                                )
                                return await finish(
                                    runID: runID,
                                    status: .failed(message: "屏幕画面没有变化，模型又给出了与上一步相同的计划（\(planSignature)），已停止以免空转。若目标应用卡在保存/打开对话框或没有响应，请先处理该窗口后重试；如果页面被登录/注册/验证弹窗挡住，请先关闭弹窗或手动登录后再试。"),
                                    profile: profile,
                                    startedAt: startedAt,
                                    steps: steps,
                                    planCount: planCount,
                                    executedCount: executedCount,
                                    onEvent: onEvent
                                )
                            }
                            let ringSummary = await recentFrameDigestsSummary()
                            DiagnosticLog.warn(
                                "loop",
                                "step=\(step) 计划与上一步相同（\(planSignature)）已连续执行 \(samePlanStreak) 次且反馈后仍重复，停止避免反复确认；digest=\(frameDigest) 与上一步不同但画面可能只有细微变化 ring=[\(ringSummary)]"
                            )
                            return await finish(
                                runID: runID,
                                status: .failed(message: "模型已连续 \(samePlanStreak) 次给出相同的计划（\(planSignature)），但画面没有实质进展，已停止以免空转。常见原因是目标应用没有响应、卡在保存/打开对话框，或页面被登录/验证弹窗遮挡：请先关闭卡住的窗口或手动处理弹窗后重试，或打开诊断日志查看每步画面与焦点。"),
                                profile: profile,
                                startedAt: startedAt,
                                steps: steps,
                                planCount: planCount,
                                executedCount: executedCount,
                                onEvent: onEvent
                            )
                        }

                        repeatFeedbackSignature = planSignature
                        let feedback: String
                        if repeatedWithoutChange {
                            feedback = "上一步已给出相同计划（\(planSignature)），但屏幕画面没有任何变化，系统已跳过这次执行。请重新观察当前画面并换一种方法（例如关闭卡住的对话框、点击其它控件），不要再次提交同一计划。"
                        } else {
                            feedback = "你已连续给出相同的计划（\(planSignature)），但画面没有实质进展，系统已跳过这次执行。请换一种不同的方法，不要再次提交同一计划。"
                        }
                        history.append(StepHistory(step: step, actions: [feedback]))
                        DiagnosticLog.warn(
                            "loop",
                            "step=\(step) 重复计划先反馈并跳过执行（首次）signature=\(planSignature) digest=\(frameDigest)"
                        )
                        await trace.append(TraceRecord(
                            runID: runID,
                            kind: .phase,
                            step: step,
                            detail: "repeat_skipped feedback=1"
                        ))
                        await onEvent(.phase(.observingResult(step: step)))
                        continue runLoop
                    }
                }
                if unchangedStreak >= maxUnchangedSteps {
                    let ringSummary = await recentFrameDigestsSummary()
                    DiagnosticLog.warn(
                        "loop",
                        "step=\(step) 画面连续 \(unchangedStreak) 步未变化 digest=\(frameDigest)，停止避免空转 ring=[\(ringSummary)]"
                    )
                    return await finish(
                        runID: runID,
                        status: .failed(message: "连续 \(unchangedStreak) 步屏幕画面没有任何变化，任务没有进展，已停止以免空转。请检查目标应用是否无响应或卡在对话框，以及辅助功能权限是否正常。"),
                        profile: profile,
                        startedAt: startedAt,
                        steps: steps,
                        planCount: planCount,
                        executedCount: executedCount,
                        onEvent: onEvent
                    )
                }
            }

            // 4. 需要时请求用户确认：
            //    - 步步确认模式：整份计划一次确认；
            //    - 自动模式：只对危险动作逐个确认（命令级），同计划里的普通动作直接执行；
            //      若风险只来自模型自评/计划级语义而没有单个危险动作，则退回整份计划一次确认。
            let executableReviewed = review.actions.filter { $0.action != .done && !$0.action.isNeedUser }
            let actions = executableReviewed.map(\.action)
            if actions.isEmpty, !plan.isDone {
                // 非 done 的空动作计划在 need_user 分流后不应出现；保留收口避免空转。
                return await finish(
                    runID: runID,
                    status: .completed(summary: plan.summary),
                    profile: profile,
                    startedAt: startedAt,
                    steps: steps,
                    planCount: planCount,
                    executedCount: executedCount,
                    onEvent: onEvent
                )
            }

            let approvalStrategy = Self.approvalStrategy(for: review)
            var executedThisPlan: [PlannedAction] = []
            if approvalStrategy == .plan {
                let gateOutcome = await requestGate(
                    runID: runID,
                    step: step,
                    presentation: presentation,
                    approver: approver,
                    runEpoch: runEpoch,
                    onEvent: onEvent
                )
                switch gateOutcome {
                case .inactive:
                    return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                case .denied:
                    return await finish(
                        runID: runID,
                        status: .cancelled(reason: "你拒绝了这份计划，未执行任何操作。"),
                        profile: profile,
                        startedAt: startedAt,
                        steps: steps,
                        planCount: planCount,
                        executedCount: executedCount,
                        onEvent: onEvent
                    )
                case .allowed:
                    break
                }
            }

            // 5. 执行（串行；每个动作前再次确认 epoch；命令级确认时在危险动作前单独询问）
            for (offset, reviewedAction) in executableReviewed.enumerated() {
                let action = reviewedAction.action
                let index = offset + 1
                var recheckIndexes: Set<Int>?
                if case .actions(let riskyIndexes) = approvalStrategy, riskyIndexes.contains(reviewedAction.index) {
                    let scoped = PlanPresentation(
                        step: step,
                        plan: plan,
                        review: review,
                        approvalIndexes: [reviewedAction.index]
                    )
                    let gateOutcome = await requestGate(
                        runID: runID,
                        step: step,
                        presentation: scoped,
                        approver: approver,
                        runEpoch: runEpoch,
                        onEvent: onEvent
                    )
                    switch gateOutcome {
                    case .inactive:
                        return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                    case .denied:
                        return await finish(
                            runID: runID,
                            status: .cancelled(reason: "你拒绝了第 \(reviewedAction.index + 1) 个动作「\(action.displaySummary)」，已停止，未执行该动作。"),
                            profile: profile,
                            startedAt: startedAt,
                            steps: steps,
                            planCount: planCount,
                            executedCount: executedCount,
                            onEvent: onEvent
                        )
                    case .allowed:
                        // 只复核刚被批准的这个危险动作的目标。
                        recheckIndexes = [reviewedAction.index]
                    }
                } else if approvalStrategy == .plan, offset == 0 {
                    // 整份计划批准后，在执行第一个动作前复核全部可执行动作的目标。
                    recheckIndexes = Set(executableReviewed.map(\.index))
                }

                // 批准后目标再复核：等待确认期间界面可能变化（对话框切换、列表刷新、弹窗关闭）。
                // 执行前用新鲜帧与最新控件清单确认目标仍在原位且文字未变，避免点到已被替换的控件。
                if let recheckIndexes {
                    guard isActive(runEpoch) else {
                        return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                    }
                    switch await recheckTargets(
                        plan: plan,
                        referencedElements: referencedElements,
                        plannedElements: windowElements,
                        actionIndexes: recheckIndexes,
                        runEpoch: runEpoch
                    ) {
                    case .inactive:
                        return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                    case .passed:
                        break
                    case .failed(let reason):
                        DiagnosticLog.warn("verify", "step=\(step) 确认后目标复核未通过：\(Self.logSafe(reason, limit: 160))")
                        await trace.append(TraceRecord(
                            runID: runID,
                            kind: .phase,
                            step: step,
                            detail: "target_recheck=failed"
                        ))
                        var recorded = executedThisPlan.map(\.displaySummary)
                        recorded.append("目标复核未通过：\(reason)，系统已跳过执行。请重新观察当前画面后再操作。")
                        history.append(StepHistory(step: step, actions: recorded))
                        repeatFeedbackSignature = nil
                        if lastExecutedPlanSignature == planSignature {
                            samePlanStreak += 1
                        } else {
                            samePlanStreak = 1
                        }
                        lastExecutedFrameDigest = frameDigest
                        lastExecutedPlanSignature = planSignature
                        await onEvent(.phase(.observingResult(step: step)))
                        continue runLoop
                    }
                }

                guard isActive(runEpoch) else {
                    return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                }

                await onEvent(.phase(.executing(step: step, index: index, total: actions.count)))
                let actionStarted = Self.uptime()
                do {
                    try await executor.execute(action, using: frame, dryRun: options.dryRun)
                } catch {
                    let failureMessage = Self.userMessage(for: error)
                    DiagnosticLog.error("act", "step=\(step) index=\(index)/\(actions.count) \(action.displaySummary) 失败：\(failureMessage)")
                    if !isActive(runEpoch) || Self.isCancellation(error) {
                        return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                    }
                    await trace.append(TraceRecord(
                        runID: runID,
                        kind: .action,
                        step: step,
                        detail: "index=\(index) \(action.displaySummary) result=failed",
                        durationMs: Self.milliseconds(since: actionStarted)
                    ))
                    // 权限缺失与未知错误需要停止；菜单项不存在/不可用、应用找不到、参数问题等可恢复错误
                    // 作为观察反馈交给模型，让它下一步换方法继续，而不是把整轮任务直接判失败。
                    guard Self.isRecoverableActionError(error) else {
                        return await finish(
                            runID: runID,
                            status: .failed(message: "执行「\(action.displaySummary)」失败：\(failureMessage)"),
                            profile: profile,
                            startedAt: startedAt,
                            steps: steps,
                            planCount: planCount,
                            executedCount: executedCount,
                            onEvent: onEvent
                        )
                    }

                    consecutiveFailureSteps += 1
                    var recorded = executedThisPlan.map(\.displaySummary)
                    recorded.append("失败(\(index)/\(actions.count))：\(action.displaySummary) — \(Self.logSafe(failureMessage, limit: 180))")
                    history.append(StepHistory(step: step, actions: recorded))
                    DiagnosticLog.warn(
                        "loop",
                        "step=\(step) 动作失败已作为反馈交给模型继续（连续失败步数=\(consecutiveFailureSteps)/\(maxConsecutiveFailureSteps)）：\(Self.logSafe(failureMessage, limit: 140))"
                    )
                    if consecutiveFailureSteps >= maxConsecutiveFailureSteps {
                        return await finish(
                            runID: runID,
                            status: .failed(message: "连续 \(consecutiveFailureSteps) 步动作执行失败，最后错误：\(failureMessage)"),
                            profile: profile,
                            startedAt: startedAt,
                            steps: steps,
                            planCount: planCount,
                            executedCount: executedCount,
                            onEvent: onEvent
                        )
                    }
                    // 失败的计划同样计入防空转：重复同一套失败计划不会无限重试。
                    if lastExecutedPlanSignature == planSignature {
                        samePlanStreak += 1
                    } else {
                        samePlanStreak = 1
                        repeatFeedbackSignature = nil
                    }
                    lastExecutedFrameDigest = frameDigest
                    lastExecutedPlanSignature = planSignature
                    if !options.dryRun {
                        let settled = await settle(after: frame, options: options)
                        guard isActive(runEpoch) else {
                            return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                        }
                        switch settled {
                        case .changed(let changed):
                            prefetchedFrame = changed
                            if Self.isMutatingAction(action) { lastActionScreenChange = true }
                        case .unchanged:
                            if Self.isMutatingAction(action) { lastActionScreenChange = false }
                        case .unsupported:
                            if Self.isMutatingAction(action) { lastActionScreenChange = nil }
                        }
                    }
                    await onEvent(.phase(.observingResult(step: step)))
                    continue runLoop
                }
                guard isActive(runEpoch) else {
                    return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                }

                executedCount += 1
                executedThisPlan.append(action)
                let actionDuration = Self.milliseconds(since: actionStarted)
                DiagnosticLog.info("act", "step=\(step) index=\(index)/\(actions.count) ok \(action.displaySummary) elapsed=\(actionDuration)ms")
                await trace.append(TraceRecord(
                    runID: runID,
                    kind: .action,
                    step: step,
                    detail: "index=\(index) \(action.displaySummary) result=ok",
                    durationMs: actionDuration
                ))
                await onEvent(.actionFinished(step: step, index: index, action: action))
            }

            consecutiveFailureSteps = 0
            history.append(StepHistory(step: step, executed: executedThisPlan))

            // 本地快速路径命中的是一步式完整指令：动作成功执行后任务即完成，不再进入下一轮规划。
            if let localRoute {
                return await finish(
                    runID: runID,
                    status: .completed(summary: localRoute.completionSummary),
                    profile: profile,
                    startedAt: startedAt,
                    steps: steps,
                    planCount: planCount,
                    executedCount: executedCount,
                    onEvent: onEvent
                )
            }

            let mutatingExecuted = executedThisPlan.contains(where: Self.isMutatingAction)
            if !executedThisPlan.isEmpty, !options.dryRun {
                let settled = await settle(after: frame, options: options)
                guard isActive(runEpoch) else {
                    return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                }
                switch settled {
                case .changed(let changed):
                    prefetchedFrame = changed
                    if mutatingExecuted { lastActionScreenChange = true }
                case .unchanged:
                    if mutatingExecuted { lastActionScreenChange = false }
                case .unsupported:
                    if mutatingExecuted { lastActionScreenChange = nil }
                }
            }

            if plan.isDone {
                if lastActionScreenChange == false {
                    unchangedDoneRejections += 1
                    let ringSummary = await recentFrameDigestsSummary()
                    DiagnosticLog.warn(
                        "verify",
                        "step=\(step) 拒绝 done：最后动作后画面无可见变化（\(unchangedDoneRejections)/\(maxUnchangedDoneRejections)）ring=[\(ringSummary)]"
                    )
                    await trace.append(TraceRecord(
                        runID: runID,
                        kind: .phase,
                        step: step,
                        detail: "done_rejected=no_screen_change"
                    ))
                    if unchangedDoneRejections >= maxUnchangedDoneRejections || steps >= options.maxSteps {
                        return await finish(
                            runID: runID,
                            status: .failed(message: "模型声称任务已完成，但最后的操作执行后屏幕没有任何可见变化，已停止以免误报。请检查目标应用是否响应，或手动核对结果。"),
                            profile: profile,
                            startedAt: startedAt,
                            steps: steps,
                            planCount: planCount,
                            executedCount: executedCount,
                            onEvent: onEvent
                        )
                    }
                    history.append(StepHistory(step: step, actions: [
                        "done 被拒绝：最后的操作执行后屏幕没有任何可见变化。请观察当前画面；如果操作没生效，换一种方法继续；如果确实已经完成，请先用能引起画面变化的操作确认结果。",
                    ]))
                    repeatFeedbackSignature = nil
                    await onEvent(.phase(.observingResult(step: step)))
                    continue runLoop
                }

                if let completionVerifier, !options.dryRun {
                    let verifyFrame = prefetchedFrame ?? frame
                    let check = await completionVerifier.verify(
                        instruction: trimmedInstruction,
                        summary: plan.summary ?? "",
                        frame: verifyFrame
                    )
                    guard isActive(runEpoch) else {
                        return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                    }
                    switch check {
                    case .complete(let confidence, let reason):
                        DiagnosticLog.info(
                            "verify",
                            "step=\(step) 完成校验通过 confidence=\(Self.rounded(confidence)) reason=\"\(Self.logSafe(reason))\""
                        )
                        await trace.append(TraceRecord(
                            runID: runID,
                            kind: .phase,
                            step: step,
                            detail: "verify=complete confidence=\(Self.rounded(confidence))"
                        ))
                    case .unavailable(let reason):
                        DiagnosticLog.warn("verify", "step=\(step) 完成校验不可用：\(Self.logSafe(reason))，按已完成处理")
                        await trace.append(TraceRecord(runID: runID, kind: .phase, step: step, detail: "verify=unavailable"))
                    case .incomplete(let reason):
                        completionRetryCount += 1
                        DiagnosticLog.warn(
                            "verify",
                            "step=\(step) 完成校验未通过（\(completionRetryCount)/\(maxCompletionRetries)）：\(Self.logSafe(reason))"
                        )
                        await trace.append(TraceRecord(runID: runID, kind: .phase, step: step, detail: "verify=incomplete"))
                        if completionRetryCount >= maxCompletionRetries || steps >= options.maxSteps {
                            return await finish(
                                runID: runID,
                                status: .failed(message: "模型声称任务已完成，但独立校验未通过：\(reason)。已停止，请核对当前屏幕确认结果。"),
                                profile: profile,
                                startedAt: startedAt,
                                steps: steps,
                                planCount: planCount,
                                executedCount: executedCount,
                                onEvent: onEvent
                            )
                        }
                        history.append(StepHistory(step: step, actions: [
                            "完成校验未通过：\(reason)。当前屏幕不足以证明任务完成，请对照画面继续操作或修正，再重新确认；不要直接重复 done。",
                        ]))
                        unchangedDoneRejections = 0
                        repeatFeedbackSignature = nil
                        await onEvent(.phase(.observingResult(step: step)))
                        continue runLoop
                    }
                }

                return await finish(
                    runID: runID,
                    status: .completed(summary: plan.summary),
                    profile: profile,
                    startedAt: startedAt,
                    steps: steps,
                    planCount: planCount,
                    executedCount: executedCount,
                    onEvent: onEvent
                )
            }

            completionRetryCount = 0
            unchangedDoneRejections = 0

            // 下一步据此判断是否有进展：画面按“执行前那一帧”的指纹比较，计划按脱敏摘要比较。
            if lastExecutedPlanSignature == planSignature {
                samePlanStreak += 1
            } else {
                samePlanStreak = 1
                repeatFeedbackSignature = nil
            }
            lastExecutedFrameDigest = frameDigest
            lastExecutedPlanSignature = planSignature
            DiagnosticLog.debug("loop", "step=\(step) 已执行计划，samePlanStreak=\(samePlanStreak) unchangedStreak=\(unchangedStreak) digest=\(frameDigest)")
            await onEvent(.phase(.observingResult(step: step)))
        }

        return await finish(
            runID: runID,
            status: .failed(message: SayDoError.stepLimitReached(options.maxSteps).localizedDescription),
            profile: profile,
            startedAt: startedAt,
            steps: steps,
            planCount: planCount,
            executedCount: executedCount,
            onEvent: onEvent
        )
    }

    // MARK: - Helpers

    private enum TargetRecheckOutcome: Sendable, Equatable {
        case passed
        case failed(String)
        case inactive
    }

    /// 批准后、执行前复核目标：重新采一帧并读取最新控件清单，确认所选控件仍在原位且文字/角色未变。
    /// 没有元素来源或计划里没有可定位的点击目标时直接放行，不做无依据拦截。
    private func recheckTargets(
        plan: ProposedPlan,
        referencedElements: [Int: AXElementSummary],
        plannedElements: [AXElementSummary],
        actionIndexes: Set<Int>,
        runEpoch: UInt64
    ) async -> TargetRecheckOutcome {
        guard elementProvider != nil || textRecognizer != nil else { return .passed }
        var hasAnchor = false
        for (index, action) in plan.actions.enumerated() {
            guard actionIndexes.contains(index) else { continue }
            if case .tap(let x, let y, _, _) = action {
                if referencedElements[index] != nil
                    || ElementTargeting.nearestElement(x: x, y: y, in: plannedElements) != nil {
                    hasAnchor = true
                    break
                }
            }
        }
        guard hasAnchor else { return .passed }

        let freshFrame: FrameSnapshot
        do {
            freshFrame = try await frameSource.capture()
        } catch {
            if !isActive(runEpoch) || Self.isCancellation(error) { return .inactive }
            return .failed("确认后无法重新截取屏幕以复核目标：\(Self.userMessage(for: error))")
        }
        guard isActive(runEpoch) else { return .inactive }
        var currentElements: [AXElementSummary] = []
        if let elementProvider {
            currentElements = await elementProvider.elements(using: freshFrame.geometry)
        }
        if currentElements.isEmpty, let textRecognizer {
            currentElements = await textRecognizer.recognize(in: freshFrame)
        }
        if let failure = ElementTargeting.verificationFailure(
            plan: plan,
            referencedElements: referencedElements,
            plannedElements: plannedElements,
            currentElements: currentElements,
            actionIndexes: actionIndexes
        ) {
            return .failed(failure)
        }
        return .passed
    }

    private func isActive(_ runEpoch: UInt64) -> Bool {
        !Task.isCancelled && epoch == runEpoch
    }

    private func cancelled(
        runID: String,
        profile: ModelProfile,
        startedAt: Double,
        steps: Int,
        planCount: Int,
        executedCount: Int,
        onEvent: @escaping @Sendable (RunEvent) async -> Void
    ) async -> RunOutcome {
        await finish(
            runID: runID,
            status: .cancelled(reason: "任务已停止，未再发送新的操作。"),
            profile: profile,
            startedAt: startedAt,
            steps: steps,
            planCount: planCount,
            executedCount: executedCount,
            onEvent: onEvent
        )
    }

    private func finish(
        runID: String,
        status: RunStatus,
        profile: ModelProfile,
        startedAt: Double,
        steps: Int,
        planCount: Int,
        executedCount: Int,
        onEvent: @escaping @Sendable (RunEvent) async -> Void
    ) async -> RunOutcome {
        let elapsed = Self.milliseconds(since: startedAt)
        let outcome = RunOutcome(
            status: status,
            steps: steps,
            planCount: planCount,
            executedActions: executedCount,
            elapsedMs: elapsed,
            modelID: profile.modelID
        )
        await trace.append(TraceRecord(
            runID: runID,
            kind: .runFinished,
            detail: "status=\(Self.statusCode(status)) steps=\(steps) plans=\(planCount) actions=\(executedCount)",
            durationMs: elapsed
        ))
        DiagnosticLog.info(
            "run",
            "finish run=\(runID.prefix(8)) status=\(Self.statusCode(status)) steps=\(steps) plans=\(planCount) actions=\(executedCount) elapsed=\(elapsed)ms detail=\"\(Self.logSafe(status.detail, limit: 200))\""
        )
        await onEvent(.finished(outcome))
        return outcome
    }

    private static func statusCode(_ status: RunStatus) -> String {
        switch status {
        case .completed: return "completed"
        case .annotated: return "annotated"
        case .cancelled: return "cancelled"
        case .blocked: return "blocked"
        case .needsUser: return "needs_user"
        case .failed: return "failed"
        }
    }

    private static func cancellationRequested() -> Bool {
        Task.isCancelled
    }

    /// 单步动作失败是否应反馈给模型并继续：权限/取消/未知错误不在此列，直接结束运行。
    private static func isRecoverableActionError(_ error: Error) -> Bool {
        guard let actionError = error as? ActionExecutionError else { return false }
        switch actionError {
        case .accessibilityPermissionRequired, .cancelled:
            return false
        case .invalidAction, .blockedKey, .eventCreationFailed, .appNotFound, .appLaunchFailed, .menuInvocationFailed, .typeTargetNotFocused:
            return true
        case .targetAppUnresponsive:
            // 目标应用卡住/无响应时模型无法自行修复；立即停止并给出明确原因，避免继续空转或盲目点击。
            return false
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let error = error as? SayDoError, error == .cancelled { return true }
        if let error = error as? ModelClientError, error == .cancelled { return true }
        if let error = error as? ActionExecutionError, error == .cancelled { return true }
        return false
    }

    private static func userMessage(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription,
           !description.isEmpty {
            return description
        }
        return "发生未知错误（\(type(of: error))）。"
    }

    /// 会产生界面效果的动作；wait/done/need_user 不改变画面，不用于判定 done 的画面变化。
    private static func isMutatingAction(_ action: PlannedAction) -> Bool {
        switch action {
        case .tap, .tapElement, .type, .key, .scroll, .openApp, .menu:
            return true
        case .wait, .needUser, .done:
            return false
        }
    }

    /// 动作后等待画面变化；不支持或 dry-run 时立即返回，不拖慢流程。
    private func settle(after frame: FrameSnapshot, options: RunOptions) async -> FrameChangeOutcome {
        guard !options.dryRun, options.settleTimeoutMs > 0 else { return .unsupported }
        return await frameSource.waitForChange(
            from: frame,
            timeoutMs: options.settleTimeoutMs,
            pollMs: options.settlePollMs
        )
    }

    /// 最近几帧的指纹摘要（旧→新），只用于停顿诊断，不包含图像内容。
    private func recentFrameDigestsSummary(limit: Int = 4) async -> String {
        let frames = await frameSource.recentFrames(limit: limit)
        return frames.map { FrameFingerprint.digest(of: $0.imageData) }.joined(separator: ",")
    }

    private enum ApprovalStrategy: Sendable, Equatable {
        /// 无需确认。
        case none
        /// 整份计划一次确认（步步确认模式，或风险只来自计划级语义/模型自评）。
        case plan
        /// 只对指定下标的危险动作逐个确认，其余动作直接执行（自动模式命令级确认）。
        case actions(Set<Int>)
    }

    private enum ApprovalGateOutcome: Sendable, Equatable {
        case allowed
        case denied
        case inactive
    }

    private static func approvalStrategy(for review: PolicyReview) -> ApprovalStrategy {
        guard review.requiresApproval else { return .none }
        switch review.effectiveMode {
        case .annotate:
            return .none
        case .confirm:
            return .plan
        case .auto:
            let risky = Set(review.approvalActionIndexes)
            return risky.isEmpty ? .plan : .actions(risky)
        }
    }

    /// 请求用户确认一次：记录事件/轨迹，并区分“用户拒绝”和“等待期间任务已失效”。
    private func requestGate(
        runID: String,
        step: Int,
        presentation: PlanPresentation,
        approver: any PlanApproving,
        runEpoch: UInt64,
        onEvent: @escaping @Sendable (RunEvent) async -> Void
    ) async -> ApprovalGateOutcome {
        await onEvent(.phase(.awaitingApproval(step: step)))
        let approvalStarted = Self.uptime()
        let request = ApprovalRequest(runID: runID, step: step, presentation: presentation)
        let scope: String
        if let indexes = presentation.approvalIndexes {
            scope = "scope=action:\(indexes.map { String($0 + 1) }.joined(separator: ","))"
        } else {
            scope = "scope=plan"
        }
        DiagnosticLog.info(
            "approval",
            "step=\(step) \(scope) 等待用户确认 actions=[\(presentation.approvalSummaries.joined(separator: " | "))]"
        )
        let decision = await approver.requestApproval(request)
        let approvalDuration = Self.milliseconds(since: approvalStarted)
        DiagnosticLog.info(
            "approval",
            "step=\(step) \(scope) decision=\(decision == .allowOnce ? "allowOnce" : "deny") waitMs=\(approvalDuration)"
        )
        await trace.append(TraceRecord(
            runID: runID,
            kind: .approval,
            step: step,
            detail: "decision=\(decision == .allowOnce ? "allowOnce" : "deny") \(scope)",
            durationMs: approvalDuration
        ))
        guard isActive(runEpoch) else { return .inactive }
        return decision == .allowOnce ? .allowed : .denied
    }

    private static func uptime() -> Double {
        ProcessInfo.processInfo.systemUptime
    }

    private static func milliseconds(since start: Double) -> Double {
        rounded(max(0, (uptime() - start) * 1000))
    }

    private static func rounded(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }

    /// 单行截断，避免把长文本/换行写进诊断日志。
    private static func logSafe(_ text: String, limit: Int = 140) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }
}

/// 流式计划到达时的并行安全门：每个动作一解出就提交独立任务评估，完整计划到达后统一取回。
actor StreamingPolicyGate {
    private let policy: PolicyEngine
    private let instruction: String
    private let windowElements: [AXElementSummary]
    private var tasks: [Int: Task<ReviewedAction, Never>] = [:]
    private var submitted = 0

    init(policy: PolicyEngine, instruction: String, windowElements: [AXElementSummary]) {
        self.policy = policy
        self.instruction = instruction
        self.windowElements = windowElements
    }

    func submit(_ event: PlanActionEvent) {
        guard tasks[event.index] == nil else { return }
        submitted += 1
        let policy = self.policy
        let instruction = self.instruction
        let elements = self.windowElements
        tasks[event.index] = Task.detached(priority: .userInitiated) {
            policy.preassess(
                action: event.action,
                at: event.index,
                instruction: instruction,
                windowElements: elements
            )
        }
    }

    func submittedCount() -> Int { submitted }

    func collect() async -> [Int: ReviewedAction] {
        var collected: [Int: ReviewedAction] = [:]
        for (index, task) in tasks {
            collected[index] = await task.value
        }
        return collected
    }
}
