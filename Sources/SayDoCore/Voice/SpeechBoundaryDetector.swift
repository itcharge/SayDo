import Foundation

/// 基于麦克风 PCM 能量的语音活动 / 静音边界检测。
///
/// 参考 OpenSkydive（https://github.com/nafisfaysal/OpenSkydive，`SpeechBoundary.swift`）的思路：
/// 分句边界以「音频里确实安静了」为准，而不是以「识别结果多久没更新」为准。
/// 识别结果可能滞后、停顿或长时间没有新的 partial，但麦克风能量能如实反映用户是否还在说话。
///
/// 做法：把每帧 RMS 转成 dBFS，与自适应环境噪声底比较：
/// - 起始：连续高于 `max(minimumSpeechDb, 噪声底 + onsetMarginDb)` 至少 `minimumOnsetMs` 才算开始说话，
///   单帧碰撞声/底噪抖动不会触发；
/// - 说话中：用更低的 `max(minimumReleaseDb, 噪声底 + releaseMarginDb)` 迟滞，句内轻声不会把话截断；
/// - 安静时：慢速更新噪声底；说话时不更新，避免把自己的声音当成环境噪声；
/// - 环境底噪本身较响（例如麦克风增益较高、房间有风扇/空调，底噪高于 `minimumSpeechDb`）时：
///   固定阈值会把持续底噪误判成说话并永久卡在 voiced，静音边界永远不成立。
///   因此当输入在 `steadyWindowMs` 内足够平稳、且电平明显低于正常说话音量（`<= steadyMaxDb`）时，
///   允许噪声底缓慢上移去跟随这段稳态背景，让释放阈值重新高于底噪、恢复断句；
///   正常说话的帧间能量起伏远大于 `steadySpreadDb`，不会被当成背景噪声学进去；
/// - 说话中停止发声后，由调用方用 `quietMs(at:)` / `quiet(at:atLeast:)` 判断是否已经停顿。
public struct SpeechBoundaryDetector: Sendable, Equatable {
    public struct Tuning: Sendable, Equatable {
        /// 环境噪声底适应速度（0–1），越大适应越快。
        public var noiseAdaptation: Float
        /// 高于噪声底多少 dB 视为开始说话。
        public var onsetMarginDb: Float
        /// 迟滞：已经处于说话状态时，高于噪声底多少 dB 仍视为说话。
        public var releaseMarginDb: Float
        /// 起始阈值下限（dBFS）：避免极安静的房间里底噪轻微波动就被当成说话。
        public var minimumSpeechDb: Float
        /// 释放阈值下限（dBFS）：说话过程中允许轻声低于起始阈值但仍算说话。
        public var minimumReleaseDb: Float
        /// 连续超过起始阈值持续多久才算真正开始说话（排除单帧碰撞声）。
        public var minimumOnsetMs: Int
        /// 静音持续多久解除 voiced 状态（之后重新按起始阈值判定）。
        public var releaseSilenceMs: Int
        /// 判定输入是否「平稳背景」的时间窗（毫秒）。
        public var steadyWindowMs: Int
        /// 时间窗内电平的四分位间距（q75-q25）不超过该值（dB）才视为平稳背景。
        public var steadySpreadDb: Float
        /// 检测到平稳背景时噪声底向上跟随的速度（0–1）。
        public var steadyAdaptation: Float
        /// 平稳背景电平上限（dBFS）：高于该值视为正常说话音量，即使是稳态也不学进噪声底。
        public var steadyMaxDb: Float

        public init(
            noiseAdaptation: Float = 0.04,
            onsetMarginDb: Float = 10,
            releaseMarginDb: Float = 5,
            minimumSpeechDb: Float = -48,
            minimumReleaseDb: Float = -54,
            minimumOnsetMs: Int = 40,
            releaseSilenceMs: Int = 150,
            steadyWindowMs: Int = 320,
            steadySpreadDb: Float = 6,
            steadyAdaptation: Float = 0.08,
            steadyMaxDb: Float = -36
        ) {
            self.noiseAdaptation = min(max(noiseAdaptation, 0.001), 1)
            self.onsetMarginDb = max(1, onsetMarginDb)
            self.releaseMarginDb = max(0, releaseMarginDb)
            self.minimumSpeechDb = minimumSpeechDb
            self.minimumReleaseDb = min(minimumReleaseDb, minimumSpeechDb)
            self.minimumOnsetMs = max(0, minimumOnsetMs)
            self.releaseSilenceMs = max(20, releaseSilenceMs)
            self.steadyWindowMs = max(80, steadyWindowMs)
            self.steadySpreadDb = max(0.5, steadySpreadDb)
            self.steadyAdaptation = min(max(steadyAdaptation, 0.001), 1)
            self.steadyMaxDb = steadyMaxDb
        }
    }

    private struct LevelSample: Equatable {
        let ms: Int
        let db: Float
    }

    public let tuning: Tuning
    /// 自适应环境噪声底（dBFS），供诊断与测试观察。
    public private(set) var noiseFloorDb: Float
    /// 最近一次检测到「说话」的采样时间（毫秒）。
    public private(set) var lastVoicedAtMs: Int?
    /// 本段草稿内是否出现过说话声；`resetPhrase()` 后为 false。
    public private(set) var hasVoiced = false
    /// 最近一次开始说话的时间。
    public private(set) var onsetAtMs: Int?
    private var voiced = false
    private var aboveStartedAtMs: Int?
    /// 最近一小段时间的电平采样，用于识别平稳背景噪声。
    private var recentLevels: [LevelSample] = []

    public init(tuning: Tuning = Tuning(), initialNoiseFloorDb: Float = -55) {
        self.tuning = tuning
        self.noiseFloorDb = initialNoiseFloorDb
    }

    /// 送入一帧音频 RMS 采样（例如约 40ms 一帧）。
    public mutating func observe(rms: Float, nowMs: Int) {
        let db = 20 * log10(max(rms, 1e-7))
        recordLevel(db, nowMs: nowMs)
        if voiced {
            let release = max(tuning.minimumReleaseDb, noiseFloorDb + tuning.releaseMarginDb)
            if db >= release {
                lastVoicedAtMs = nowMs
            } else if let last = lastVoicedAtMs, nowMs - last >= tuning.releaseSilenceMs {
                voiced = false
                aboveStartedAtMs = nil
            }
            // 持续平稳且明显低于说话音量的输入更可能是环境底噪：
            // 允许噪声底上移跟随，避免底噪高于固定阈值时永久卡在 voiced。
            adaptSteadyBackground()
            return
        }
        let onset = max(tuning.minimumSpeechDb, noiseFloorDb + tuning.onsetMarginDb)
        if db >= onset {
            if aboveStartedAtMs == nil { aboveStartedAtMs = nowMs }
            if nowMs - (aboveStartedAtMs ?? nowMs) >= tuning.minimumOnsetMs {
                voiced = true
                hasVoiced = true
                onsetAtMs = aboveStartedAtMs
                lastVoicedAtMs = nowMs
                aboveStartedAtMs = nil
            }
            return
        }
        aboveStartedAtMs = nil
        adaptNoise(db)
    }

    /// 距最近一次检测到说话已经安静了多久（毫秒）；本段还没检测到说话时为 nil。
    public func quietMs(at nowMs: Int) -> Int? {
        guard hasVoiced, let last = lastVoicedAtMs else { return nil }
        return max(0, nowMs - last)
    }

    /// 是否已经安静了至少 `silenceMs`（且本段出现过说话声）。
    public func quiet(at nowMs: Int, atLeast silenceMs: Int) -> Bool {
        guard let quiet = quietMs(at: nowMs) else { return false }
        return quiet >= silenceMs
    }

    /// 提交分句后开启新的短语：保留环境噪声底，清空本段语音状态，避免旧静音时长误触发下一句。
    public mutating func resetPhrase() {
        voiced = false
        lastVoicedAtMs = nil
        onsetAtMs = nil
        hasVoiced = false
        aboveStartedAtMs = nil
        recentLevels.removeAll()
    }

    private mutating func adaptNoise(_ db: Float) {
        let clipped = min(max(db, -90), -35)
        if clipped < noiseFloorDb {
            // 低于噪声底：快速下探，安静房间能很快收敛到真实底噪。
            noiseFloorDb += (clipped - noiseFloorDb) * 0.25
        } else {
            noiseFloorDb += (clipped - noiseFloorDb) * tuning.noiseAdaptation
        }
        noiseFloorDb = min(max(noiseFloorDb, -90), -35)
    }

    /// 把电平样本保留在最近 `steadyWindowMs` 窗口内（额外保留窗口外一点点作为时间跨度锚点）。
    private mutating func recordLevel(_ db: Float, nowMs: Int) {
        recentLevels.append(LevelSample(ms: nowMs, db: db))
        let cutoff = nowMs - tuning.steadyWindowMs
        while recentLevels.count > 1, nowMs - recentLevels[1].ms > cutoff {
            recentLevels.removeFirst()
        }
        if recentLevels.count > 128 {
            recentLevels.removeFirst(recentLevels.count - 128)
        }
    }

    /// 输入足够平稳且电平低于说话音量时，让噪声底缓慢上移跟随这段背景。
    ///
    /// 用四分位间距（而非整窗 max-min）衡量平稳度：真实麦克风的底噪在单个缓冲之间常有几 dB 抖动，
    /// 用极差判断会把正常底噪判成“不平稳”，噪声底永远学不上去，导致 voiced 卡死、静音边界失效
    /// （00:29 现场：底噪 rms 在 0.0035~0.0075 之间抖动，极差约 6.5 dB，静音 9 秒也没触发 flush）。
    private mutating func adaptSteadyBackground() {
        guard recentLevels.count >= 4,
              let first = recentLevels.first,
              let last = recentLevels.last,
              last.ms - first.ms >= tuning.steadyWindowMs
        else { return }
        let sorted = recentLevels.map(\.db).sorted()
        let lowIndex = Int(Double(sorted.count - 1) * 0.25)
        let highIndex = Int((Double(sorted.count - 1) * 0.75).rounded())
        let quartileSpread = sorted[highIndex] - sorted[lowIndex]
        guard quartileSpread <= tuning.steadySpreadDb else { return }
        let medianDb = sorted[sorted.count / 2]
        // 稳态但音量已达正常说话水平：仍按说话处理，不把它当成环境噪声。
        guard medianDb <= tuning.steadyMaxDb else { return }
        let diff = medianDb - noiseFloorDb
        guard diff > 0 else { return }
        // 离真实背景还很远时加快收敛（真实麦克风缓冲约 100ms 一帧，0.08 要 1 秒多才追平），
        // 追平后回到慢速跟随，避免把短时轻声误当背景。
        let rate: Float = diff > 5 ? min(max(tuning.steadyAdaptation, 0.2), 0.35) : tuning.steadyAdaptation
        let adapted = noiseFloorDb + diff * rate
        noiseFloorDb = min(max(adapted, -90), -35)
    }
}
