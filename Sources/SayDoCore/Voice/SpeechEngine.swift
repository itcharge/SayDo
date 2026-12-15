import Foundation

/// 语音引擎启动或运行期间的错误。文案直接面向用户。
public enum VoiceEngineError: Error, LocalizedError, Equatable, Sendable {
    case microphonePermissionDenied
    case noSpeechDetected
    case audioStartFailed(String)
    case recognitionFailed(String)
    case xfyunNotConfigured
    case xfyunAuthFailed(String)
    case xfyunServiceFailed(code: Int, reason: String)
    case xfyunNetworkFailed(String)
    case openAINotConfigured
    case openAIAuthFailed(String)
    case openAIServiceFailed(status: Int, reason: String)
    case openAINetworkFailed(String)

    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "没有麦克风权限。请先在“权限与引导”或系统设置中允许 SayDo 使用麦克风。"
        case .noSpeechDetected:
            return "没听到语音。请靠近麦克风、多说一会儿；若麦克风无声，请检查系统设置 › 声音 › 输入里选的输入设备。"
        case .audioStartFailed(let reason):
            return "麦克风启动失败：\(reason)"
        case .recognitionFailed(let reason):
            return "语音识别失败：\(reason)"
        case .xfyunNotConfigured:
            return "讯飞语音听写尚未配置。请在设置 › 语音输入 › 讯飞配置中填写讯飞 AppID、APIKey 与 APISecret。"
        case .xfyunAuthFailed(let reason):
            return "讯飞语音听写鉴权失败：\(reason)。请检查 APIKey、APISecret 是否正确，并确认电脑时间准确（允许误差 5 分钟）。"
        case .xfyunServiceFailed(let code, let reason):
            return "讯飞语音识别失败：\(reason)（错误码 \(code)）"
        case .xfyunNetworkFailed(let reason):
            return "讯飞语音识别连接失败：\(reason)。请检查网络连接，以及讯飞 AppID、APIKey、APISecret 是否填写正确、电脑时间是否准确。"
        case .openAINotConfigured:
            return "OpenAI 语音直连尚未配置。请在设置 › 语音输入 › 识别引擎中切换并填写 OpenAI API Key。"
        case .openAIAuthFailed(let reason):
            return "OpenAI 语音识别鉴权失败：\(reason)。请检查 API Key 是否正确、是否具备该模型权限。"
        case .openAIServiceFailed(let status, let reason):
            return "OpenAI 语音识别失败：\(reason)（HTTP \(status)）"
        case .openAINetworkFailed(let reason):
            return "OpenAI 语音识别连接失败：\(reason)。请检查网络能否访问 api.openai.com，以及 Base URL 是否正确。"
        }
    }
}

/// 语音会话事件：音量只用于波形，partial 只用于展示，final 才是最终转写。
public enum SpeechEvent: Sendable, Equatable {
    /// 归一化 0..1 显示电平，只用于 HUD 波形。
    case level(Float)
    /// 麦克风原始 RMS（float PCM，满幅 1.0）。用于基于音频能量的语音/静音边界检测（停顿断句），
    /// 与只给波形用的归一化电平分开，避免低电平语音被归一化截断。
    case audioRMS(Float)
    case partial(String)
    /// 当前这一句的最终识别结果（例如停顿后让识别器对当前音频收句）。
    /// 只包含这一句的文本；后续语音由新的识别会话继续给出 partial / final。
    case phraseFinal(String)
    case final(String)
    case failed(VoiceEngineError)
}

/// 语音会话与引擎的生命周期方法可能从任意线程调用（主 Actor、定时器、取消操作），
/// 因此协议本身不绑定 MainActor，由实现自行保证线程安全。
public protocol SpeechSession: AnyObject {
    var events: AsyncStream<SpeechEvent> { get }
    /// 是否支持在采集过程中对当前句子收句（`finalizePhrase()` → `.phraseFinal`）后继续听下一句。
    var supportsPhraseFinalization: Bool { get }
    /// 停止采集并等待最终转写；不立即取消识别任务。
    func finish()
    /// 请求对当前已说的一句给出最终识别结果（通过 `.phraseFinal` 事件返回），同时继续采集后续语音。
    func finalizePhrase()
    /// 立即取消采集与识别，丢弃未完成内容。
    func cancel()
}

public extension SpeechSession {
    /// 默认不支持中途收句：引擎继续累积整段转写，松手后才由 `finish()` 给出 final。
    var supportsPhraseFinalization: Bool { false }
    func finalizePhrase() {}
}

@MainActor
public protocol SpeechEngine: AnyObject {
    /// 启动一次语音采集与识别会话。音频只在内存中处理，不写盘。
    func start(locale: Locale) async throws -> any SpeechSession
}
