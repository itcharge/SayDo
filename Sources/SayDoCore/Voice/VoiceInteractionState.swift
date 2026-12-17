import Foundation

/// 点击进入持续聆听、流式稳定分句与收尾的纯状态机。
/// 不直接接触音频、定时器或 UI，所有时间由调用方以毫秒单调时钟传入，便于单测。
public struct VoiceInteractionState: Sendable {
    public private(set) var tuning: VoiceTuning

    private var currentPhase: VoiceCapturePhase = .idle
    private var listeningStartedAtMs: Int?
    private var lastKnownNowMs: Int = 0
    private var captureStarted = false
    private var startRequested = false
    private var finalDeadlineAtMs: Int?
    private var maxLimitReached = false
    private var reachedMaxSegments = false
    private var rawTranscript = ""
    private var consumedCanonical = ""
    private var pendingDraft = ""
    private var committedSegments: [String] = []
    private var candidate: BoundaryCandidate?
    private var prefixConflict = false
    /// 基于麦克风 PCM 能量的语音/静音边界检测（参考 OpenSkydive 的 SpeechBoundary）。
    private var boundary = SpeechBoundaryDetector()
    /// 最近一次识别文本发生变化的时间（毫秒），用于停顿提交前确认文本已稳定。
    private var lastTranscriptChangeAtMs: Int = 0
    /// 已经请求引擎对当前句收句，正在等待 `.phraseFinal`；期间不重复请求。
    private var awaitingPhraseFinal = false

    private struct BoundaryCandidate: Sendable, Equatable {
        let canonical: String
        var clean: String
        let firstSeenAtMs: Int
        var partialObservations: Int
    }

    private struct BoundaryMatch: Sendable, Equatable {
        let canonical: String
        let clean: String
    }

    public init(tuning: VoiceTuning = VoiceTuning()) {
        self.tuning = tuning
    }

    public var phase: VoiceCapturePhase { currentPhase }
    public var draft: String { pendingDraft }
    public var committed: [String] { committedSegments }

    public var snapshot: VoiceCaptureSnapshot {
        let elapsed: Int
        if currentPhase == .listening || currentPhase == .finalizing, let started = listeningStartedAtMs {
            elapsed = max(0, lastKnownNowMs - started)
        } else {
            elapsed = 0
        }
        return VoiceCaptureSnapshot(
            phase: currentPhase,
            draft: pendingDraft,
            committedSegments: committedSegments,
            elapsedMs: elapsed,
            hasPrefixConflict: prefixConflict,
            streamingEnabled: tuning.streamingEnabled
        )
    }

    public mutating func setStreamingEnabled(_ enabled: Bool) {
        guard phase == .idle else { return }
        tuning.streamingEnabled = enabled
    }

    /// 结束聆听后等待最终转写的时长可按引擎调整（例如 OpenAI 语音直连需要等整段音频请求返回）。
    public mutating func setFinalGraceMs(_ milliseconds: Int) {
        guard phase == .idle else { return }
        tuning.finalGraceMs = max(100, milliseconds)
    }

    /// 引擎是否支持「中途收句」：停顿后让识别器对当前一句输出最终结果并继续听下一句。
    /// 由控制器在采集启动后按引擎能力设置。
    public mutating func setPhraseFinalizationEnabled(_ enabled: Bool) {
        guard phase != .listening && phase != .finalizing else { return }
        tuning.phraseFinalizationEnabled = enabled
    }

    // MARK: - Events

    /// 点击语音按钮进入持续聆听：直接进入准备阶段并启动采集。
    public mutating func beginListening(nowMs: Int) -> [VoiceCaptureEffect] {
        var effects: [VoiceCaptureEffect] = []
        if currentPhase != .idle {
            if captureStarted || startRequested || currentPhase == .listening || currentPhase == .finalizing || currentPhase == .preparing {
                effects.append(.cancelCapture)
            }
            resetInternal()
        }
        lastKnownNowMs = nowMs
        currentPhase = .preparing
        startRequested = true
        return effects
    }

    /// 语音引擎已真正开始采集。
    public mutating func captureStarted(nowMs: Int) -> [VoiceCaptureEffect] {
        lastKnownNowMs = nowMs
        guard currentPhase == .preparing || currentPhase == .listening else {
            return []
        }
        captureStarted = true
        startRequested = true
        if currentPhase == .preparing {
            enterListening(nowMs: nowMs)
        }
        return []
    }

    public mutating func captureFailed(message: String, nowMs: Int) -> [VoiceCaptureEffect] {
        lastKnownNowMs = nowMs
        guard currentPhase != .idle else { return [] }
        let hadCommitted = !committedSegments.isEmpty
        resetInternal()
        return [.failed(message, hadCommittedSegments: hadCommitted)]
    }

    public mutating func partial(text: String, nowMs: Int) -> [VoiceCaptureEffect] {
        lastKnownNowMs = nowMs
        guard currentPhase == .listening else { return [] }
        let normalized = Self.normalizeTranscript(text)
        guard !normalized.isEmpty else { return [] }

        if normalized != rawTranscript {
            rawTranscript = normalized
            lastTranscriptChangeAtMs = nowMs
        } else {
            rawTranscript = normalized
        }

        let canonical = Self.canonicalText(normalized)
        let matchesConsumed = canonical.hasPrefix(consumedCanonical)
        prefixConflict = !matchesConsumed
        refreshDraft()

        guard !prefixConflict else {
            candidate = nil
            return []
        }
        guard tuning.streamingEnabled else {
            candidate = nil
            return []
        }

        guard let suffix = Self.rawSuffix(afterCanonicalCount: consumedCanonical.count, in: normalized) else {
            candidate = nil
            return []
        }
        if let match = Self.findBoundary(in: suffix, tuning: tuning) {
            if var existing = candidate, existing.canonical == match.canonical {
                existing.clean = match.clean
                existing.partialObservations += 1
                candidate = existing
            } else {
                candidate = BoundaryCandidate(
                    canonical: match.canonical,
                    clean: match.clean,
                    firstSeenAtMs: nowMs,
                    partialObservations: 1
                )
            }
        } else {
            candidate = nil
        }
        return evaluateCommit(nowMs: nowMs)
    }

    /// 送入一帧麦克风原始 RMS（约 25Hz），用于「说话停顿」断句。
    ///
    /// 参考 OpenSkydive（`SpeechBoundary.swift` / `Voice.swift`）：分句边界以音频里确实安静了为准，
    /// 而不是识别结果多久没更新。识别结果可能滞后或长时间没有新 partial，
    /// 只要麦克风能量确认用户停下来了、且识别文本已稳定，就把当前这一句提交给模型，
    /// 不用等结束聆听。
    public mutating func audioRMS(_ rms: Float, nowMs: Int) -> [VoiceCaptureEffect] {
        lastKnownNowMs = nowMs
        guard currentPhase == .listening, tuning.streamingEnabled else { return [] }
        let hadVoiced = boundary.hasVoiced
        boundary.observe(rms: rms, nowMs: nowMs)
        if !hadVoiced, boundary.hasVoiced {
            DiagnosticLog.debug(
                "voice",
                "speech onset noise=\(Int(boundary.noiseFloorDb))dB rms=\(String(format: "%.4f", rms))"
            )
        }
        return evaluateSilenceBoundary(nowMs: nowMs)
    }

    /// 引擎对当前一句给出的最终识别结果（停顿收句）。
    /// 只包含这一句的文本；提交后清空本句的转写对齐状态，后续 partial 属于新的一句。
    public mutating func phraseFinal(text: String, nowMs: Int) -> [VoiceCaptureEffect] {
        lastKnownNowMs = nowMs
        guard currentPhase == .listening || currentPhase == .finalizing else { return [] }
        awaitingPhraseFinal = false
        var effects: [VoiceCaptureEffect] = []
        let normalized = Self.normalizeTranscript(text)

        if currentPhase == .listening, !reachedMaxSegments, !normalized.isEmpty {
            let canonical = Self.canonicalText(normalized)
            let exactPrefix = canonical.hasPrefix(consumedCanonical)
            let consumedCount = exactPrefix
                ? consumedCanonical.count
                : Self.reconciledCommittedCount(committed: consumedCanonical, revised: canonical)
            let suffix = Self.rawSuffix(afterCanonicalCount: consumedCount, in: normalized) ?? ""
            let clauses: [String]
            if tuning.streamingEnabled {
                clauses = Self.coalesceShortTail(Self.splitClauses(suffix, tuning: tuning), tuning: tuning)
            } else {
                let whole = Self.cleanSegment(suffix)
                clauses = whole.isEmpty ? [] : [whole]
            }
            for clause in clauses {
                guard currentPhase == .listening else { break }
                let clauseCanonical = Self.canonicalText(clause)
                guard !clauseCanonical.isEmpty else { continue }
                effects.append(contentsOf: commit(canonical: clauseCanonical, clean: clause, nowMs: nowMs))
            }
        }

        // 新的一句由新的识别会话开始：清空本句的草稿与前后缀对齐状态。
        rawTranscript = ""
        consumedCanonical = ""
        pendingDraft = ""
        candidate = nil
        prefixConflict = false
        boundary.resetPhrase()
        lastTranscriptChangeAtMs = nowMs
        return effects
    }

    public mutating func final(text: String, nowMs: Int) -> [VoiceCaptureEffect] {
        lastKnownNowMs = nowMs
        guard currentPhase == .listening || currentPhase == .finalizing else { return [] }
        let wasListening = currentPhase == .listening
        let hadPendingDraft = !pendingDraft.isEmpty
        let normalized = Self.normalizeTranscript(text)
        let canonical = Self.canonicalText(normalized)

        var effects: [VoiceCaptureEffect] = []
        var notice: String?
        var timedOut = false

        if reachedMaxSegments {
            notice = "已达到最多 \(tuning.maxSegments) 段，后续语音未提交。"
        } else if !canonical.isEmpty {
            // 识别引擎的动态修正（如讯飞 wpgs）可能在 final 时改写已提交过的前缀字符（同音字、增删字）。
            // 已执行的步骤无法撤销，但也不该因此判冲突、停掉后续队列：把 final 前缀与已提交内容按最小编辑距离对齐，
            // 只把对齐点之后、尚未提交过的尾段补交，已提交的部分维持原样。
            let exactPrefix = canonical.hasPrefix(consumedCanonical)
            let consumedCount = exactPrefix
                ? consumedCanonical.count
                : Self.reconciledCommittedCount(committed: consumedCanonical, revised: canonical)
            if !exactPrefix {
                DiagnosticLog.info("voice", "final revised committed prefix consumed=\(consumedCanonical.count) aligned=\(consumedCount) final=\(canonical.count)")
            }
            let suffix = Self.rawSuffix(afterCanonicalCount: consumedCount, in: normalized) ?? ""
            // 边说边做开启时，按真实断句（标点/连接词）拆开收尾文本：即使边说边做没有提前提交，
            // 结束聆听后的最终转写也会按句读拆成多条分句依次送给模型，而不是整段或碎片。
            // 关闭边说边做时保持“整段提交”语义，把整句作为一个任务。
            let clauses: [String]
            if tuning.streamingEnabled {
                clauses = Self.coalesceShortTail(Self.splitClauses(suffix, tuning: tuning), tuning: tuning)
            } else {
                let whole = Self.cleanSegment(suffix)
                clauses = whole.isEmpty ? [] : [whole]
            }
            if !clauses.isEmpty {
                for clause in clauses {
                    committedSegments.append(clause)
                    effects.append(.commitSegment(clause))
                }
                consumedCanonical = canonical
                pendingDraft = ""
            }
        }

        if committedSegments.isEmpty {
            notice = "没听清，请再点击语音按钮说话。"
            timedOut = true
        } else if canonical.isEmpty, !reachedMaxSegments, hadPendingDraft {
            // 只有最后一句确实有未确认的草稿时才提示；如果用户说完一句停顿后已收句成功、
            // 之后没再说话就结束聆听（尾句为空），属于正常完成，不弹“没听清”。
            notice = "最后一段没听清，已提交前面的内容。"
            timedOut = true
        }

        if wasListening { effects.append(.finishCapture) }
        resetInternal()
        effects.append(.captureEnded(notice: notice, timedOut: timedOut))
        return effects
    }

    /// 点击式持续聆听的「结束聆听并等待最终转写」入口：用于没有中途自动收尾的引擎
    /// （OpenAI 语音直连，或关闭了边说边做）。取消请走 `cancel(nowMs:)`。
    public mutating func finishListening(nowMs: Int) -> [VoiceCaptureEffect] {
        lastKnownNowMs = nowMs
        guard currentPhase == .listening else { return [] }
        currentPhase = .finalizing
        finalDeadlineAtMs = nowMs + tuning.finalGraceMs
        return [.finishCapture]
    }

    public mutating func tick(nowMs: Int) -> [VoiceCaptureEffect] {
        lastKnownNowMs = nowMs
        switch currentPhase {
        case .idle:
            return []

        case .preparing:
            return []

        case .listening:
            var effects = evaluateCommit(nowMs: nowMs)
            guard currentPhase == .listening else { return effects }
            effects.append(contentsOf: evaluateSilenceBoundary(nowMs: nowMs))
            guard currentPhase == .listening else { return effects }
            if let started = listeningStartedAtMs, nowMs - started >= tuning.maxListeningMs {
                maxLimitReached = true
                currentPhase = .finalizing
                finalDeadlineAtMs = nowMs + tuning.finalGraceMs
                effects.append(.finishCapture)
            }
            return effects

        case .finalizing:
            guard let deadline = finalDeadlineAtMs, nowMs >= deadline else { return [] }
            let hadCommitted = !committedSegments.isEmpty
            let reachedLimit = maxLimitReached || reachedMaxSegments
            var notice: String?
            if reachedLimit {
                notice = reachedMaxSegments
                    ? "已达到最多 \(tuning.maxSegments) 段，后续语音未提交。"
                    : "已到最长聆听时间，最后一段未确认，未提交。"
            } else if hadCommitted {
                notice = "最后一段没听清，已提交前面的内容。"
            } else {
                notice = "没听清，请再点击语音按钮说话。"
            }
            resetInternal()
            return [.captureEnded(notice: notice, timedOut: true)]
        }
    }

    public mutating func cancel(nowMs: Int) -> [VoiceCaptureEffect] {
        lastKnownNowMs = nowMs
        guard currentPhase != .idle else { return [] }
        let hadCapture = captureStarted || startRequested || currentPhase == .preparing || currentPhase == .listening || currentPhase == .finalizing
        resetInternal()
        var effects: [VoiceCaptureEffect] = []
        if hadCapture { effects.append(.cancelCapture) }
        effects.append(.cancelled)
        return effects
    }

    public mutating func reset() {
        resetInternal()
    }

    // MARK: - Internal transitions

    private mutating func enterListening(nowMs: Int) {
        currentPhase = .listening
        listeningStartedAtMs = nowMs
        startRequested = true
        lastTranscriptChangeAtMs = nowMs
        boundary.resetPhrase()
    }

    private mutating func resetInternal() {
        currentPhase = .idle
        listeningStartedAtMs = nil
        lastKnownNowMs = 0
        captureStarted = false
        startRequested = false
        finalDeadlineAtMs = nil
        maxLimitReached = false
        reachedMaxSegments = false
        rawTranscript = ""
        consumedCanonical = ""
        pendingDraft = ""
        committedSegments = []
        candidate = nil
        prefixConflict = false
        awaitingPhraseFinal = false
        boundary.resetPhrase()
        lastTranscriptChangeAtMs = 0
    }

    private mutating func evaluateCommit(nowMs: Int) -> [VoiceCaptureEffect] {
        guard currentPhase == .listening, tuning.streamingEnabled, !prefixConflict else { return [] }
        // 引擎支持中途收句时，分句完全由「音频停顿 → 识别器最终结果」决定，
        // 不再根据 partial 里的标点/连接词猜测断句（partial 可能滞后、被动态修正）。
        guard !tuning.phraseFinalizationEnabled else { return [] }
        // 只在识别结果出现明确的断句边界（标点或连接词）时才边说边做地提交。
        // 识别引擎中途停顿（partial 几百毫秒不更新）并不代表用户说完了，
        // 不能按静默时长切句，否则一句话会被切成「搜索凡人」「修仙传」这类碎片。
        if let existing = candidate,
           existing.partialObservations >= tuning.stablePartialCount,
           nowMs - existing.firstSeenAtMs >= tuning.stableMs,
           existing.canonical.count >= tuning.minSegmentChars,
           !existing.clean.isEmpty {
            return commit(canonical: existing.canonical, clean: existing.clean, nowMs: nowMs)
        }
        return []
    }

    /// 麦克风安静到句间停顿阈值：请引擎收句（或对不支持收句的引擎退回到按 partial 提交）。
    private mutating func evaluateSilenceBoundary(nowMs: Int) -> [VoiceCaptureEffect] {
        guard currentPhase == .listening, tuning.streamingEnabled, !prefixConflict else { return [] }
        guard boundary.quiet(at: nowMs, atLeast: tuning.silenceBoundaryMs) else { return [] }
        // 还没有任何识别文本时（例如环境噪声触发了假起点）不请求收句，等真正收到文字再判定；
        // 同时要求文本已经稳定，避免迟到的 partial 刚出现就撞上旧静音计时，把正在说的话提前收句。
        guard !rawTranscript.isEmpty else { return [] }
        guard nowMs - lastTranscriptChangeAtMs >= tuning.textStableMs else { return [] }
        if tuning.phraseFinalizationEnabled {
            guard !awaitingPhraseFinal else { return [] }
            awaitingPhraseFinal = true
            let quiet = boundary.quietMs(at: nowMs) ?? 0
            DiagnosticLog.info(
                "voice",
                "silence boundary flush quiet=\(quiet)ms noise=\(Int(boundary.noiseFloorDb))dB transcriptChars=\(rawTranscript.count)"
            )
            return [.flushPhrase]
        }
        return commitFromSilence(nowMs: nowMs)
    }

    /// 不支持中途收句的引擎：基于麦克风静音 + 识别文本稳定，用 partial 提交当前分句。
    private mutating func commitFromSilence(nowMs: Int) -> [VoiceCaptureEffect] {
        guard !rawTranscript.isEmpty else { return [] }
        guard nowMs - lastTranscriptChangeAtMs >= tuning.textStableMs else { return [] }
        guard let suffix = Self.rawSuffix(afterCanonicalCount: consumedCanonical.count, in: rawTranscript) else { return [] }

        var clauses = Self.splitClauses(suffix, tuning: tuning)
        guard !clauses.isEmpty else { return [] }
        // 末尾分句可能还没识别完整（识别滞后于说话）：前面已有完整分句时，
        // 只提交前面完整的，末尾不足最短字数的留给后续语音或 final。
        if clauses.count > 1, let last = clauses.last, Self.canonicalText(last).count < tuning.minSegmentChars {
            clauses.removeLast()
        }
        let canonicalTotal = clauses.reduce(0) { $0 + Self.canonicalText($1).count }
        guard canonicalTotal >= tuning.minSegmentChars else { return [] }

        let quietBeforeCommit = boundary.quietMs(at: nowMs) ?? 0
        var effects: [VoiceCaptureEffect] = []
        var committedClauses = 0
        for clause in clauses {
            let canonical = Self.canonicalText(clause)
            guard !canonical.isEmpty else { continue }
            let produced = commit(canonical: canonical, clean: clause, nowMs: nowMs)
            effects.append(contentsOf: produced)
            committedClauses += 1
            if currentPhase != .listening { break }
        }
        guard committedClauses > 0 else { return [] }
        DiagnosticLog.info(
            "voice",
            "silence boundary commit quiet=\(quietBeforeCommit)ms noise=\(Int(boundary.noiseFloorDb))dB clauses=\(committedClauses)"
        )
        return effects
    }

    private mutating func commit(canonical: String, clean: String, nowMs: Int) -> [VoiceCaptureEffect] {
        consumedCanonical += canonical
        committedSegments.append(clean)
        candidate = nil
        prefixConflict = false
        boundary.resetPhrase()
        lastTranscriptChangeAtMs = nowMs
        refreshDraft()
        var effects: [VoiceCaptureEffect] = [.commitSegment(clean)]

        if committedSegments.count >= tuning.maxSegments {
            reachedMaxSegments = true
            currentPhase = .finalizing
            finalDeadlineAtMs = nowMs + tuning.finalGraceMs
            maxLimitReached = true
            effects.append(.finishCapture)
        }
        return effects
    }

    private mutating func refreshDraft() {
        let canonical = Self.canonicalText(rawTranscript)
        guard canonical.hasPrefix(consumedCanonical) else {
            pendingDraft = Self.cleanSegment(rawTranscript)
            return
        }
        let suffix = Self.rawSuffix(afterCanonicalCount: consumedCanonical.count, in: rawTranscript) ?? ""
        pendingDraft = Self.cleanSegment(suffix)
    }

    // MARK: - Text helpers

    private static let boundaryPunctuation: Set<Character> = [
        "，", ",", "。", "；", ";", "！", "!", "？", "?", "、", "：", ":", "…", "—",
    ]

    private static let connectorPhrases: [String] = [
        "然后", "接着", "之后", "接下来", "随后", "最后", "并且", "同时",
        "再打开", "再搜索", "再点击", "再输入", "再帮", "再找", "再切换", "再保存",
    ]

    static func normalizeTranscript(_ text: String) -> String {
        let collapsed = text
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 用于前后缀一致性比较与稳定判定的规范文本：忽略空白、标点与英文大小写。
    static func canonicalText(_ text: String) -> String {
        String(text.lowercased().filter { character in
            !character.isWhitespace && !boundaryPunctuation.contains(character)
        })
    }

    /// final 改写了已提交前缀时，计算 final 中“已提交内容”大致对应的结束位置（按规范字符计数）。
    ///
    /// 做法：用最小编辑距离把已提交文本与 final 的每个前缀对齐，取距离最小的前缀长度作为对齐点。
    /// 距离相同时优先选与已提交字符数最接近、其次更长的前缀——同音字等长替换（摇钱树→姚先树）正好落在原长度上，
    /// 增删一字（找到了→找到）则落在删除/插入后的长度上。对齐点之后的内容就是尚未提交过的尾段。
    static func reconciledCommittedCount(committed: String, revised: String) -> Int {
        let left = Array(committed)
        let right = Array(revised)
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        let lcp = zip(left, right).prefix(while: { $0 == $1 }).count
        let upper = min(right.count, left.count + 8)
        guard lcp <= upper else { return min(lcp, right.count) }

        // 滚动数组计算 editDistance(left[0..<i], right[0..<j])，只看 i == left.count 这一行。
        var previous = Array(0...upper)
        for i in 1...left.count {
            var current = Array(repeating: 0, count: upper + 1)
            current[0] = i
            for j in 1...upper {
                let cost = left[i - 1] == right[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            previous = current
        }

        var bestLength = lcp
        var bestDistance = previous[lcp]
        var bestGap = abs(lcp - left.count)
        if lcp < upper {
            for j in (lcp + 1)...upper {
                let distance = previous[j]
                let gap = abs(j - left.count)
                if distance < bestDistance || (distance == bestDistance && gap <= bestGap) {
                    bestLength = j
                    bestDistance = distance
                    bestGap = gap
                }
            }
        }
        return bestLength
    }

    static func cleanSegment(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = text.first, boundaryPunctuation.contains(first) || first.isWhitespace {
            text.removeFirst()
        }
        while let last = text.last, boundaryPunctuation.contains(last) || last.isWhitespace {
            text.removeLast()
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 从原始转写中取“已经消耗掉 N 个规范字符”之后的尾部，保留标点与空格用于展示/后续分段。
    static func rawSuffix(afterCanonicalCount count: Int, in raw: String) -> String? {
        if count <= 0 { return raw }
        var consumed = 0
        var index = raw.startIndex
        while index < raw.endIndex {
            let character = raw[index]
            index = raw.index(after: index)
            if !character.isWhitespace && !boundaryPunctuation.contains(character) {
                consumed += 1
                if consumed == count {
                    return String(raw[index...])
                }
            }
        }
        return ""
    }

    private static func findBoundary(in suffix: String, tuning: VoiceTuning) -> BoundaryMatch? {
        guard let boundaryIndex = boundaryIndex(in: suffix, tuning: tuning) else { return nil }
        let rawPrefix = String(suffix[..<boundaryIndex])
        let clean = cleanSegment(rawPrefix)
        let canonical = canonicalText(rawPrefix)
        guard canonical.count >= tuning.minSegmentChars, !clean.isEmpty else { return nil }
        return BoundaryMatch(canonical: canonical, clean: clean)
    }

    private static func boundaryIndex(in suffix: String, tuning: VoiceTuning) -> String.Index? {
        let punctuationIndex = firstPunctuationBoundaryIndex(in: suffix, minChars: tuning.minSegmentChars)
        let connectorIndex = firstConnectorBoundaryIndex(in: suffix, minChars: tuning.minSegmentChars)
        switch (punctuationIndex, connectorIndex) {
        case let (punctuation?, connector?):
            return punctuation <= connector ? punctuation : connector
        case let (punctuation?, nil):
            return punctuation
        case let (nil, connector?):
            return connector
        case (nil, nil):
            return nil
        }
    }

    /// 把最终转写的剩余文本按断句边界（标点、连接词）拆成多条分句。
    /// 最后一段即使很短也会保留（例如「继续」「打开微信」），避免丢失用户说的尾句。
    static func splitClauses(_ raw: String, tuning: VoiceTuning) -> [String] {
        var clauses: [String] = []
        var rest = raw
        while true {
            rest = strippingLeadingBoundaries(rest)
            if rest.isEmpty { break }
            if let index = boundaryIndex(in: rest, tuning: tuning) {
                let clean = cleanSegment(String(rest[..<index]))
                if !clean.isEmpty { clauses.append(clean) }
                rest = String(rest[index...])
            } else {
                let clean = cleanSegment(rest)
                if !clean.isEmpty { clauses.append(clean) }
                break
            }
        }
        return clauses
    }

    /// 末尾分句过短（不足最短分句字数）时并入上一句：避免「再创建一个新的待办，明天提」被拆成
    /// 「再创建一个新的待办」+「明天提」两条不完整指令。标点只用于自然衔接，规范文本会忽略它。
    /// 另外把从句/补充说明（「创建一个待办，叫买牛奶」「……，内容是周报」）并回前一段：
    /// 逗号是识别引擎加的书面标点，不代表用户换了任务；拆开执行会变成「创建一个待办」缺宾语、
    /// 「叫买牛奶」孤立无上下文，两边都做不成。
    static func coalesceShortTail(_ clauses: [String], tuning: VoiceTuning) -> [String] {
        guard clauses.count > 1 else { return clauses }
        var result = clauses
        while result.count > 1,
              let last = result.last,
              Self.canonicalText(last).count < tuning.minSegmentChars {
            result.removeLast()
            let previous = result.removeLast()
            result.append("\(previous)，\(last)")
        }
        return Self.coalesceComplementClauses(result)
    }

    /// 补语/说明从句的起始词：以这些词开头的后一分句不是独立的新任务，而是前一分句的补充信息。
    static let complementLeadPhrases: [String] = [
        "叫做", "名叫", "名为", "名字叫", "名字是", "名称是", "标题是", "标题叫",
        "内容是", "内容为", "备注是", "备注写", "说明是", "也就是", "即是", "叫",
    ]

    static func coalesceComplementClauses(_ clauses: [String]) -> [String] {
        guard clauses.count > 1 else { return clauses }
        var result: [String] = []
        for clause in clauses {
            let clean = cleanSegment(clause)
            if let previous = result.last,
               complementLeadPhrases.contains(where: { clean.hasPrefix($0) }) {
                result.removeLast()
                result.append("\(previous)，\(clause)")
            } else {
                result.append(clause)
            }
        }
        return result
    }

    private static func strippingLeadingBoundaries(_ raw: String) -> String {
        var index = raw.startIndex
        while index < raw.endIndex {
            let character = raw[index]
            guard boundaryPunctuation.contains(character) || character.isWhitespace else { break }
            index = raw.index(after: index)
        }
        return String(raw[index...])
    }

    private static func firstPunctuationBoundaryIndex(in suffix: String, minChars: Int) -> String.Index? {
        var canonicalCount = 0
        var index = suffix.startIndex
        while index < suffix.endIndex {
            let character = suffix[index]
            if boundaryPunctuation.contains(character) {
                if canonicalCount >= minChars { return index }
            } else if !character.isWhitespace {
                canonicalCount += 1
            }
            index = suffix.index(after: index)
        }
        return nil
    }

    private static func firstConnectorBoundaryIndex(in suffix: String, minChars: Int) -> String.Index? {
        var earliest: String.Index?
        for connector in connectorPhrases {
            var searchStart = suffix.startIndex
            while searchStart < suffix.endIndex,
                  let range = suffix.range(of: connector, range: searchStart..<suffix.endIndex) {
                let prefix = String(suffix[..<range.lowerBound])
                let canonical = canonicalText(prefix)
                if canonical.count >= minChars, !cleanSegment(prefix).isEmpty {
                    if earliest == nil || range.lowerBound < earliest! {
                        earliest = range.lowerBound
                    }
                    break
                }
                searchStart = suffix.index(after: range.lowerBound)
            }
        }
        return earliest
    }
}
