import Foundation

/// 语音交互的时间与分段参数。
public struct VoiceTuning: Sendable, Equatable {
    /// 同一分句候选需保持稳定的最短时间。
    public var stableMs: Int
    /// 同一分句候选需连续出现的 partial 条数。
    public var stablePartialCount: Int
    /// 说话过程中，麦克风连续安静多久（毫秒）就把当前已说内容作为一句提交。
    /// 参考 OpenSkydive：停顿以麦克风 PCM 能量为准，不看识别结果是否停滞。
    public var silenceBoundaryMs: Int
    /// 停顿提交前要求识别文本至少这么久（毫秒）没有变化，避免把识别滞后的半句提前提交。
    public var textStableMs: Int
    /// 引擎是否支持「中途收句」（`finalizePhrase()`）：停顿后让识别器对当前一句输出最终结果，
    /// 再继续聆听下一句。开启后分句内容以识别器最终结果为准，不再用 partial 猜测断句。
    public var phraseFinalizationEnabled: Bool
    /// 结束聆听后等待最终转写的时间；超时丢弃未确认尾段。
    public var finalGraceMs: Int
    /// 单次最长聆听时间。
    public var maxListeningMs: Int
    /// 可提交分句的最短字数。
    public var minSegmentChars: Int
    /// 单次语音任务最多提交的分句数。
    public var maxSegments: Int
    /// 是否边说边做；关闭后只在结束聆听拿到最终转写时整段提交。
    public var streamingEnabled: Bool

    public init(
        stableMs: Int = 450,
        stablePartialCount: Int = 2,
        silenceBoundaryMs: Int = 520,
        textStableMs: Int = 200,
        finalGraceMs: Int = 2500,
        maxListeningMs: Int = 60_000,
        minSegmentChars: Int = 4,
        maxSegments: Int = 12,
        streamingEnabled: Bool = true,
        phraseFinalizationEnabled: Bool = false
    ) {
        self.stableMs = max(0, stableMs)
        self.stablePartialCount = max(1, stablePartialCount)
        self.silenceBoundaryMs = max(100, silenceBoundaryMs)
        self.textStableMs = max(0, textStableMs)
        self.finalGraceMs = max(100, finalGraceMs)
        self.maxListeningMs = max(1000, maxListeningMs)
        self.minSegmentChars = max(1, minSegmentChars)
        self.maxSegments = max(1, maxSegments)
        self.streamingEnabled = streamingEnabled
        self.phraseFinalizationEnabled = phraseFinalizationEnabled
    }
}

public enum VoiceCapturePhase: String, Sendable, Equatable {
    case idle
    case preparing
    case listening
    case finalizing
}

public struct VoiceCaptureSnapshot: Sendable, Equatable {
    public let phase: VoiceCapturePhase
    public let draft: String
    public let committedSegments: [String]
    public let elapsedMs: Int
    public let hasPrefixConflict: Bool
    public let streamingEnabled: Bool

    public init(
        phase: VoiceCapturePhase,
        draft: String,
        committedSegments: [String],
        elapsedMs: Int,
        hasPrefixConflict: Bool,
        streamingEnabled: Bool
    ) {
        self.phase = phase
        self.draft = draft
        self.committedSegments = committedSegments
        self.elapsedMs = elapsedMs
        self.hasPrefixConflict = hasPrefixConflict
        self.streamingEnabled = streamingEnabled
    }
}

/// 状态机对外抛出的副作用；由壳层执行（启动/停止语音引擎、提交分句等）。
public enum VoiceCaptureEffect: Sendable, Equatable {
    /// 请求壳层启动语音引擎（权限检查与采集）。
    case startCapture
    /// 立即停止语音引擎并丢弃未完成内容。
    case cancelCapture
    /// 停止采集、结束音频输入，等待最终转写。
    case finishCapture
    /// 提交一段已经稳定的分句，或收尾时提交最终尾段。
    case commitSegment(String)
    /// 用户停顿了：请求引擎对当前这一句收句（`finalizePhrase()`），识别器会在随后发回 `.phraseFinal`。
    case flushPhrase
    /// 采集结束：最终转写完成或超时。notice 用于提示未提交尾段等情况。
    case captureEnded(notice: String?, timedOut: Bool)
    /// 用户主动取消（Esc / 再次点击语音按钮）。
    case cancelled
    /// 采集失败；hadCommittedSegments 表示此前已有分句提交执行。
    case failed(String, hadCommittedSegments: Bool)
    /// 最终转写与已提交前缀不一致；不再提交后续分句。
    case conflict(String)
}

/// 语音识别语言偏好。
public enum VoiceLocalePreference: String, CaseIterable, Codable, Sendable, Equatable {
    case system
    case zhHans
    case english

    public var title: String {
        switch self {
        case .system: return "跟随系统"
        case .zhHans: return "简体中文"
        case .english: return "English"
        }
    }

    public var explanation: String {
        switch self {
        case .system: return "优先使用系统首选语言；中文环境为简体中文"
        case .zhHans: return "识别中文语音（优先本机，zh-CN）"
        case .english: return "识别英文语音（优先本机，en-US）"
        }
    }

    public var locale: Locale {
        switch self {
        case .zhHans:
            return Locale(identifier: "zh-CN")
        case .english:
            return Locale(identifier: "en-US")
        case .system:
            return Self.systemLocale()
        }
    }

    private static func systemLocale() -> Locale {
        let preferred = Locale.preferredLanguages.first ?? "zh-CN"
        let lower = preferred.lowercased()
        if lower.hasPrefix("zh") {
            return Locale(identifier: "zh-CN")
        }
        if lower.hasPrefix("en") {
            return Locale(identifier: "en-US")
        }
        return Locale(identifier: preferred)
    }
}
