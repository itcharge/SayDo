import Foundation
import Testing
@testable import SayDoCore

@Suite("SpeechBoundaryDetector")
struct SpeechBoundaryDetectorTests {
    @Test("安静样本会快速降低噪声底，持续说话两帧后开始计时静音")
    func adaptsNoiseAndTracksVoice() {
        var detector = SpeechBoundaryDetector()
        // 静止环境底噪约 -66 dBFS（rms 0.0005）：噪声底从 -55 快速下探。
        var now = 0
        while now < 2000 {
            detector.observe(rms: 0.0005, nowMs: now)
            now += 40
        }
        #expect(detector.noiseFloorDb < -60)
        #expect(!detector.hasVoiced)
        #expect(detector.quietMs(at: now) == nil)
        #expect(!detector.quiet(at: now, atLeast: 520))

        // 说话（-20 dBFS）需连续两帧（40ms）才算开始说话。
        detector.observe(rms: 0.1, nowMs: 3000)
        #expect(!detector.hasVoiced)
        detector.observe(rms: 0.1, nowMs: 3040)
        #expect(detector.hasVoiced)
        #expect(detector.onsetAtMs == 3000)
        #expect(detector.lastVoicedAtMs == 3040)
        #expect(detector.quietMs(at: 3560) == 520)
        #expect(detector.quiet(at: 3560, atLeast: 520))
        #expect(!detector.quiet(at: 3559, atLeast: 520))
    }

    @Test("持续说话不会把噪声底抬高")
    func sustainedSpeechKeepsNoiseFloorLow() {
        var detector = SpeechBoundaryDetector()
        var now = 0
        while now < 60_000 {
            detector.observe(rms: 0.2, nowMs: now)
            now += 40
        }
        // 说话期间不更新噪声底，避免把自己的语音当成环境噪声。
        #expect(detector.noiseFloorDb <= -54)
        #expect(detector.noiseFloorDb >= -56)
        // 说话后停下仍能被判定为安静。
        detector.observe(rms: 0.0005, nowMs: now)
        #expect(detector.quiet(at: now + 520, atLeast: 520))
    }

    @Test("单帧碰撞声不会开启说话状态")
    func singleClickDoesNotOpenSpeech() {
        var detector = SpeechBoundaryDetector()
        detector.observe(rms: 0.3, nowMs: 0)
        var now = 40
        while now < 2000 {
            detector.observe(rms: 0.0005, nowMs: now)
            now += 40
        }
        #expect(!detector.hasVoiced)
        #expect(detector.quietMs(at: now) == nil)
    }

    @Test("resetPhrase 清空本段语音状态但保留环境噪声底")
    func resetPhraseKeepsNoiseFloor() {
        var detector = SpeechBoundaryDetector()
        var now = 0
        while now < 1200 {
            detector.observe(rms: 0.0005, nowMs: now)
            now += 40
        }
        detector.observe(rms: 0.1, nowMs: 2000)
        detector.observe(rms: 0.1, nowMs: 2040)
        detector.observe(rms: 0.0005, nowMs: 2080)
        let learned = detector.noiseFloorDb
        detector.resetPhrase()
        #expect(!detector.hasVoiced)
        #expect(detector.lastVoicedAtMs == nil)
        #expect(detector.quietMs(at: 3000) == nil)
        #expect(!detector.quiet(at: 3000, atLeast: 520))
        #expect(detector.noiseFloorDb == learned)
    }

    @Test("环境底噪高于初始噪声底时（真实麦克风 -44.7 dB）仍能识别停顿")
    func ambientNoiseAboveInitialFloorStillDetectsPause() {
        // 复现 2026-12-17 真机日志：初始噪声底 -55 dB，环境底噪 rms 0.0058（-44.7 dB）。
        // 旧实现里底噪已高于起始阈值（-45 dB），会被一直当成「正在说话」，
        // 噪声底又只在未说话时更新，导致 voiced 永远不释放、停顿收句永远不触发。
        var detector = SpeechBoundaryDetector()
        var now = 0
        // 0.5 秒环境底噪：不应被当成说话。
        while now < 500 {
            detector.observe(rms: 0.0058, nowMs: now)
            now += 40
        }
        #expect(!detector.hasVoiced)

        // 说话 0.8 秒（rms 0.04 ≈ -28 dBFS）。
        while now < 1300 {
            detector.observe(rms: 0.04, nowMs: now)
            now += 40
        }
        #expect(detector.hasVoiced)

        // 停下后回到环境底噪：520ms 内应判定已经安静。
        let speechEndedAt = now
        while now < speechEndedAt + 520 {
            detector.observe(rms: 0.0058, nowMs: now)
            now += 40
        }
        #expect(detector.quiet(at: now, atLeast: 520))
    }

    @Test("说话期间底噪高于陈旧噪声底时，噪声底会向上收敛而不是卡住")
    func noiseFloorConvergesUpwardAfterSpeech() {
        // 模拟前 0.2 秒环境底噪还没把噪声底抬起来，用户就开始说话。
        var detector = SpeechBoundaryDetector()
        detector.observe(rms: 0.0058, nowMs: 0)
        var now = 40
        while now < 600 {
            detector.observe(rms: 0.04, nowMs: now)
            now += 40
        }
        #expect(detector.hasVoiced)
        while now < 1600 {
            detector.observe(rms: 0.0058, nowMs: now)
            now += 40
        }
        #expect(detector.quiet(at: now, atLeast: 520))
    }

    @Test("迟滞：已说话时较低的轻声仍算说话，未说话时需要更高能量才触发")
    func hysteresis() {
        // 初始噪声底 -55 dBFS：起始阈值 max(-48, -45) = -45 dBFS（rms≈0.0056）。
        var unvoiced = SpeechBoundaryDetector()
        unvoiced.observe(rms: 0.004, nowMs: 0)
        unvoiced.observe(rms: 0.004, nowMs: 40)
        #expect(!unvoiced.hasVoiced)

        // 说话中释放阈值 max(-54, -50) = -50 dBFS（rms≈0.0032），轻声 rms 0.004 仍算说话。
        var voiced = SpeechBoundaryDetector()
        voiced.observe(rms: 0.1, nowMs: 0)
        voiced.observe(rms: 0.1, nowMs: 40)
        #expect(voiced.lastVoicedAtMs == 40)
        voiced.observe(rms: 0.004, nowMs: 80)
        #expect(voiced.lastVoicedAtMs == 80)
    }
}
