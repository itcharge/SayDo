@preconcurrency import AVFoundation
import Foundation

/// 把麦克风采集到的 PCM 缓冲重采样为 16kHz / 16bit / 单声道 PCM（供讯飞、OpenAI 语音引擎共用）。
///
/// 注意：AVFAudio 的 `AVAudioConverter.convert(to:from:)` 只做“不涉及采样率”的格式转换，
/// 传入 24kHz→16kHz 这类重采样会触发内部 `_AVAE_Check` 断言并抛出 ObjC 异常（Swift 无法捕获，进程直接崩溃）。
/// 因此这里统一使用输入块版本的 `convert(to:error:withInputFrom:)`。
enum PCM16Resampler {
    /// 返回转换后的缓冲；转换失败返回 nil（`errorMessage` 用于日志）。
    static func convert(
        _ input: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        sourceSampleRate: Double,
        targetSampleRate: Double,
        targetFormat: AVAudioFormat,
        errorMessage: inout String?
    ) -> AVAudioPCMBuffer? {
        guard sourceSampleRate > 0, targetSampleRate > 0 else {
            errorMessage = "invalid sample rate"
            return nil
        }
        let ratio = targetSampleRate / sourceSampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            errorMessage = "cannot allocate output buffer"
            return nil
        }
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error {
            errorMessage = conversionError?.localizedDescription ?? "unknown"
            return nil
        }
        return output
    }
}
