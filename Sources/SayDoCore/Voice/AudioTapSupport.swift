import AVFoundation
import Foundation

/// 采集侧诊断：每秒汇总一次收到的音频缓冲数量与峰值电平，用于区分“没收到音频/麦克风静音”与“识别失败”。
final class AudioTapStats: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers = 0
    private var frames = 0
    private var peak: Float = 0
    private var lastLogAt = ProcessInfo.processInfo.systemUptime

    func record(rms: Float, frames count: Int) {
        lock.lock()
        buffers += 1
        frames += count
        if rms > peak { peak = rms }
        let now = ProcessInfo.processInfo.systemUptime
        var message: String?
        if now - lastLogAt >= 1.0 {
            message = "tap stats buffers=\(buffers) frames=\(frames) peakRMS=\(String(format: "%.5f", peak))"
            buffers = 0
            frames = 0
            peak = 0
            lastLogAt = now
        }
        lock.unlock()
        if let message { DiagnosticLog.info("speech", message) }
    }

    func flush(reason: String) {
        lock.lock()
        let b = buffers
        let f = frames
        let p = peak
        buffers = 0
        frames = 0
        peak = 0
        lock.unlock()
        DiagnosticLog.info("speech", "tap \(reason) buffers=\(b) frames=\(f) peakRMS=\(String(format: "%.5f", p))")
    }
}

/// 麦克风采集通用工具：HUD 波形电平、原始 RMS 与音频格式描述，供各语音引擎共用。
enum AudioProbe {
    /// 计算 0..1 的语音电平，只用于 HUD 波形。
    nonisolated static func level(from buffer: AVAudioPCMBuffer) -> Float {
        let rms = rawRMS(of: buffer)
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(max(rms, 0.0001))
        let normalized = (decibels + 50) / 45
        return min(max(normalized, 0), 1)
    }

    /// 原始 RMS：兼容 float32 / int16 / int32 的缓冲格式，避免仅因格式不是 float 而误报全零。
    nonisolated static func rawRMS(of buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }
        if let channel = buffer.floatChannelData?[0] {
            var sum: Float = 0
            for index in 0..<frames {
                let sample = channel[index]
                sum += sample * sample
            }
            return sqrt(sum / Float(frames))
        }
        if let channel = buffer.int16ChannelData?[0] {
            var sum: Float = 0
            for index in 0..<frames {
                let sample = Float(channel[index]) / 32768.0
                sum += sample * sample
            }
            return sqrt(sum / Float(frames))
        }
        if let channel = buffer.int32ChannelData?[0] {
            var sum: Float = 0
            for index in 0..<frames {
                let sample = Float(channel[index]) / 2147483648.0
                sum += sample * sample
            }
            return sqrt(sum / Float(frames))
        }
        return 0
    }

    nonisolated static func describeFormat(_ format: AVAudioFormat) -> String {
        "sr=\(Int(format.sampleRate)) ch=\(format.channelCount) common=\(format.commonFormat.rawValue) interleaved=\(format.isInterleaved) float=\(format.isStandard ? "std" : "nonstd")"
    }
}
