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
        /// 一帧电平比本段说话峰值低这么多 dB，就视为环境底噪而不是在继续说话；
        /// 也用于判断「只比噪声底略高」的电平是底噪而非开始说话。
        public var backgroundMarginDb: Float
        /// 识别为环境底噪时噪声底向上收敛的速度（0–1）。
        /// 真实麦克风底噪可能高于初始噪声底，若只在未说话时缓慢更新，
        /// 底噪会被误当成持续说话、voiced 永远不释放。
        public var backgroundAdaptation: Float
        /// 说话峰值估计每帧允许衰减的 dB，避免一次特别响的瞬态让峰值长期偏高。
        public var peakDecayDbPerFrame: Float

        public init(
            noiseAdaptation: Float = 0.04,
            onsetMarginDb: Float = 10,
            releaseMarginDb: Float = 5,
            minimumSpeechDb: Float = -48,
            minimumReleaseDb: Float = -54,
            minimumOnsetMs: Int = 40,
            releaseSilenceMs: Int = 150,
            backgroundMarginDb: Float = 12,
            backgroundAdaptation: Float = 0.5,
            peakDecayDbPerFrame: Float = 0.25
        ) {
            self.noiseAdaptation = min(max(noiseAdaptation, 0.001), 1)
            self.onsetMarginDb = max(1, onsetMarginDb)
            self.releaseMarginDb = max(0, releaseMarginDb)
            self.minimumSpeechDb = minimumSpeechDb
            self.minimumReleaseDb = min(minimumReleaseDb, minimumSpeechDb)
            self.minimumOnsetMs = max(0, minimumOnsetMs)
            self.releaseSilenceMs = max(20, releaseSilenceMs)
            self.backgroundMarginDb = max(1, backgroundMarginDb)
            self.backgroundAdaptation = min(max(backgroundAdaptation, 0.001), 1)
            self.peakDecayDbPerFrame = max(0, peakDecayDbPerFrame)
        }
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
    /// 本段说话期间的峰值电平（dBFS），用于区分「继续说话」与「已经安静下来」。
    private var voicePeakDb: Float?

    public init(tuning: Tuning = Tuning(), initialNoiseFloorDb: Float = -55) {
        self.tuning = tuning
        self.noiseFloorDb = initialNoiseFloorDb
    }

    /// 送入一帧音频 RMS 采样（例如约 40ms 一帧）。
    public mutating func observe(rms: Float, nowMs: Int) {
        let db = 20 * log10(max(rms, 1e-7))
        if voiced {
            let release = max(tuning.minimumReleaseDb, noiseFloorDb + tuning.releaseMarginDb)
            if db >= release {
                lastVoicedAtMs = nowMs
                if let peak = voicePeakDb {
                    if db >= peak {
                        voicePeakDb = db
                    } else {
                        // 比本段说话峰值低很多：更像环境底噪。允许噪声底向它快速收敛，
                        // 否则真实底噪高于陈旧噪声底时 release 阈值一直偏低，voiced 永不释放。
                        if db <= peak - tuning.backgroundMarginDb {
                            adaptNoise(db, rate: tuning.backgroundAdaptation)
                        }
                        voicePeakDb = max(db, peak - tuning.peakDecayDbPerFrame)
                    }
                } else {
                    voicePeakDb = db
                }
            } else if let last = lastVoicedAtMs, nowMs - last >= tuning.releaseSilenceMs {
                voiced = false
                aboveStartedAtMs = nil
                voicePeakDb = nil
            }
            return
        }
        let onset = max(tuning.minimumSpeechDb, noiseFloorDb + tuning.onsetMarginDb)
        if db >= onset {
            // 只比当前噪声底略高：更像环境底噪（风扇、空调、麦克风增益），先让噪声底追上来，
            // 避免底噪高于陈旧噪声底时被误判成「一直在说话」。
            if db <= noiseFloorDb + tuning.backgroundMarginDb {
                adaptNoise(db, rate: tuning.backgroundAdaptation)
                aboveStartedAtMs = nil
                return
            }
            if aboveStartedAtMs == nil { aboveStartedAtMs = nowMs }
            if nowMs - (aboveStartedAtMs ?? nowMs) >= tuning.minimumOnsetMs {
                voiced = true
                hasVoiced = true
                onsetAtMs = aboveStartedAtMs
                lastVoicedAtMs = nowMs
                voicePeakDb = db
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
        voicePeakDb = nil
    }

    private mutating func adaptNoise(_ db: Float, rate: Float? = nil) {
        let clipped = min(max(db, -90), -35)
        if clipped < noiseFloorDb {
            // 低于噪声底：快速下探，安静房间能很快收敛到真实底噪。
            noiseFloorDb += (clipped - noiseFloorDb) * 0.25
        } else {
            let adaptation = rate ?? tuning.noiseAdaptation
            noiseFloorDb += (clipped - noiseFloorDb) * adaptation
        }
        noiseFloorDb = min(max(noiseFloorDb, -90), -35)
    }
}
