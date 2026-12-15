import AVFoundation
import Foundation
import Testing
@testable import SayDoCore

@Suite("PCM16Resampler")
struct PCM16ResamplerTests {
    private func makeSource(rate: Double) -> AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    }

    private func makeTarget() -> AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    }

    private func makeInput(format: AVAudioFormat, frames: AVAudioFrameCount, seed: Int) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let channel = buffer.floatChannelData![0]
        for i in 0..<Int(frames) {
            channel[i] = sinf(Float(seed * Int(frames) + i) * 0.1) * 0.5
        }
        return buffer
    }

    @Test("24kHz 采集可重采样为 16kHz 单声道 Int16")
    func resamples24kTo16k() {
        let source = makeSource(rate: 24_000)
        let target = makeTarget()
        let converter = AVAudioConverter(from: source, to: target)!
        converter.primeMethod = .none

        var totalFrames = 0
        for seed in 0..<6 {
            let input = makeInput(format: source, frames: 1024, seed: seed)
            var message: String?
            let output = PCM16Resampler.convert(
                input,
                using: converter,
                sourceSampleRate: source.sampleRate,
                targetSampleRate: target.sampleRate,
                targetFormat: target,
                errorMessage: &message
            )
            #expect(message == nil)
            guard let output else {
                Issue.record("转换失败：\(message ?? "-")")
                return
            }
            #expect(output.frameLength > 0)
            #expect(output.int16ChannelData != nil)
            totalFrames += Int(output.frameLength)
        }
        // 6 × 1024 × (16/24) = 4096
        #expect(abs(totalFrames - 4096) <= 6)
    }

    @Test("48kHz 采集可重采样为 16kHz（当前 Mac 常见的 48k 输入）")
    func resamples48kTo16k() {
        let source = makeSource(rate: 48_000)
        let target = makeTarget()
        let converter = AVAudioConverter(from: source, to: target)!
        converter.primeMethod = .none

        var totalFrames = 0
        for seed in 0..<4 {
            let input = makeInput(format: source, frames: 1024, seed: seed)
            var message: String?
            let output = PCM16Resampler.convert(
                input,
                using: converter,
                sourceSampleRate: source.sampleRate,
                targetSampleRate: target.sampleRate,
                targetFormat: target,
                errorMessage: &message
            )
            #expect(message == nil)
            guard let output else {
                Issue.record("转换失败：\(message ?? "-")")
                return
            }
            totalFrames += Int(output.frameLength)
        }
        #expect(abs(totalFrames - 1365) <= 4)
    }

    @Test("采样率非法时返回 nil 而不抛异常")
    func rejectsInvalidSampleRate() {
        let source = makeSource(rate: 24_000)
        let target = makeTarget()
        let converter = AVAudioConverter(from: source, to: target)!
        let input = makeInput(format: source, frames: 1024, seed: 0)
        var message: String?
        let output = PCM16Resampler.convert(
            input,
            using: converter,
            sourceSampleRate: 0,
            targetSampleRate: target.sampleRate,
            targetFormat: target,
            errorMessage: &message
        )
        #expect(output == nil)
        #expect(message != nil)
    }
}
