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

/// 运行中转向（steering）生效时记录的变化，用于写日志/trace 并通知界面刷新。
private struct SteeringChange: Sendable {
    let step: Int
    let previous: String
    let next: String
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
    /// 运行中收到的最新指令（语音补充/改口）：不取消当前任务，而是在下一个安全点（动作之间、
    /// 模型返回后、等待确认被唤醒后）把任务指令替换掉并以当前屏幕状态重新规划，保留已执行记录。
    private var pendingSteering: (instruction: String, note: String?)?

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
        pendingSteering = nil
    }

    /// 运行中收到用户的最新语音/指令（barge-in 转向）：把当前任务的目标改成合并后的最新指令。
    /// 不会硬取消任务：已完成的动作与观察记录保留，模型在下一个安全点按最新指令重新规划。
    public func redirectCurrentRun(instruction: String, note: String? = nil) {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pendingSteering = (trimmed, note)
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

        var effectiveInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        // 任务刚启动、还没进入循环前收到的最新语音（转向）直接作为初始指令。
        if let steer = pendingSteering {
            pendingSteering = nil
            if !steer.instruction.isEmpty {
                effectiveInstruction = steer.instruction
            }
        }
        guard !effectiveInstruction.isEmpty else {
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
            "start run=\(runID.prefix(8)) mode=\(options.mode.rawValue) model=\(profile.modelID) adapter=\(profile.adapter.rawValue) maxSteps=\(options.maxSteps) dryRun=\(options.dryRun) instructionChars=\(effectiveInstruction.count)"
        )

        var steps = 0
        var planCount = 0
        var executedCount = 0
        var history: [StepHistory] = []
        /// 防重复/防原地打转：记录上一步执行前所用画面的指纹与计划签名，以及连续“画面未变化”的步数。
        var lastExecutedFrameDigest: String?
        /// 上一步执行前的那一帧，用于在画面摘要变化时进一步判断是否是实质变化（而不只是焦点环等细微变化）。
        var lastExecutedFrame: FrameSnapshot?
        var lastExecutedPlanSignature: String?
        var unchangedStreak = 0
        var samePlanStreak = 0
        let maxUnchangedSteps = 2
        let maxSamePlanStreak = 2
        /// 同一签名最多先反馈两次（跳过执行、让模型换方法），第三次仍重复才停止。
        let maxRepeatFeedbacks = 2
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
        /// 已因重复计划给过反馈的签名，以及该签名已反馈的次数；达到上限后再重复才停止。
        var repeatFeedbackSignature: String?
        var repeatFeedbackCount = 0
        /// 最近执行过的计划签名（最多保留 8 个）：用于识别 A→B→A→B 这类相邻不同、整体却在原地打转的循环。
        var recentExecutedSignatures: [String] = []
        let maxRecentSignatureWindow = 8
        /// 循环重试已反馈的次数：同一轮里不因出现“新签名”而清零（模型在 A→B→A 之间插入点一下
        /// 侧边栏/菜单这类无效动作就能逃逸），只在运行中转向到新指令时给一次新的反馈预算。
        var cycleFeedbackCount = 0
        func noteExecutedPlan(_ signature: String) {
            recentExecutedSignatures.append(signature)
            if recentExecutedSignatures.count > maxRecentSignatureWindow {
                recentExecutedSignatures.removeFirst()
            }
        }
        /// 连续多少次输入因焦点不在可输入控件上失败：用于升级反馈（列出可输入控件并提示改用 tap_element）。
        var consecutiveFocusFailures = 0
        /// 本地快速路径只在任务开头尝试一次：命中即代表用户指令就是这一步；未命中或失败后交给模型。
        var localFastPathAvailable = options.localFastPath

        /// 把运行中收到的最新指令应用到当前任务：更新指令、把变化写进历史。
        /// 不做任何异步操作，只做同步状态更新并返回变化；trace / 事件派发由 `announceSteering` 负责。
        func consumePendingSteering(step: Int) -> SteeringChange? {
            guard let steer = pendingSteering else { return nil }
            pendingSteering = nil
            let next = steer.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !next.isEmpty, next != effectiveInstruction else { return nil }
            let previous = effectiveInstruction
            effectiveInstruction = next
            let noteText = steer.note.map { "用户刚补充了「\(Self.logSafe($0, limit: 60))」，" } ?? ""
            history.append(StepHistory(step: step, actions: [
                "系统提示：指令已更新。\(noteText)当前完整指令以「\(next)」为准（之前是「\(previous)」）。请基于当前屏幕按最新指令继续；之前按旧指令已经完成的部分不要重复，未完成的按新指令补齐。",
            ]))
            // 运行中转向不清空防空转证据：语音补充（哪怕只是噪点/口头语）不能让模型借“指令变了”
            // 把已经识别出的循环（画面没变化、重复同一计划）一笔勾销；只重置连续失败预算
            // （旧指令下反复失败的动作，不代表按新指令也会失败）。
            consecutiveFailureSteps = 0
            consecutiveFocusFailures = 0
            return SteeringChange(step: step, previous: previous, next: next)
        }

        runLoop: while steps < options.maxSteps {
            guard isActive(runEpoch) else {
                return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
            }

            let step = steps + 1
            steps = step
            if let change = consumePendingSteering(step: step) {
                await announceSteering(change, runID: runID, onEvent: onEvent)
            }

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
            /// 画面摘要变化时，是否属于实质变化（变化面积达到阈值；无法分析时按实质变化处理）。
            var substantiveScreenChange = false
            var screenChangeFractionText: String?
            if let previousDigest = lastExecutedFrameDigest {
                screenUnchanged = previousDigest == frameDigest
                if screenUnchanged {
                    unchangedStreak += 1
                } else {
                    unchangedStreak = 0
                    if let previousFrame = lastExecutedFrame,
                       let difference = FrameChangeAnalyzer.analyze(from: previousFrame.imageData, to: frame.imageData) {
                        substantiveScreenChange = difference.isSubstantive
                        screenChangeFractionText = difference.percentText
                    } else {
                        substantiveScreenChange = true
                    }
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
            // 观察期间收到最新语音：切换到最新指令后再规划，避免按旧指令继续。
            if let change = consumePendingSteering(step: step) {
                await announceSteering(change, runID: runID, onEvent: onEvent)
            }

            // 本地快速路径：简单明确的单动作指令（点击唯一控件/打开应用/滚动/按键/输入）直接生成计划，不调用模型；
            // 仍完整经过原生策略与确认流程，任何歧义或失败都回退模型。
            var localRoute: LocalRoute?
            if localFastPathAvailable, history.isEmpty {
                localFastPathAvailable = false
                if let route = LocalCommandRouter.route(instruction: effectiveInstruction, windowElements: windowElements) {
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
                    instruction: effectiveInstruction,
                    windowElements: windowElements
                )
                do {
                    plannerResult = try await planner.plan(
                        instruction: effectiveInstruction,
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
                // 模型生成期间收到最新语音：这份计划已经基于旧指令（过期），丢弃它并以最新指令重新规划。
                if let change = consumePendingSteering(step: step) {
                    await announceSteering(change, runID: runID, onEvent: onEvent)
                    await trace.append(TraceRecord(
                        runID: runID,
                        kind: .phase,
                        step: step,
                        detail: "steer_stale_plan_discarded",
                        durationMs: Self.milliseconds(since: planStarted)
                    ))
                    continue runLoop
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
            let planSignature = Self.planSignature(
                plan: plan,
                referencedElements: referencedElements,
                windowElements: windowElements
            )
            let review = policy.review(
                plan: plan,
                instruction: effectiveInstruction,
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
                repeatFeedbackCount = 0
                lastExecutedFrame = nil
                prefetchedFrame = resumedFrame
                await onEvent(.phase(.observingResult(step: step)))
                continue runLoop
            }

            // 防止空转：不重复执行相同的计划；第一次和第二次先把“没效果，换方法”的明确反馈给模型并跳过执行，
            // 达到反馈上限后仍重复才停止。
            if !plan.isDone, !executableActions.isEmpty {
                if let lastSignature = lastExecutedPlanSignature, planSignature == lastSignature {
                    let repeatedWithoutChange = screenUnchanged || !substantiveScreenChange
                    let repeatedTooOften = samePlanStreak >= maxSamePlanStreak
                    if repeatedWithoutChange || repeatedTooOften {
                        if repeatFeedbackSignature == planSignature, repeatFeedbackCount >= maxRepeatFeedbacks {
                            if repeatedWithoutChange {
                                let ringSummary = await recentFrameDigestsSummary()
                                DiagnosticLog.warn(
                                    "loop",
                                    "step=\(step) 画面 digest=\(frameDigest) 未变化/仅细微变化且重复计划已反馈 \(repeatFeedbackCount) 次仍未改变（\(planSignature)），停止避免重复确认 ring=[\(ringSummary)]"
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
                                "step=\(step) 计划与上一步相同（\(planSignature)）已连续执行 \(samePlanStreak) 次且反馈 \(repeatFeedbackCount) 次后仍重复，停止避免反复确认；digest=\(frameDigest) 与上一步不同但画面可能只有细微变化 ring=[\(ringSummary)]"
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

                        if repeatFeedbackSignature == planSignature {
                            repeatFeedbackCount += 1
                        } else {
                            repeatFeedbackSignature = planSignature
                            repeatFeedbackCount = 1
                        }
                        let targetHint = Self.tapTargetHint(
                            plan: plan,
                            referencedElements: referencedElements,
                            windowElements: windowElements
                        )
                        let progressNote: String
                        if screenUnchanged {
                            progressNote = "屏幕画面没有任何变化"
                        } else if !substantiveScreenChange {
                            let fraction = screenChangeFractionText.map { "（变化面积约 \($0)）" } ?? ""
                            progressNote = "画面只有细微变化\(fraction)、没有实质进展"
                        } else {
                            progressNote = "界面没有出现与这次操作对应的实质进展"
                        }
                        let feedback = "上一步已给出相同计划（\(planSignature)\(targetHint)），但\(progressNote)，系统已跳过这次执行（第 \(repeatFeedbackCount)/\(maxRepeatFeedbacks) 次提醒）。请重新观察当前画面并换一种不同的方法：优先改用元素清单里的 tap_element 点击其它控件，或先点击目标窗口/输入框使其获得焦点（例如先单独点一下输入框、确认出现光标后再输入），不要再次提交同一计划。"
                        history.append(StepHistory(step: step, actions: [feedback]))
                        DiagnosticLog.warn(
                            "loop",
                            "step=\(step) 重复计划先反馈并跳过执行（\(repeatFeedbackCount)/\(maxRepeatFeedbacks)）signature=\(planSignature) target=\(targetHint) digest=\(frameDigest) substantive=\(substantiveScreenChange) fraction=\(screenChangeFractionText ?? "?")"
                        )
                        await trace.append(TraceRecord(
                            runID: runID,
                            kind: .phase,
                            step: step,
                            detail: "repeat_skipped feedback=\(repeatFeedbackCount)"
                        ))
                        await onEvent(.phase(.observingResult(step: step)))
                        continue runLoop
                    }
                }
                // 非相邻的循环：模型在 A→B→A→B 之间交替（例如「点按钮」和「点输入框+输入+回车」来回切），
                // 相邻两步的计划签名永远不同，上面的“与上一步相同”判断一直不会触发，会一路空转到步数上限。
                // 这里统计同一计划签名在最近几步里是否已反复执行过：先反馈并跳过，达到上限仍重复就停止。
                let recentWindow = Array(recentExecutedSignatures.suffix(maxRecentSignatureWindow))
                let priorSameCount = recentWindow.filter { $0 == planSignature }.count
                // 窗口内反复执行同一计划（或只在一小组控件间来回点击，中间穿插点击别的控件）：
                // 当前计划即使是新签名，只要最近几步已经高度重复，也按循环处理，避免靠插入无效动作逃逸。
                let signatureCounts = Dictionary(grouping: recentWindow, by: { $0 }).mapValues(\.count)
                let maxSignatureRepeat = signatureCounts.values.max() ?? 0
                let windowIsLooping = recentWindow.count >= 4
                    && maxSignatureRepeat >= 3
                    && signatureCounts.count <= 4
                if priorSameCount >= 2 || windowIsLooping {
                    let repeatedSignature = priorSameCount >= 2
                        ? planSignature
                        : (signatureCounts.max(by: { $0.value < $1.value })?.key ?? planSignature)
                    if cycleFeedbackCount >= maxRepeatFeedbacks {
                        let ringSummary = await recentFrameDigestsSummary()
                        DiagnosticLog.warn(
                            "loop",
                            "step=\(step) 计划签名在最近几步里反复出现（\(planSignature)）且已反馈 \(cycleFeedbackCount) 次，停止避免循环 ring=[\(ringSummary)]"
                        )
                        return await finish(
                            runID: runID,
                            status: .failed(message: "模型在最近几步里不断重复同一计划（\(planSignature)），操作没有带来实质进展，已停止以免空转。请核对当前画面确认任务是否已完成或是否被弹窗挡住，再重新下达指令。"),
                            profile: profile,
                            startedAt: startedAt,
                            steps: steps,
                            planCount: planCount,
                            executedCount: executedCount,
                            onEvent: onEvent
                        )
                    }
                    cycleFeedbackCount += 1
                    let targetHint = Self.tapTargetHint(
                        plan: plan,
                        referencedElements: referencedElements,
                        windowElements: windowElements
                    )
                    let repeatedHint = priorSameCount >= 2 ? "\(planSignature)\(targetHint)" : repeatedSignature
                    let feedback = "最近几步里已经多次执行过同一组操作（反复执行：\(repeatedHint)），系统已跳过这次执行（第 \(cycleFeedbackCount)/\(maxRepeatFeedbacks) 次提醒）。请先确认任务是否其实已经完成（例如待办/文件已创建），或当前界面是否被弹窗、对话框挡住；若还未完成，请换一种完全不同的方法（例如改用元素清单里的 tap_element 点击当前可见的输入框或按钮，或改用菜单/键盘路径），不要再重复同一操作。"
                    history.append(StepHistory(step: step, actions: [feedback]))
                    DiagnosticLog.warn(
                        "loop",
                        "step=\(step) 循环重试计划先反馈并跳过执行（\(cycleFeedbackCount)/\(maxRepeatFeedbacks)）signature=\(planSignature) target=\(targetHint) digest=\(frameDigest)"
                    )
                    await trace.append(TraceRecord(
                        runID: runID,
                        kind: .phase,
                        step: step,
                        detail: "cycle_skipped feedback=\(cycleFeedbackCount)"
                    ))
                    await onEvent(.phase(.observingResult(step: step)))
                    continue runLoop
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
            /// 本步里通过 AXPress/AXFocus 直接触发的点击（不是真实指针点击）：界面无变化时要给出更明确的反馈。
            var executedAXTapSummaries: [String] = []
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
                    // 等待确认期间收到最新语音：不是用户拒绝，按最新指令重新规划。
                    if let change = consumePendingSteering(step: step) {
                        await announceSteering(change, runID: runID, onEvent: onEvent)
                        continue runLoop
                    }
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
                        // 等待确认期间收到最新语音：不是用户拒绝，按最新指令重新规划。
                        if let change = consumePendingSteering(step: step) {
                            await announceSteering(change, runID: runID, onEvent: onEvent)
                            continue runLoop
                        }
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
                        repeatFeedbackCount = 0
                        if lastExecutedPlanSignature == planSignature {
                            samePlanStreak += 1
                        } else {
                            samePlanStreak = 1
                        }
                        lastExecutedFrameDigest = frameDigest
                        lastExecutedFrame = frame
                        lastExecutedPlanSignature = planSignature
                        noteExecutedPlan(planSignature)
                        await onEvent(.phase(.observingResult(step: step)))
                        continue runLoop
                    }
                }

                guard isActive(runEpoch) else {
                    return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                }

                await onEvent(.phase(.executing(step: step, index: index, total: actions.count)))
                let actionStarted = Self.uptime()
                let actionOutcome: ActionOutcome
                do {
                    actionOutcome = try await executor.execute(action, using: frame, dryRun: options.dryRun)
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
                    var failureFeedback = "失败(\(index)/\(actions.count))：\(action.displaySummary) — \(Self.logSafe(failureMessage, limit: 180))"
                    if let actionError = error as? ActionExecutionError, case .typeTargetNotFocused = actionError {
                        consecutiveFocusFailures += 1
                        if let hint = Self.focusFailureHint(
                            windowElements: windowElements,
                            failureCount: consecutiveFocusFailures
                        ) {
                            failureFeedback += " \(hint)"
                        }
                    } else {
                        consecutiveFocusFailures = 0
                    }
                    var recorded = executedThisPlan.map(\.displaySummary)
                    recorded.append(failureFeedback)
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
                        repeatFeedbackCount = 0
                    }
                    lastExecutedFrameDigest = frameDigest
                    lastExecutedFrame = frame
                    lastExecutedPlanSignature = planSignature
                    noteExecutedPlan(planSignature)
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

                // 动作已经发出、但执行器确认它不会生效（例如目标控件处于禁用状态）：不记为成功、不再执行后续动作，
                // 把“未生效”与目标描述作为可恢复反馈交给模型换方法。
                if let noEffectReason = actionOutcome.noEffectReason, !options.dryRun {
                    DiagnosticLog.warn(
                        "act",
                        "step=\(step) index=\(index)/\(actions.count) \(action.displaySummary) 未生效：\(noEffectReason)"
                    )
                    await trace.append(TraceRecord(
                        runID: runID,
                        kind: .action,
                        step: step,
                        detail: "index=\(index) \(action.displaySummary) result=no_effect",
                        durationMs: Self.milliseconds(since: actionStarted)
                    ))
                    consecutiveFailureSteps += 1
                    var recorded = executedThisPlan.map(\.displaySummary)
                    let targetSuffix = actionOutcome.targetDescription.map { "（目标 \($0)）" } ?? ""
                    recorded.append("未生效(\(index)/\(actions.count))：\(action.displaySummary)\(targetSuffix) — \(Self.logSafe(noEffectReason, limit: 180))")
                    history.append(StepHistory(step: step, actions: recorded))
                    if consecutiveFailureSteps >= maxConsecutiveFailureSteps {
                        return await finish(
                            runID: runID,
                            status: .failed(message: "连续 \(consecutiveFailureSteps) 步动作执行失败，最后错误：\(noEffectReason)"),
                            profile: profile,
                            startedAt: startedAt,
                            steps: steps,
                            planCount: planCount,
                            executedCount: executedCount,
                            onEvent: onEvent
                        )
                    }
                    if lastExecutedPlanSignature == planSignature {
                        samePlanStreak += 1
                    } else {
                        samePlanStreak = 1
                        repeatFeedbackSignature = nil
                        repeatFeedbackCount = 0
                    }
                    lastExecutedFrameDigest = frameDigest
                    lastExecutedFrame = frame
                    lastExecutedPlanSignature = planSignature
                    noteExecutedPlan(planSignature)
                    await onEvent(.phase(.observingResult(step: step)))
                    continue runLoop
                }

                consecutiveFailureSteps = 0
                if case .type = action {
                    consecutiveFocusFailures = 0
                }
                executedCount += 1
                executedThisPlan.append(action)
                if actionOutcome.viaAccessibilityAction {
                    executedAXTapSummaries.append(action.displaySummary)
                }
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
                // 动作执行期间收到最新语音：这份计划已基于旧指令，不再执行剩余动作，交给下一轮按最新指令重规划。
                if pendingSteering != nil { break }
            }

            consecutiveFailureSteps = 0
            history.append(StepHistory(step: step, executed: executedThisPlan))
            if let change = consumePendingSteering(step: step) {
                await announceSteering(change, runID: runID, onEvent: onEvent)
                continue runLoop
            }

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
            // 通过辅助功能直接触发却没让界面发生变化：很可能是该入口不生效（或控件只是摆设），
            // 明确告诉模型换控件/换方式，而不是让它围着同一个位置打转。
            let axTapHint: String
            if executedAXTapSummaries.isEmpty {
                axTapHint = ""
            } else {
                axTapHint = "；这次点击「\(executedAXTapSummaries.joined(separator: "、"))」由辅助功能直接触发（AXPress/AXFocus），界面没有随之出现明显变化，说明该入口可能不生效或点中的不是目标控件：下一步请换一个控件，或改用菜单/键盘等其它路径，不要重复点击同一位置"
            }
            var executionObservationNote: String?
            if !executedThisPlan.isEmpty, !options.dryRun {
                let settled = await settle(after: frame, options: options)
                guard isActive(runEpoch) else {
                    return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                }
                switch settled {
                case .changed(let changed):
                    prefetchedFrame = changed
                    if mutatingExecuted {
                        lastActionScreenChange = true
                        if let difference = FrameChangeAnalyzer.analyze(from: frame.imageData, to: changed.imageData),
                           !difference.isSubstantive {
                            executionObservationNote = "系统观察：动作执行后画面只有细微变化（变化面积约 \(difference.percentText)），操作可能没有生效\(axTapHint)；如果下一步界面仍不符合预期，请换一种方法，不要重复同一操作。"
                        }
                    }
                case .unchanged:
                    if mutatingExecuted {
                        lastActionScreenChange = false
                        executionObservationNote = "系统观察：动作执行后画面没有任何可见变化，操作可能没有生效（目标可能未聚焦、被遮挡或不可点击）\(axTapHint)；请换一种方法，不要重复同一操作。"
                    }
                case .unsupported:
                    if mutatingExecuted { lastActionScreenChange = nil }
                }
            }
            if let executionObservationNote, !history.isEmpty {
                let previous = history[history.count - 1]
                history[history.count - 1] = StepHistory(
                    step: previous.step,
                    actions: previous.actions + [executionObservationNote]
                )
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
                        instruction: effectiveInstruction,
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

            // 下一步据此判断是否有进展：画面按“执行前那一帧”的指纹与实质变化比较，计划按脱敏摘要比较。
            if lastExecutedPlanSignature == planSignature {
                samePlanStreak += 1
            } else {
                samePlanStreak = 1
                repeatFeedbackSignature = nil
                repeatFeedbackCount = 0
            }
            lastExecutedFrameDigest = frameDigest
            lastExecutedFrame = frame
            lastExecutedPlanSignature = planSignature
            noteExecutedPlan(planSignature)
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

    /// 转向生效后写日志/trace 并通知界面刷新（指令已更新）。
    private func announceSteering(
        _ change: SteeringChange,
        runID: String,
        onEvent: @escaping @Sendable (RunEvent) async -> Void
    ) async {
        DiagnosticLog.info(
            "loop",
            "step=\(change.step) 指令已更新（运行中转向）：chars=\(change.previous.count)→\(change.next.count) next=\"\(Self.logSafe(change.next, limit: 120))\""
        )
        await trace.append(TraceRecord(
            runID: runID,
            kind: .phase,
            step: change.step,
            detail: "steer instruction_updated"
        ))
        await onEvent(.phase(.observingResult(step: change.step)))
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

    /// 计划签名：既包含动作本身，也包含坐标点击命中的控件身份（角色/文字/坐标）与对话框上下文，
    /// 这样“换一个真正不同的控件”不会被误判为重复计划，而“对同一个控件重复同一动作”能被识别。
    private static func planSignature(
        plan: ProposedPlan,
        referencedElements: [Int: AXElementSummary],
        windowElements: [AXElementSummary]
    ) -> String {
        var parts: [String] = []
        for (index, action) in plan.actions.enumerated() {
            if action == .done || action.isNeedUser { continue }
            switch action {
            case .tap(let x, let y, _, _):
                let base = action.displaySummary
                if let element = referencedElements[index]
                    ?? ElementTargeting.nearestElement(x: x, y: y, in: windowElements) {
                    parts.append("\(base)→\(elementToken(element))")
                } else {
                    parts.append(base)
                }
            default:
                parts.append(action.displaySummary)
            }
        }
        if parts.isEmpty {
            return plan.isDone ? "done" : "-"
        }
        return parts.joined(separator: " | ")
    }

    /// 重复计划反馈里补充“上次点的是哪个控件、坐标在哪”，让模型能明确换目标。
    private static func tapTargetHint(
        plan: ProposedPlan,
        referencedElements: [Int: AXElementSummary],
        windowElements: [AXElementSummary]
    ) -> String {
        var targets: [String] = []
        for (index, action) in plan.actions.enumerated() {
            guard case .tap(let x, let y, _, _) = action else { continue }
            let point = "(\(Int(x.rounded())), \(Int(y.rounded())))"
            if let element = referencedElements[index]
                ?? ElementTargeting.nearestElement(x: x, y: y, in: windowElements) {
                targets.append("\(elementToken(element))@\(point)")
            } else {
                targets.append("@\(point)")
            }
        }
        guard !targets.isEmpty else { return "" }
        return "，上次点击目标：\(targets.joined(separator: "、"))"
    }

    /// 输入因焦点不在可输入控件上失败时的升级提示：列出当前窗口清单里的输入控件，
    /// 连续失败次数越多，提示越明确地要求先单独用 tap_element 聚焦再输入。
    private static func focusFailureHint(
        windowElements: [AXElementSummary],
        failureCount: Int
    ) -> String? {
        let inputs = windowElements.enumerated().filter { $0.element.isTextInput }
        let listed = inputs.prefix(5).map { offset, element in
            "#\(offset + 1) \(elementToken(element))"
        }.joined(separator: "、")
        let editableItems = windowElements.enumerated().filter { $0.element.isEditableItem }
        let editableList = editableItems.prefix(4).map { offset, element in
            "#\(offset + 1) \(elementToken(element))"
        }.joined(separator: "、")
        let editSuffix: String
        if editableItems.isEmpty {
            editSuffix = ""
        } else {
            editSuffix = "；如果目标是修改已有条目/标题，请对元素清单里的「条目名称」控件（\(editableList)）用 tap_element 且 count=2 双击进入编辑，再在下一步 type，不要直接对列表行 type"
        }
        if inputs.isEmpty {
            if !editableItems.isEmpty {
                let repeatNote = failureCount >= 2 ? "（已连续 \(failureCount) 次输入因焦点不对失败）" : ""
                return "输入没有生效：当前窗口清单里没有空白输入控件，目标很可能是已有条目标题\(repeatNote)。如果要改的是已有条目/标题，请对元素清单里的「条目名称」控件（\(editableList)）用 tap_element 且 count=2 双击进入编辑，再在下一步 type；不要直接对列表行/条目 type，也不要重复点添加按钮。"
            }
            let base = failureCount >= 2
                ? "已连续 \(failureCount) 次输入因焦点不对失败：当前窗口清单里没有识别到可输入控件，不要继续直接 type；请先点击输入框所在位置（可先按 Esc/关闭遮挡弹窗），观察出现光标后再输入。"
                : "如果输入框没有获得焦点，请先单独点击输入框使光标出现，再在下一步输入。"
            return base
        }
        if failureCount >= 2 {
            return "已连续 \(failureCount) 次输入因焦点不对失败，不要再次直接 type：请把计划改为先在单独一步用 tap_element 点击输入控件（\(listed)），观察出现光标后再输入；不要用坐标盲点或用 Tab 猜焦点。" + editSuffix
        }
        return "请先用 tap_element 点击元素清单里的输入控件使其获得焦点（例如 \(listed)），确认出现光标后再输入。" + editSuffix
    }

    /// 元素在签名/反馈里的简短标识：`[AXTextField「搜索」]`。
    private static func elementToken(_ element: AXElementSummary) -> String {
        if element.label.isEmpty {
            return "[\(element.role)]"
        }
        return "[\(element.role)「\(logSafe(element.label, limit: 20))」]"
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
