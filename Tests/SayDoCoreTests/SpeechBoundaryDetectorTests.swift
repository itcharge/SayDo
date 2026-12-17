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

    @Test("高底噪环境：稳态底噪会被学成环境噪声，说话结束后仍能判定静音")
    func highAmbientNoiseRecoversSilenceBoundary() {
        // 模拟 23:03 日志现场：麦克风底噪 rms≈0.006（约 -44 dBFS），
        // 高于固定下限 -48 dBFS，旧逻辑会立刻假触发 voiced 并永远无法释放。
        var detector = SpeechBoundaryDetector()
        var now = 0
        // 1) 先持续 3 秒底噪。
        while now < 3000 {
            detector.observe(rms: 0.006, nowMs: now)
            now += 40
        }
        let ambientDb = Float(20 * log10(0.006))
        // 噪声底已上移到真实底噪附近，而不是停留在 -55 / 被压到更低。
        #expect(abs(detector.noiseFloorDb - ambientDb) < 1.5)

        // 2) 说话 900ms（帧间有起伏，不能被当成平稳背景）。
        let speechStart = now
        var lastSpeechMs = speechStart
        var i = 0
        while now < speechStart + 900 {
            detector.observe(rms: i % 2 == 0 ? 0.03 : 0.07, nowMs: now)
            lastSpeechMs = now
            now += 40
            i += 1
        }
        #expect(detector.hasVoiced)
        #expect(detector.lastVoicedAtMs == lastSpeechMs)

        // 3) 说话结束后回到高底噪：释放阈值已高于底噪，能正常计时静音。
        let afterSpeech = lastSpeechMs
        while now <= afterSpeech + 700 {
            detector.observe(rms: 0.006, nowMs: now)
            now += 40
        }
        #expect(detector.lastVoicedAtMs == lastSpeechMs)
        #expect(!detector.quiet(at: afterSpeech + 200, atLeast: 520))
        #expect(detector.quiet(at: afterSpeech + 520, atLeast: 520))
    }

    @Test("高底噪且电平抖动：起始被底噪误触发 voiced 后仍能学成背景并在停顿后判定静音")
    func jitteryAmbientNoiseAfterFalseOnsetStillRecoversQuiet() {
        // 00:29 现场：初始噪声底 -55 dB，底噪 rms≈0.0071（-43 dB）连续越过起始阈值 -45 dB 误触发 voiced；
        // 底噪在 0.0035~0.0075 之间抖动（极差约 6.6 dB > 旧 steadySpread 4 dB），旧逻辑永远学不成背景，
        // voiced 无法释放，停顿 9 秒也没有静音边界（只能等识别器服务端自己 final）。
        var detector = SpeechBoundaryDetector()
        let levels: [Float] = [0.0071, 0.0065, 0.004, 0.0075, 0.0035, 0.006, 0.0045, 0.007]
        var idx = 0
        func noise() -> Float {
            defer { idx += 1 }
            return levels[idx % levels.count]
        }
        var now = 0
        while now < 1200 {
            detector.observe(rms: noise(), nowMs: now)
            now += 40
        }
        #expect(detector.hasVoiced, "高底噪会先误触发 voiced")
        #expect(detector.noiseFloorDb > -48, "底噪应被学成环境噪声（而不是停在初始 -55）")

        // 说话 800ms 后停下回到抖动底噪。
        var lastSpeechMs = now
        while now < 2000 {
            detector.observe(rms: 0.03, nowMs: now)
            lastSpeechMs = now
            now += 40
        }
        let after = lastSpeechMs
        while now <= after + 1600 {
            detector.observe(rms: noise(), nowMs: now)
            now += 40
        }
        #expect(detector.quiet(at: after + 1600, atLeast: 520), "停顿后应判定静音，静音边界才能触发收句")
    }

    @Test("稳态说话音量不会被学成环境底噪")
    func steadySpeechLevelIsNotLearnedAsNoise() {
        var detector = SpeechBoundaryDetector()
        var now = 0
        var lastVoiced = 0
        // 恒定 rms 0.03（约 -30.5 dBFS）已高于 steadyMaxDb，属于说话音量。
        while now < 2000 {
            detector.observe(rms: 0.03, nowMs: now)
            lastVoiced = now
            now += 40
        }
        #expect(detector.hasVoiced)
        #expect(detector.lastVoicedAtMs == lastVoiced)
        #expect(detector.noiseFloorDb <= -54)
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
