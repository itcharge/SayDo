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
