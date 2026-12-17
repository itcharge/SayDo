import Foundation

public struct RunOptions: Sendable, Equatable {
    public let mode: RunMode
    public let maxSteps: Int
    public let dryRun: Bool
    /// 模型请求用户手动处理（登录/验证）后，等待画面变化的最长时间。
    public let needUserWaitMs: Int
    /// 等待用户处理期间两次截图检查的间隔。
    public let needUserPollMs: Int

    public init(
        mode: RunMode = .auto,
        maxSteps: Int = 40,
        dryRun: Bool = false,
        needUserWaitMs: Int = 60_000,
        needUserPollMs: Int = 1_000
    ) {
        self.mode = mode
        self.maxSteps = max(1, min(60, maxSteps))
        self.dryRun = dryRun
        self.needUserWaitMs = max(0, min(300_000, needUserWaitMs))
        self.needUserPollMs = max(1, needUserPollMs)
    }
}

public struct PlanPresentation: Sendable, Equatable {
    public let step: Int
    public let plan: ProposedPlan
    public let review: PolicyReview

    public init(step: Int, plan: ProposedPlan, review: PolicyReview) {
        self.step = step
        self.plan = plan
        self.review = review
    }

    public var executableSummaries: [String] {
        review.actions
            .filter { $0.action != .done && !$0.action.isNeedUser }
            .map { $0.action.displaySummary }
    }

    public var approvalSummaries: [String] {
        review.actions
            .filter { $0.action != .done && !$0.action.isNeedUser }
            .map { $0.action.displaySummary }
    }

    /// 审批卡片展示的本地事实摘要：只由策略层的本地判定生成（敏感目标 + 风险级别），
    /// 不回显模型写的 note，避免屏幕注入内容借审批文案误导用户。
    public var localFactLine: String {
        let actionable = review.actions.filter { $0.action != .done && !$0.action.isNeedUser }
        let labels = actionable.compactMap { item -> String? in
            guard item.impact != .none, let label = item.impactLabel, !label.isEmpty else { return nil }
            return "「\(label)」"
        }
        var parts: [String] = []
        if labels.isEmpty {
            parts.append("本地未识别到敏感控件")
        } else {
            parts.append("本地识别到敏感目标：\(labels.joined(separator: "、"))")
        }
        parts.append("风险按本地规则评为 \(review.maxRisk.title)")
        return parts.joined(separator: "；")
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
    /// 审批绑定的现场信息（前台应用 + 目标落点 + 提案帧序号）；未注入审批守卫时为 nil。
    public let binding: ApprovalBinding?

    public init(
        runID: String,
        step: Int,
        presentation: PlanPresentation,
        binding: ApprovalBinding? = nil
    ) {
        self.runID = runID
        self.step = step
        self.presentation = presentation
        self.binding = binding
    }
}

public struct ApprovalDecision: Sendable, Equatable {
    public let isAllowed: Bool
    /// 用户点击「允许」瞬间观察到的前台应用（在 SayDo 切回目标应用之前捕获）；nil 表示未观测。
    public let observedFrontmostBundleID: String?

    public init(isAllowed: Bool, observedFrontmostBundleID: String? = nil) {
        self.isAllowed = isAllowed
        self.observedFrontmostBundleID = observedFrontmostBundleID
    }

    public static let allowOnce = ApprovalDecision(isAllowed: true)
    public static let deny = ApprovalDecision(isAllowed: false)

    public static func allowing(frontmostBundleID: String?) -> ApprovalDecision {
        ApprovalDecision(isAllowed: true, observedFrontmostBundleID: frontmostBundleID)
    }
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
    /// 动作执行后的效果验证器；为 nil 时不验证（旧行为，单测默认）。
    private let verifier: (any PostActionVerifying)?
    /// 审批绑定与批准后复核；为 nil 时不复核（旧行为，单测默认）。
    private let approvalGuard: (any ApprovalGuarding)?
    /// 前台应用来源，用于本地影响评估的应用类别语义（聊天/邮件/终端/文件）。
    private let appProvider: (any FrontmostAppProviding)?
    private var epoch: UInt64 = 0

    public init(
        frameSource: any FrameProviding,
        executor: any ActionExecuting,
        policy: PolicyEngine = PolicyEngine(),
        trace: any TraceSink = NullTraceSink(),
        elementProvider: (any WindowElementProviding)? = nil,
        verifier: (any PostActionVerifying)? = nil,
        approvalGuard: (any ApprovalGuarding)? = nil,
        appProvider: (any FrontmostAppProviding)? = nil
    ) {
        self.frameSource = frameSource
        self.executor = executor
        self.policy = policy
        self.trace = trace
        self.elementProvider = elementProvider
        self.verifier = verifier
        self.approvalGuard = approvalGuard
        self.appProvider = appProvider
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
        /// 连续「执行后目标区域无可见变化」的动作数；达到上限才停止，避免一次误判就杀掉任务。
        var unverifiedStreak = 0
        let maxUnverifiedStreak = 3
        // 动作执行后稍等界面稳定（对话框弹出/切换动画、应用切换）再采下一帧，避免截到过渡状态。
        let postActionSettleNanos: UInt64 = 220_000_000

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

            // 2. 规划
            let planStarted = Self.uptime()
            await onEvent(.phase(.planning(step: step)))
            // 读取当前前台窗口的可交互元素（精确坐标），作为模型定位输入框/按钮的依据，避免靠截图估坐标点偏。
            let windowElements: [AXElementSummary]
            if let elementProvider {
                windowElements = await elementProvider.elements(using: frame.geometry)
                DiagnosticLog.debug("capture", "step=\(step) windowElements=\(windowElements.count)")
            } else {
                windowElements = []
            }
            let plannerResult: PlannerResult
            do {
                plannerResult = try await planner.plan(
                    instruction: trimmedInstruction,
                    frame: frame,
                    history: history,
                    profile: profile,
                    windowElements: windowElements,
                    priorContext: priorContext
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

            // 3. 原生策略
            let plan = plannerResult.plan
            let executableActions = plan.executableActions
            let planSignature = executableActions.map { $0.displaySummary }.joined(separator: " | ")
            let policyContext = PolicyContext(
                appBundleID: await appProvider?.frontmostBundleID(),
                appName: await appProvider?.frontmostAppName(),
                elements: windowElements
            )
            let review = policy.review(
                plan: plan,
                instruction: trimmedInstruction,
                requestedMode: options.mode,
                context: policyContext
            )
            let presentation = PlanPresentation(step: step, plan: plan, review: review)
            await trace.append(TraceRecord(
                runID: runID,
                kind: .plan,
                step: step,
                detail: "actions=\(executableActions.count) risk=\(review.maxRisk.rawValue) approval=\(review.requiresApproval) allowed=\(review.isAllowed) downgraded=\(review.effectiveMode != options.mode) tokens=\(plannerResult.usage?.totalTokens ?? 0) plan=[\(planSignature)]",
                durationMs: Self.rounded(plannerResult.modelLatencyMs)
            ))
            DiagnosticLog.info(
                "plan",
                "step=\(step) latency=\(Self.rounded(plannerResult.modelLatencyMs))ms tokens=\(plannerResult.usage?.totalTokens ?? 0) done=\(plan.isDone) risk=\(review.maxRisk.rawValue) declaredRisk=\(plan.risk.rawValue) taskRisk=\(review.taskRisk.rawValue) approval=\(review.requiresApproval) allowed=\(review.isAllowed) actions=[\(planSignature)] note=\"\(Self.logSafe(plan.note))\" summary=\"\(Self.logSafe(plan.summary ?? ""))\""
            )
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
                while Self.uptime() < waitDeadline {
                    try? await Task.sleep(nanoseconds: UInt64(options.needUserPollMs) * 1_000_000)
                    if !isActive(runEpoch) || Self.cancellationRequested() {
                        return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                    }
                    guard let polled = try? await frameSource.capture() else { continue }
                    let polledDigest = FrameFingerprint.digest(of: polled.imageData)
                    if polledDigest != frameDigest {
                        resumed = true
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
                if !options.dryRun {
                    try? await Task.sleep(nanoseconds: postActionSettleNanos)
                }
                await onEvent(.phase(.observingResult(step: step)))
                continue runLoop
            }

            // 防止空转：不重复询问/执行相同的计划；画面连续无变化也会停止。
            if !plan.isDone, !executableActions.isEmpty {
                if let lastSignature = lastExecutedPlanSignature, planSignature == lastSignature {
                    if screenUnchanged {
                        DiagnosticLog.warn(
                            "loop",
                            "step=\(step) 画面 digest=\(frameDigest) 未变化且计划与上一步相同（\(planSignature)），停止避免重复确认"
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
                    if samePlanStreak >= maxSamePlanStreak {
                        DiagnosticLog.warn(
                            "loop",
                            "step=\(step) 计划与上一步相同（\(planSignature)）已连续执行 \(samePlanStreak) 次，停止避免反复确认；digest=\(frameDigest) 与上一步不同但画面可能只有细微变化"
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
                }
                // 旧的整体画面 digest 守卫只在没有动作验证器时兜底；有验证器时由「连续无可见变化」判定接管，
                // 避免整屏哈希（时钟/光标闪烁即变化）既误判又误杀。
                if verifier == nil, unchangedStreak >= maxUnchangedSteps {
                    DiagnosticLog.warn(
                        "loop",
                        "step=\(step) 画面连续 \(unchangedStreak) 步未变化 digest=\(frameDigest)，停止避免空转"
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

            // 控件编号引用解析：用本步采集到的元素清单把 target 编号解析成真实归一化坐标。
            // 必须在请求审批前完成：审批绑定的目标落点要用解析后的真实坐标，否则 tapTarget 取不到落点。
            var concreteActions: [PlannedAction] = []
            var unresolvedReasons: [Int: String] = [:]
            for (offset, action) in executableActions.enumerated() {
                if case .tapTarget(let targetIndex, let button, let count) = action {
                    let position = targetIndex - 1
                    if windowElements.indices.contains(position) {
                        let element = windowElements[position]
                        concreteActions.append(.tap(
                            x: Double(element.normalizedX),
                            y: Double(element.normalizedY),
                            button: button,
                            count: count
                        ))
                    } else {
                        concreteActions.append(action)
                        unresolvedReasons[offset] = "控件编号 #\(targetIndex) 不存在（当前窗口清单共 \(windowElements.count) 项）"
                    }
                } else {
                    concreteActions.append(action)
                }
            }

            // 4. 需要时请求用户确认（批准绑定当前计划与本次运行）
            var executionFrame = frame
            if review.requiresApproval {
                await onEvent(.phase(.awaitingApproval(step: step)))
                let approvalStarted = Self.uptime()
                // 提案时记录现场：前台应用 + 目标落点，供批准后复核。
                let binding = await approvalGuard?.snapshot(for: frame, actions: concreteActions)
                let request = ApprovalRequest(runID: runID, step: step, presentation: presentation, binding: binding)
                DiagnosticLog.info("approval", "step=\(step) 等待用户确认 actions=[\(planSignature)]")
                let decision = await approver.requestApproval(request)
                let approvalDuration = Self.milliseconds(since: approvalStarted)
                DiagnosticLog.info("approval", "step=\(step) decision=\(decision.isAllowed ? "allowOnce" : "deny") waitMs=\(approvalDuration)")
                await trace.append(TraceRecord(
                    runID: runID,
                    kind: .approval,
                    step: step,
                    detail: decision.isAllowed ? "decision=allowOnce" : "decision=deny",
                    durationMs: approvalDuration
                ))
                guard isActive(runEpoch) else {
                    return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                }
                guard decision.isAllowed else {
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
                }

                // 批准后、执行前复核现场：用户允许的是「提案时看到的那份画面」，
                // 等待期间前台应用被切走或目标区域已变化时，计划作废并让模型重新观察，绝不照旧坐标点击。
                if let approvalGuard, let binding {
                    // 用户点「允许」瞬间的前台应用（切回目标应用之前捕获）若已与提案不同，
                    // 说明审批期间用户切走了应用：直接作废，不依赖切回目标应用后的复核。
                    let recheck: ApprovalRecheckOutcome
                    if let observed = decision.observedFrontmostBundleID,
                       let expected = binding.frontmostBundleID,
                       observed != expected {
                        recheck = .invalidated(reason: "审批等待期间前台应用已从 \(expected) 切换到 \(observed)")
                    } else {
                        recheck = await approvalGuard.recheck(binding: binding, before: frame)
                    }
                    switch recheck {
                    case .proceed(let updated):
                        await trace.append(TraceRecord(
                            runID: runID,
                            kind: .approval,
                            step: step,
                            detail: updated == nil ? "recheck=ok" : "recheck=ok freshFrame=\(updated?.sequence ?? 0)"
                        ))
                        if let updated {
                            executionFrame = updated
                        }
                    case .invalidated(let reason):
                        DiagnosticLog.warn(
                            "approval",
                            "step=\(step) 批准后复核未通过：\(Self.logSafe(reason))，本计划作废并重新规划"
                        )
                        await trace.append(TraceRecord(
                            runID: runID,
                            kind: .approval,
                            step: step,
                            detail: "recheck=invalidated"
                        ))
                        history.append(StepHistory(step: step, actions: [
                            "用户已允许上一步计划，但审批等待期间现场已变化：\(reason)。该计划已作废，没有执行任何动作；请重新观察当前画面后再决定下一步。",
                        ]))
                        lastExecutedPlanSignature = nil
                        samePlanStreak = 0
                        unchangedStreak = 0
                        await onEvent(.phase(.observingResult(step: step)))
                        continue runLoop
                    }
                }
            }

            // 5. 执行（串行；每个动作前再次确认 epoch）
            let actions = executableActions
            if actions.isEmpty {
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

            var executedThisPlan: [PlannedAction] = []
            /// 同一计划里每个动作的验证基线：动作生效后更新为验证时采到的最新帧，
            /// 这样后续动作只对「自己带来的变化」负责。
            var verificationBaseline = executionFrame
            for (offset, action) in actions.enumerated() {
                guard isActive(runEpoch) else {
                    return await cancelled(runID: runID, profile: profile, startedAt: startedAt, steps: steps, planCount: planCount, executedCount: executedCount, onEvent: onEvent)
                }

                let index = offset + 1
                await onEvent(.phase(.executing(step: step, index: index, total: actions.count)))
                let actionStarted = Self.uptime()

                // 控件编号在当前清单里找不到：作为可恢复失败反馈给模型，不注入任何事件。
                if let reason = unresolvedReasons[offset] {
                    let failureMessage = "\(reason)。请从当前窗口元素清单里选择存在的编号，或改用 x/y 坐标点击。"
                    DiagnosticLog.warn("act", "step=\(step) index=\(index)/\(actions.count) \(action.displaySummary) 失败：\(failureMessage)")
                    await trace.append(TraceRecord(
                        runID: runID,
                        kind: .action,
                        step: step,
                        detail: "index=\(index) \(action.displaySummary) result=failed",
                        durationMs: 0
                    ))
                    consecutiveFailureSteps += 1
                    var recorded = executedThisPlan.map(\.displaySummary)
                    recorded.append("失败(\(index)/\(actions.count))：\(action.displaySummary) — \(failureMessage)")
                    history.append(StepHistory(step: step, actions: recorded))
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
                let concreteAction = concreteActions[offset]
                do {
                    try await executor.execute(concreteAction, using: executionFrame, dryRun: options.dryRun)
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
                    }
                    lastExecutedFrameDigest = frameDigest
                    lastExecutedPlanSignature = planSignature
                    if !options.dryRun {
                        try? await Task.sleep(nanoseconds: postActionSettleNanos)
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

                // 动作后验证：目标区域前后对比没有可见变化时，不再执行本计划剩余动作，
                // 而是把「执行了但没效果」反馈给模型换方法；连续多次无变化才停止。
                // 例外：点击文本输入控件本身可能没有任何可见变化（输入框已经聚焦、光标闪烁相位相同），
                // 真机上会导致同计划里紧随其后的「输入文本」被误跳过，因此这类点击不验证。
                let isTextInputTap: Bool = {
                    if case .tapTarget(let targetIndex, _, _) = action,
                       windowElements.indices.contains(targetIndex - 1) {
                        return windowElements[targetIndex - 1].isTextInput
                    }
                    return false
                }()
                if let verifier, !options.dryRun, !isTextInputTap {
                    let result = await verifier.verify(action: concreteAction, before: verificationBaseline)
                    if let observed = result.observed {
                        verificationBaseline = observed
                    }
                    if result.outcome == .unchanged {
                        unverifiedStreak += 1
                        let remaining = actions.count - index
                        DiagnosticLog.warn(
                            "verify",
                            "step=\(step) index=\(index)/\(actions.count) \(action.displaySummary) 执行后目标区域无可见变化，跳过剩余 \(remaining) 个动作（连续 \(unverifiedStreak)/\(maxUnverifiedStreak)）"
                        )
                        await trace.append(TraceRecord(
                            runID: runID,
                            kind: .action,
                            step: step,
                            detail: "index=\(index) \(action.displaySummary) result=unverified",
                            durationMs: Self.milliseconds(since: actionStarted)
                        ))
                        var recorded = executedThisPlan.map(\.displaySummary)
                        recorded.append("执行后没有可见变化：\(action.displaySummary)（目标区域前后对比未发现变化）")
                        if remaining > 0 {
                            recorded.append("本计划剩余 \(remaining) 个动作已跳过。请重新观察当前画面，换一种方式（换控件/换位置/先聚焦再输入），不要重复相同动作。")
                        } else {
                            recorded.append("请重新观察当前画面，换一种方式（换控件/换位置/先聚焦再输入），不要重复相同动作。")
                        }
                        history.append(StepHistory(step: step, actions: recorded))
                        if lastExecutedPlanSignature == planSignature {
                            samePlanStreak += 1
                        } else {
                            samePlanStreak = 1
                        }
                        lastExecutedFrameDigest = frameDigest
                        lastExecutedPlanSignature = planSignature
                        if unverifiedStreak >= maxUnverifiedStreak {
                            return await finish(
                                runID: runID,
                                status: .failed(message: "连续 \(unverifiedStreak) 个动作执行后界面没有任何可见变化，已停止以免空转。请确认目标应用有响应、辅助功能与屏幕录制权限正常，或换一种说法后重试。"),
                                profile: profile,
                                startedAt: startedAt,
                                steps: steps,
                                planCount: planCount,
                                executedCount: executedCount,
                                onEvent: onEvent
                            )
                        }
                        await onEvent(.phase(.observingResult(step: step)))
                        continue runLoop
                    }
                    unverifiedStreak = 0
                }
            }

            consecutiveFailureSteps = 0
            history.append(StepHistory(step: step, executed: executedThisPlan))

            if plan.isDone {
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

            // 下一步据此判断是否有进展：画面按“执行前那一帧”的指纹比较，计划按脱敏摘要比较。
            if lastExecutedPlanSignature == planSignature {
                samePlanStreak += 1
            } else {
                samePlanStreak = 1
            }
            lastExecutedFrameDigest = frameDigest
            lastExecutedPlanSignature = planSignature
            DiagnosticLog.debug("loop", "step=\(step) 已执行计划，samePlanStreak=\(samePlanStreak) unchangedStreak=\(unchangedStreak) digest=\(frameDigest)")
            if !options.dryRun {
                try? await Task.sleep(nanoseconds: postActionSettleNanos)
            }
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
