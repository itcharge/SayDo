import Foundation
import Testing
@testable import SayDoCore

@Suite("VoiceInteractionState")
struct VoiceInteractionStateTests {
    private func startedState(
        tuning: VoiceTuning = VoiceTuning(),
        startAt: Int = 0,
        captureAt: Int = 10
    ) -> VoiceInteractionState {
        var state = VoiceInteractionState(tuning: tuning)
        _ = state.beginListening(nowMs: startAt)
        _ = state.captureStarted(nowMs: captureAt)
        return state
    }

    @Test("默认参数符合确认值")
    func defaultTuning() {
        let tuning = VoiceTuning()
        #expect(tuning.stableMs == 450)
        #expect(tuning.stablePartialCount == 2)
        #expect(tuning.silenceBoundaryMs == 400)
        #expect(tuning.textStableMs == 200)
        #expect(tuning.finalGraceMs == 2500)
        #expect(tuning.maxListeningMs == 60_000)
        #expect(tuning.minSegmentChars == 4)
        #expect(tuning.maxSegments == 12)
        #expect(tuning.streamingEnabled)
        #expect(!tuning.phraseFinalizationEnabled)
    }

    @Test("未到 2 条 partial 与 450ms 前不提交分句")
    func stableGateRequiresBothTimeAndPartials() {
        // 时间闸门：两条 partial 一致但不足 450ms 仍不提交。
        var state = startedState()
        #expect(state.partial(text: "打开 Edge，搜索", nowMs: 100).isEmpty)
        #expect(state.partial(text: "打开 Edge，搜索 B 站", nowMs: 150).isEmpty)
        #expect(state.tick(nowMs: 500).isEmpty)
        #expect(state.tick(nowMs: 549).isEmpty)
        #expect(state.committed.isEmpty)
        #expect(state.tick(nowMs: 550) == [.commitSegment("打开 Edge")])
        #expect(state.committed == ["打开 Edge"])
        #expect(state.snapshot.draft == "搜索 B 站")

        // 数量闸门：只有一条 partial 时，即使稳定时间已过也不提交。
        var single = startedState()
        #expect(single.partial(text: "打开 Edge，搜索", nowMs: 100).isEmpty)
        #expect(single.tick(nowMs: 1000).isEmpty)
        #expect(single.committed.isEmpty)
        #expect(single.partial(text: "打开 Edge，搜索 B 站", nowMs: 1050) == [.commitSegment("打开 Edge")])
    }

    @Test("连接词前可分句并保留后续文本")
    func connectorBoundary() {
        var state = startedState(tuning: VoiceTuning(stableMs: 0, stablePartialCount: 2))
        _ = state.partial(text: "打开 Edge 然后搜索 B 站", nowMs: 200)
        let second = state.partial(text: "打开 Edge 然后搜索 B 站 首页", nowMs: 220)
        #expect(second == [.commitSegment("打开 Edge")])
        #expect(state.snapshot.draft == "然后搜索 B 站 首页")
    }

    @Test("候选前缀被改写时重新计时，不提交旧分句")
    func revisionResetsCandidate() {
        var state = startedState(tuning: VoiceTuning(stableMs: 100, stablePartialCount: 2))
        _ = state.partial(text: "打开 Edge，搜索", nowMs: 100)
        _ = state.partial(text: "打开爱奇，搜索", nowMs: 200)
        #expect(state.tick(nowMs: 250).isEmpty)
        let committed = state.partial(text: "打开爱奇，搜索 B 站", nowMs: 300)
        #expect(committed == [.commitSegment("打开爱奇")])
    }

    @Test("无标点时不按停顿中途切句，收尾整句提交")
    func noMidSentenceCommitWithoutBoundary() {
        var state = startedState()
        // 「找到摇钱树」这类识别结果没有标点/连接词时，识别中途停顿不代表说完，
        // 不能切成「找到」「摇钱树」碎片；结束聆听后整句提交。
        #expect(state.partial(text: "找到", nowMs: 200).isEmpty)
        #expect(state.partial(text: "找到", nowMs: 300).isEmpty)
        #expect(state.tick(nowMs: 900).isEmpty)
        #expect(state.partial(text: "找到摇钱树", nowMs: 1000).isEmpty)
        #expect(state.partial(text: "找到摇钱树", nowMs: 1100).isEmpty)
        #expect(state.tick(nowMs: 4000).isEmpty)
        #expect(state.committed.isEmpty)
        _ = state.finishListening(nowMs: 4100)
        let effects = state.final(text: "找到摇钱树。", nowMs: 4200)
        let commits = effects.compactMap { effect -> String? in
            if case .commitSegment(let text) = effect { return text }
            return nil
        }
        #expect(commits == ["找到摇钱树"])
    }

    @Test("识别中途长时间无更新也不会把一句话切成碎片，final 按标点整句提交")
    func midSentenceRecognitionGapDoesNotSplit() {
        var state = startedState()
        _ = state.partial(text: "搜索凡人", nowMs: 200)
        _ = state.partial(text: "搜索凡人", nowMs: 300)
        // 识别引擎中途卡顿 4.8 秒没有新 partial，也不应提交半句。
        #expect(state.tick(nowMs: 5000).isEmpty)
        #expect(state.committed.isEmpty)
        _ = state.partial(text: "搜索凡人修仙传", nowMs: 5100)
        _ = state.partial(text: "搜索凡人修仙传。", nowMs: 5200)
        #expect(state.committed.isEmpty)
        _ = state.finishListening(nowMs: 5300)
        let effects = state.final(text: "搜索凡人修仙传。", nowMs: 5400)
        let commits = effects.compactMap { effect -> String? in
            if case .commitSegment(let text) = effect { return text }
            return nil
        }
        #expect(commits == ["搜索凡人修仙传"])
    }

    @Test("结束聆听后的最终转写按断句标点拆成多条分句依次提交")
    func finalSplitsRemainingTextByPunctuation() {
        var state = startedState()
        // 前半句带标点的候选稳定后边说边做提交。
        _ = state.partial(text: "打开浏览器，打开哔哩哔哩，搜索凡人修仙传", nowMs: 200)
        _ = state.partial(text: "打开浏览器，打开哔哩哔哩，搜索凡人修仙传", nowMs: 300)
        #expect(state.tick(nowMs: 750) == [.commitSegment("打开浏览器")])
        #expect(state.partial(text: "打开浏览器，打开哔哩哔哩，搜索凡人修仙传。", nowMs: 800).isEmpty)
        _ = state.finishListening(nowMs: 900)
        let effects = state.final(text: "打开浏览器，打开哔哩哔哩，搜索凡人修仙传。", nowMs: 1000)
        let commits = effects.compactMap { effect -> String? in
            if case .commitSegment(let text) = effect { return text }
            return nil
        }
        #expect(commits == ["打开哔哩哔哩", "搜索凡人修仙传"])
        #expect(effects.contains(.captureEnded(notice: nil, timedOut: false)))
    }

    @Test("没有任何中途提交时，最终转写仍按标点拆句送模型")
    func finalSplitsWholeSentenceWithoutStreamingCommits() {
        var state = startedState()
        _ = state.partial(text: "打开浏览器打开哔哩哔哩搜索凡人修仙传", nowMs: 200)
        _ = state.partial(text: "打开浏览器打开哔哩哔哩搜索凡人修仙传", nowMs: 300)
        #expect(state.tick(nowMs: 2000).isEmpty)
        #expect(state.committed.isEmpty)
        _ = state.finishListening(nowMs: 2100)
        let effects = state.final(text: "打开浏览器，打开哔哩哔哩，搜索凡人修仙传。", nowMs: 2200)
        let commits = effects.compactMap { effect -> String? in
            if case .commitSegment(let text) = effect { return text }
            return nil
        }
        #expect(commits == ["打开浏览器", "打开哔哩哔哩", "搜索凡人修仙传"])
    }

    @Test("说话停顿后按麦克风静音即时提交当前分句，不等结束聆听也不用标点")
    func silenceBoundaryCommitsWhileStillHolding() {
        var state = startedState()
        // 讯飞流式 partial 在 final 前几乎没有标点，只靠标点永远等不到中途提交。
        _ = state.partial(text: "打开浏览器", nowMs: 1000)
        #expect(state.audioRMS(0.1, nowMs: 1050).isEmpty)
        #expect(state.audioRMS(0.05, nowMs: 1090).isEmpty)
        // 用户停顿：麦克风安静 400ms 且文本稳定 200ms 后，立刻提交这一句。
        #expect(state.audioRMS(0.0005, nowMs: 1400).isEmpty)
        let commits = state.audioRMS(0.0005, nowMs: 1610)
        #expect(commits == [.commitSegment("打开浏览器")])
        #expect(state.phase == .listening)
        #expect(state.snapshot.draft.isEmpty)

        // 继续聆听说第二句：累计 partial 包含已提交前缀，只把新增部分作为下一句。
        _ = state.partial(text: "打开浏览器打开哔哩哔哩", nowMs: 1700)
        #expect(state.audioRMS(0.1, nowMs: 1750).isEmpty)
        #expect(state.audioRMS(0.05, nowMs: 1790).isEmpty)
        // 400ms 停顿阈值：最后语音帧 1790 → 2180 还差 10ms，2190 触发提交。
        #expect(state.audioRMS(0.0005, nowMs: 2180).isEmpty)
        #expect(state.audioRMS(0.0005, nowMs: 2190) == [.commitSegment("打开哔哩哔哩")])
        #expect(state.phase == .listening)

        // 第三句说完结束聆听：final 只补交尾句，已提交的两句不重复。
        _ = state.partial(text: "打开浏览器打开哔哩哔哩搜索凡人修仙传", nowMs: 2400)
        _ = state.finishListening(nowMs: 2900)
        let effects = state.final(text: "打开浏览器，打开哔哩哔哩，搜索凡人修仙传。", nowMs: 3000)
        let finalCommits = effects.compactMap { effect -> String? in
            if case .commitSegment(let text) = effect { return text }
            return nil
        }
        #expect(finalCommits == ["搜索凡人修仙传"])
        #expect(effects.contains(.captureEnded(notice: nil, timedOut: false)))
    }

    @Test("持续说话没有静音时不提前提交，识别滞后也不误切")
    func continuousSpeechDoesNotCommitOnSilence() {
        var state = startedState()
        _ = state.partial(text: "搜索凡人", nowMs: 200)
        // 用户一直在说话（有能量），即使识别结果 3 秒没更新也不提交。
        var now = 240
        while now <= 3400 {
            #expect(state.audioRMS(0.08, nowMs: now).isEmpty)
            now += 40
        }
        #expect(state.committed.isEmpty)
        _ = state.partial(text: "搜索凡人修仙传", nowMs: 3500)
        _ = state.finishListening(nowMs: 3600)
        let effects = state.final(text: "搜索凡人修仙传", nowMs: 3700)
        let commits = effects.compactMap { effect -> String? in
            if case .commitSegment(let text) = effect { return text }
            return nil
        }
        #expect(commits == ["搜索凡人修仙传"])
    }

    @Test("停顿提交要求识别文本已稳定，且过短草稿不提交")
    func silenceCommitRequiresStableTextAndMinimumLength() {
        var state = startedState()
        _ = state.partial(text: "打开", nowMs: 500)
        #expect(state.audioRMS(0.1, nowMs: 1000).isEmpty)
        #expect(state.audioRMS(0.1, nowMs: 1040).isEmpty)   // 持续 40ms 才确认开始说话
        // 文本在 1300ms 才更新：安静 400ms 在 1440ms 就满足，但文本要再稳定 200ms（到 1500ms）才提交。
        _ = state.partial(text: "打开浏览器", nowMs: 1300)
        #expect(state.audioRMS(0.0005, nowMs: 1499).isEmpty)
        #expect(state.audioRMS(0.0005, nowMs: 1500) == [.commitSegment("打开浏览器")])

        // 只说了「打开」两个字就停下：不足最短字数，不提交碎片，等 final 或后续补充。
        var short = startedState()
        _ = short.partial(text: "打开", nowMs: 500)
        #expect(short.audioRMS(0.1, nowMs: 550).isEmpty)
        #expect(short.audioRMS(0.1, nowMs: 590).isEmpty)
        #expect(short.audioRMS(0.0005, nowMs: 2000).isEmpty)
        #expect(short.committed.isEmpty)
    }

    @Test("关闭边说边做时音频能量不会触发中途提交")
    func silenceBoundaryDisabledWithStreamingOff() {
        var state = startedState(tuning: VoiceTuning(streamingEnabled: false))
        _ = state.partial(text: "打开浏览器", nowMs: 500)
        _ = state.audioRMS(0.1, nowMs: 550)
        _ = state.audioRMS(0.1, nowMs: 590)
        #expect(state.audioRMS(0.0005, nowMs: 2000).isEmpty)
        #expect(state.committed.isEmpty)
        _ = state.finishListening(nowMs: 2100)
        let effects = state.final(text: "打开浏览器", nowMs: 2200)
        #expect(effects.contains(.commitSegment("打开浏览器")))
    }

    @Test("引擎支持收句时：停顿只请求收句，用识别器最终结果按标点拆句")
    func silenceFlushRequestsPhraseFinal() {
        var state = startedState(tuning: VoiceTuning(phraseFinalizationEnabled: true))
        _ = state.partial(text: "帮我搜索B站", nowMs: 200)
        _ = state.audioRMS(0.1, nowMs: 500)
        _ = state.audioRMS(0.1, nowMs: 540)
        // 停顿 400ms 后只发 flushPhrase，不拿滞后的 partial 猜测提交（最后语音帧 540 → 940 触发）。
        #expect(state.audioRMS(0.0005, nowMs: 900).isEmpty)
        #expect(state.audioRMS(0.0005, nowMs: 940) == [.flushPhrase])
        // 等待收句期间不重复请求。
        #expect(state.audioRMS(0.0005, nowMs: 1600).isEmpty)

        // 讯飞对当前音频返回带标点的最终结果：按标点拆成两条分句。
        let commits = state.phraseFinal(text: "帮我搜索B站，打开凡人修仙传。", nowMs: 1200)
        let texts = commits.compactMap { effect -> String? in
            if case .commitSegment(let text) = effect { return text }
            return nil
        }
        #expect(texts == ["帮我搜索B站", "打开凡人修仙传"])
        #expect(state.snapshot.draft.isEmpty)
        #expect(state.phase == .listening)

        // 新一句从新的识别会话开始，partial 内容只属于新句。
        _ = state.partial(text: "并用播放", nowMs: 1300)
        #expect(state.snapshot.draft == "并用播放")
        _ = state.finishListening(nowMs: 1400)
        let effects = state.final(text: "并用播放器打开。", nowMs: 1500)
        let finalCommits = effects.compactMap { effect -> String? in
            if case .commitSegment(let text) = effect { return text }
            return nil
        }
        #expect(finalCommits == ["并用播放器打开"])
        #expect(effects.contains(.captureEnded(notice: nil, timedOut: false)))
    }

    @Test("真实底噪（rms 0.0058）下说完一句停顿 400ms 后很快请求收句")
    func realAmbientNoiseStillFlushesPhrase() {
        // 复现 2026-12-17 23:17 真机日志：环境底噪 rms≈0.0057，说话峰值 rms≈0.03–0.05。
        // 旧实现里噪声底停在 -50 dB 左右，底噪高于释放阈值，说完一句后永远等不到停顿收句。
        var state = startedState(tuning: VoiceTuning(phraseFinalizationEnabled: true))
        var now = 20
        while now < 520 {
            #expect(state.audioRMS(0.0058, nowMs: now).isEmpty)
            now += 40
        }
        _ = state.partial(text: "使用浏览器打开", nowMs: 700)
        while now < 1400 {
            #expect(state.audioRMS(0.04, nowMs: now).isEmpty)
            now += 40
        }
        // 说话结束回到环境底噪：400ms 停顿阈值 + 一帧采样内应触发收句。
        var flushed = false
        let deadline = now + 520
        while now <= deadline {
            if state.audioRMS(0.0058, nowMs: now).contains(.flushPhrase) {
                flushed = true
                break
            }
            now += 40
        }
        #expect(flushed)
    }

    @Test("收句后尾句为空时结束聆听正常完成，不提示最后一段没听清")
    func phraseFinalThenEmptyTailEndsCleanly() {
        var state = startedState(tuning: VoiceTuning(phraseFinalizationEnabled: true))
        _ = state.partial(text: "打开浏览器", nowMs: 200)
        _ = state.audioRMS(0.1, nowMs: 500)
        _ = state.audioRMS(0.1, nowMs: 540)
        #expect(state.audioRMS(0.0005, nowMs: 1060) == [.flushPhrase])
        let commits = state.phraseFinal(text: "打开浏览器。", nowMs: 1150)
        #expect(commits == [.commitSegment("打开浏览器")])
        #expect(state.finishListening(nowMs: 1300) == [.finishCapture])
        let effects = state.final(text: "", nowMs: 1400)
        #expect(effects == [.captureEnded(notice: nil, timedOut: false)])
        #expect(state.phase == .idle)
    }

    @Test("请求收句后来不及等最终结果就结束聆听：final 仍按标点拆句提交")
    func releaseBeforePhraseFinalUsesFinalResult() {
        var state = startedState(tuning: VoiceTuning(phraseFinalizationEnabled: true))
        _ = state.partial(text: "打开浏览器打开哔哩哔哩", nowMs: 200)
        _ = state.audioRMS(0.1, nowMs: 500)
        _ = state.audioRMS(0.1, nowMs: 540)
        #expect(state.audioRMS(0.0005, nowMs: 1060) == [.flushPhrase])
        #expect(state.finishListening(nowMs: 1100) == [.finishCapture])
        let effects = state.final(text: "打开浏览器，打开哔哩哔哩。", nowMs: 1200)
        let commits = effects.compactMap { effect -> String? in
            if case .commitSegment(let text) = effect { return text }
            return nil
        }
        #expect(commits == ["打开浏览器", "打开哔哩哔哩"])
        #expect(effects.contains(.captureEnded(notice: nil, timedOut: false)))
    }

    @Test("引擎支持收句时不再根据 partial 里的标点提前提交")
    func phraseFinalizationSkipsPartialPunctuationCommit() {
        var state = startedState(tuning: VoiceTuning(phraseFinalizationEnabled: true))
        _ = state.partial(text: "打开 Edge，搜索", nowMs: 100)
        _ = state.partial(text: "打开 Edge，搜索 B 站", nowMs: 150)
        #expect(state.tick(nowMs: 1000).isEmpty)
        #expect(state.committed.isEmpty)
    }

    @Test("收句结果超过最大分句数时停止采集")
    func phraseFinalRespectsMaxSegments() {
        var state = startedState(tuning: VoiceTuning(maxSegments: 2, phraseFinalizationEnabled: true))
        _ = state.audioRMS(0.1, nowMs: 500)
        _ = state.audioRMS(0.1, nowMs: 540)
        #expect(state.audioRMS(0.0005, nowMs: 1060) == [.flushPhrase])
        let effects = state.phraseFinal(text: "打开浏览器，打开哔哩哔哩，搜索凡人修仙传。", nowMs: 1200)
        #expect(effects == [.commitSegment("打开浏览器"), .commitSegment("打开哔哩哔哩"), .finishCapture])
        #expect(state.phase == .finalizing)
        let finalEffects = state.final(text: "", nowMs: 1300)
        if case .captureEnded(let notice, _)? = finalEffects.last {
            #expect(notice?.contains("最多 2 段") == true)
        } else {
            Issue.record("应提示达到分句上限，实际：\(finalEffects)")
        }
    }

    @Test("关闭边说边做后只在 final 整体提交")
    func streamingDisabledOnlyCommitsFinal() {
        var state = startedState(tuning: VoiceTuning(streamingEnabled: false))
        _ = state.partial(text: "打开 Edge，搜索", nowMs: 200)
        _ = state.partial(text: "打开 Edge，搜索 B 站", nowMs: 250)
        #expect(state.tick(nowMs: 1000).isEmpty)
        #expect(state.committed.isEmpty)
        #expect(state.finishListening(nowMs: 1100) == [.finishCapture])
        let effects = state.final(text: "打开 Edge，搜索 B 站", nowMs: 1200)
        #expect(effects.contains(.commitSegment("打开 Edge，搜索 B 站")))
        #expect(effects.contains(.captureEnded(notice: nil, timedOut: false)))
        #expect(state.phase == .idle)
    }

    @Test("结束聆听后 final 只补最后一段，迟到的 final 被忽略")
    func finalOnlySubmitsTailOnce() {
        var state = startedState()
        _ = state.partial(text: "打开 Edge，搜索", nowMs: 200)
        _ = state.partial(text: "打开 Edge，搜索 B 站", nowMs: 220)
        _ = state.tick(nowMs: 700)
        #expect(state.committed == ["打开 Edge"])

        #expect(state.finishListening(nowMs: 900) == [.finishCapture])
        #expect(state.phase == .finalizing)
        let effects = state.final(text: "打开 Edge，搜索 B 站", nowMs: 1000)
        #expect(effects.contains(.commitSegment("搜索 B 站")))
        #expect(effects.contains(.captureEnded(notice: nil, timedOut: false)))
        #expect(!effects.contains(.commitSegment("打开 Edge")))
        #expect(state.phase == .idle)
        #expect(state.final(text: "打开 Edge，搜索 B 站", nowMs: 1100).isEmpty)
    }

    @Test("final 去掉标点也能匹配已提交前缀")
    func finalPunctuationDifferenceMatches() {
        var state = startedState(tuning: VoiceTuning(stableMs: 100, stablePartialCount: 2))
        _ = state.partial(text: "打开 Edge，搜索", nowMs: 100)
        _ = state.partial(text: "打开 Edge，搜索 B 站", nowMs: 120)
        #expect(state.tick(nowMs: 200) == [.commitSegment("打开 Edge")])
        _ = state.finishListening(nowMs: 220)
        let effects = state.final(text: "打开 Edge 搜索 B 站", nowMs: 260)
        #expect(!effects.contains(where: { if case .conflict = $0 { return true } else { return false } }))
        #expect(effects.contains(.commitSegment("搜索 B 站")))
    }

    @Test("final 改写已提交前缀时不判冲突，只补交未被改写的尾段")
    func finalRevisionSubmitsTailWithoutConflict() {
        var state = startedState(tuning: VoiceTuning(stableMs: 100, stablePartialCount: 2))
        _ = state.partial(text: "打开艾奇，搜索", nowMs: 100)
        _ = state.partial(text: "打开艾奇，搜索 B 站", nowMs: 120)
        #expect(state.tick(nowMs: 200) == [.commitSegment("打开艾奇")])
        _ = state.finishListening(nowMs: 220)
        let effects = state.final(text: "打开爱奇，搜索 B 站", nowMs: 260)
        #expect(!effects.contains(where: { if case .conflict = $0 { return true } else { return false } }))
        #expect(effects.contains(.commitSegment("搜索 B 站")))
        #expect(!effects.contains(.commitSegment("打开艾奇")))
        #expect(effects.contains(.captureEnded(notice: nil, timedOut: false)))
        #expect(state.phase == .idle)
    }

    @Test("讯飞同音改写已提交内容时 final 对齐后补交剩余尾段")
    func finalHomophoneRevisionSubmitsTail() {
        var state = startedState(tuning: VoiceTuning(stableMs: 100, stablePartialCount: 2))
        _ = state.partial(text: "打开微信摇钱树，", nowMs: 100)
        _ = state.partial(text: "打开微信摇钱树，给他", nowMs: 120)
        #expect(state.tick(nowMs: 200) == [.commitSegment("打开微信摇钱树")])
        _ = state.finishListening(nowMs: 220)
        // 讯飞 wpgs 动态修正：已提交的“摇钱树”在 final 里被改成“姚先树”，后面还有没说过的新内容。
        let effects = state.final(text: "打开微信姚先树给他发一个消息", nowMs: 260)
        #expect(!effects.contains(where: { if case .conflict = $0 { return true } else { return false } }))
        #expect(effects.contains(.commitSegment("给他发一个消息")))
        #expect(effects.contains(.captureEnded(notice: nil, timedOut: false)))
        #expect(state.phase == .idle)
    }

    @Test("final 删字改写已提交内容时仍能对齐补交尾段")
    func finalDeletionRevisionSubmitsTail() {
        var state = startedState(tuning: VoiceTuning(stableMs: 100, stablePartialCount: 2))
        _ = state.partial(text: "打开微信找到了摇钱树，", nowMs: 100)
        _ = state.partial(text: "打开微信找到了摇钱树，给他", nowMs: 120)
        #expect(state.tick(nowMs: 200) == [.commitSegment("打开微信找到了摇钱树")])
        _ = state.finishListening(nowMs: 220)
        let effects = state.final(text: "打开微信找到摇钱树给他发消息", nowMs: 260)
        #expect(!effects.contains(where: { if case .conflict = $0 { return true } else { return false } }))
        #expect(effects.contains(.commitSegment("给他发消息")))
        #expect(effects.contains(.captureEnded(notice: nil, timedOut: false)))
        #expect(state.phase == .idle)
    }

    @Test("final 改写已提交内容且没有新内容时不产生额外分句")
    func finalRevisionWithoutTailCommitsNothing() {
        var state = startedState(tuning: VoiceTuning(stableMs: 100, stablePartialCount: 2))
        _ = state.partial(text: "打开微信摇钱树，", nowMs: 100)
        _ = state.partial(text: "打开微信摇钱树，", nowMs: 120)
        #expect(state.tick(nowMs: 200) == [.commitSegment("打开微信摇钱树")])
        _ = state.finishListening(nowMs: 220)
        let effects = state.final(text: "打开微信姚先树", nowMs: 260)
        #expect(!effects.contains(where: { if case .commitSegment = $0 { return true } else { return false } }))
        #expect(effects == [.captureEnded(notice: nil, timedOut: false)])
        #expect(state.phase == .idle)
    }

    @Test("收尾超时丢弃未确认尾段")
    func finalTimeoutDiscardsTail() {
        var state = startedState()
        _ = state.partial(text: "打开", nowMs: 200)
        #expect(state.finishListening(nowMs: 500) == [.finishCapture])
        #expect(state.tick(nowMs: 2999).isEmpty)
        let effects = state.tick(nowMs: 3000)
        #expect(effects == [.captureEnded(notice: "没听清，请再点击语音按钮说话。", timedOut: true)])
        #expect(state.phase == .idle)
        #expect(state.final(text: "打开", nowMs: 3100).isEmpty)
    }

    @Test("取消立即清空草稿与待提交分句")
    func cancelClearsEverything() {
        var state = startedState()
        _ = state.partial(text: "打开 Edge，搜索", nowMs: 200)
        let effects = state.cancel(nowMs: 300)
        #expect(effects == [.cancelCapture, .cancelled])
        #expect(state.phase == .idle)
        #expect(state.draft.isEmpty)
        #expect(state.committed.isEmpty)
    }

    @Test("preparing 阶段取消采集并回到 idle")
    func cancelDuringPreparing() {
        var state = VoiceInteractionState()
        _ = state.beginListening(nowMs: 0)
        #expect(state.phase == .preparing)
        let effects = state.cancel(nowMs: 220)
        #expect(effects == [.cancelCapture, .cancelled])
        #expect(state.phase == .idle)
    }

    @Test("达到最多分句数后停止采集且不再提交额外尾段")
    func maxSegmentsStopsCapture() {
        let tuning = VoiceTuning(stableMs: 50, stablePartialCount: 2, finalGraceMs: 200, maxSegments: 2)
        var state = startedState(tuning: tuning)
        _ = state.partial(text: "打开 Edge，搜索", nowMs: 100)
        _ = state.partial(text: "打开 Edge，搜索 B 站", nowMs: 120)
        #expect(state.tick(nowMs: 200) == [.commitSegment("打开 Edge")])

        _ = state.partial(text: "打开 Edge，搜索 B 站，打开网页", nowMs: 300)
        _ = state.partial(text: "打开 Edge，搜索 B 站，打开网页 首页", nowMs: 320)
        let effects = state.tick(nowMs: 400)
        #expect(effects == [.commitSegment("搜索 B 站"), .finishCapture])
        #expect(state.phase == .finalizing)

        let finalEffects = state.final(text: "打开 Edge，搜索 B 站，打开网页 首页", nowMs: 450)
        #expect(!finalEffects.contains(where: { if case .commitSegment = $0 { return true } else { return false } }))
        if case .captureEnded(let notice, _)? = finalEffects.last {
            #expect(notice?.contains("最多 2 段") == true)
        } else {
            Issue.record("应提示达到分句上限，实际：\(finalEffects)")
        }
    }

    @Test("最长聆听时间到达后停止采集并等待 final")
    func maxListeningEndsCapture() {
        let tuning = VoiceTuning(finalGraceMs: 200, maxListeningMs: 1000)
        var state = VoiceInteractionState(tuning: tuning)
        _ = state.beginListening(nowMs: 0)
        _ = state.captureStarted(nowMs: 20)
        #expect(state.tick(nowMs: 1019).isEmpty)
        let effects = state.tick(nowMs: 1020)
        #expect(effects == [.finishCapture])
        #expect(state.phase == .finalizing)
        let finalEffects = state.final(text: "打开访达", nowMs: 1100)
        #expect(finalEffects.contains(.commitSegment("打开访达")))
    }

    @Test("点击语音按钮直接进入准备与聆听")
    func clickBeginsListening() {
        var state = VoiceInteractionState()
        #expect(state.beginListening(nowMs: 1000).isEmpty)
        #expect(state.phase == .preparing)
        #expect(state.captureStarted(nowMs: 1050).isEmpty)
        #expect(state.phase == .listening)
        #expect(state.snapshot.elapsedMs == 0)
        _ = state.tick(nowMs: 1150)
        #expect(state.snapshot.elapsedMs == 100)
    }

    @Test("点击聆听中再次点击取消：立即回到 idle 并清空状态")
    func clickCancelReturnsToIdle() {
        var state = VoiceInteractionState()
        _ = state.beginListening(nowMs: 0)
        _ = state.captureStarted(nowMs: 50)
        _ = state.partial(text: "打开浏览器", nowMs: 100)
        let effects = state.cancel(nowMs: 150)
        #expect(effects == [.cancelCapture, .cancelled])
        #expect(state.phase == .idle)
        #expect(state.draft.isEmpty)
    }

    @Test("点击聆听中准备阶段取消也会清空回到 idle")
    func clickCancelDuringPreparing() {
        var state = VoiceInteractionState()
        _ = state.beginListening(nowMs: 0)
        #expect(state.phase == .preparing)
        let effects = state.cancel(nowMs: 20)
        #expect(effects == [.cancelCapture, .cancelled])
        #expect(state.phase == .idle)
    }

    @Test("点击聆听超时后按最长聆听时间收尾")
    func clickListeningRespectsMaxListeningTime() {
        let tuning = VoiceTuning(finalGraceMs: 200, maxListeningMs: 1000)
        var state = VoiceInteractionState(tuning: tuning)
        _ = state.beginListening(nowMs: 0)
        _ = state.captureStarted(nowMs: 20)
        #expect(state.tick(nowMs: 1019).isEmpty)
        let effects = state.tick(nowMs: 1020)
        #expect(effects == [.finishCapture])
        #expect(state.phase == .finalizing)
        let finalEffects = state.final(text: "打开访达", nowMs: 1100)
        #expect(finalEffects.contains(.commitSegment("打开访达")))
        #expect(state.phase == .idle)
    }

    @Test("整段式引擎：点击按钮结束聆听并等待最终转写")
    func clickFinishListeningAwaitsFinal() {
        var state = VoiceInteractionState(tuning: VoiceTuning(streamingEnabled: false))
        _ = state.beginListening(nowMs: 0)
        _ = state.captureStarted(nowMs: 20)
        #expect(state.finishListening(nowMs: 200) == [.finishCapture])
        #expect(state.phase == .finalizing)
        // 收尾阶段再点按钮不产生额外效果。
        #expect(state.finishListening(nowMs: 220).isEmpty)
        let effects = state.final(text: "打开浏览器，搜索凡人修仙传", nowMs: 300)
        #expect(effects.contains(.commitSegment("打开浏览器，搜索凡人修仙传")))
        #expect(effects.contains(.captureEnded(notice: nil, timedOut: false)))
        #expect(state.phase == .idle)
    }

    @Test("采集失败携带是否已有已提交分句")
    func captureFailureReportsCommittedFlag() {
        var state = startedState(tuning: VoiceTuning(stableMs: 50, stablePartialCount: 2))
        _ = state.partial(text: "打开 Edge，搜索", nowMs: 100)
        _ = state.partial(text: "打开 Edge，搜索 B 站", nowMs: 120)
        _ = state.tick(nowMs: 200)
        #expect(state.commitCountForTesting == 1)
        let effects = state.captureFailed(message: "麦克风断开", nowMs: 300)
        #expect(effects == [.failed("麦克风断开", hadCommittedSegments: true)])
        #expect(state.phase == .idle)
    }
}

private extension VoiceInteractionState {
    var commitCountForTesting: Int { committed.count }
    var isFinalizingForTesting: Bool { phase == .finalizing }
}

@Suite("VoiceSessionQueue")
struct VoiceSessionQueueTests {
    @Test("分句严格串行执行，前一段结束后才取下一段")
    func serialExecution() {
        var queue = VoiceSessionQueue()
        let first = queue.enqueue("打开 Edge")
        let second = queue.enqueue("搜索 B 站")
        #expect(queue.nextQueued?.id == first)
        queue.markRunning(first)
        #expect(queue.nextQueued == nil)
        #expect(queue.activeSegment?.id == first)
        queue.markCompleted(first, detail: "已打开")
        #expect(queue.nextQueued?.id == second)
    }

    @Test("累积指令把截至当前段的分句拼成完整任务")
    func cumulativeInstructionIncludesPrecedingSegments() {
        var queue = VoiceSessionQueue()
        let first = queue.enqueue("打开微信")
        let second = queue.enqueue("找到摇钱树")
        let third = queue.enqueue("给他发一个消息")
        #expect(queue.cumulativeInstruction(upTo: first) == "打开微信")
        #expect(queue.cumulativeInstruction(upTo: second) == "打开微信，找到摇钱树")
        #expect(queue.cumulativeInstruction(upTo: third) == "打开微信，找到摇钱树，给他发一个消息")
        #expect(queue.cumulativeInstruction(upTo: UUID()) == "")
    }

    @Test("前序执行情况上下文包含每段结果，且不包含当前段与后续排队段")
    func priorContextCarriesResultsOfPreviousSegments() {
        var queue = VoiceSessionQueue()
        let first = queue.enqueue("打开浏览器")
        let second = queue.enqueue("打开哔哩哔哩")
        let third = queue.enqueue("搜索凡人修仙传")
        _ = queue.enqueue("后续待执行")
        queue.markRunning(first)
        queue.markCompleted(first, detail: "已打开 Safari 浏览器。")
        queue.markRunning(second)
        queue.markFailed(second, detail: "画面未变化，停止空转")

        let context = queue.priorContext(upTo: third)
        #expect(context.contains("第 1 段「打开浏览器」已完成（结果：已打开 Safari 浏览器。）"))
        #expect(context.contains("第 2 段「打开哔哩哔哩」未完成（画面未变化，停止空转）"))
        #expect(!context.contains("搜索凡人修仙传"))
        #expect(!context.contains("后续待执行"))
        #expect(queue.priorContext(upTo: first).isEmpty)
    }

    @Test("前序分句失败但后续分句仍会执行")
    func nextQueuedAvailableAfterFailure() {
        var queue = VoiceSessionQueue()
        let first = queue.enqueue("打开微信")
        _ = queue.enqueue("找到")
        _ = queue.enqueue("摇钱树")
        queue.markRunning(first)
        queue.markCompleted(first)
        if let second = queue.nextQueued {
            queue.markRunning(second.id)
            queue.markFailed(second.id, detail: "片段不完整")
        } else {
            Issue.record("应能取到第二段")
        }
        // 失败后不取消排队分句，下一段（带更完整累积指令）仍可继续。
        #expect(queue.nextQueued?.text == "摇钱树")
    }

    @Test("危险操作等待确认时阻塞后续分句")
    func riskBarrierBlocksQueue() {
        var queue = VoiceSessionQueue()
        let first = queue.enqueue("打开邮件")
        let second = queue.enqueue("删除草稿")
        let third = queue.enqueue("关闭窗口")
        queue.markRunning(first)
        queue.markCompleted(first)
        queue.markRunning(second)
        queue.markAwaitingApproval(second)
        #expect(queue.nextQueued == nil)
        #expect(queue.awaitingApprovalID == second)
        #expect(queue.pendingCount == 1)
        #expect(queue.activeSegment?.id == second)

        // 允许后继续当前段，完成后才轮到后续分句。
        queue.markRunning(second)
        queue.markCompleted(second)
        #expect(queue.nextQueued?.id == third)
    }

    @Test("打断时取消未完成分句但保留已完成结果")
    func cancelUnfinishedKeepsCompleted() {
        var queue = VoiceSessionQueue()
        let first = queue.enqueue("打开邮件")
        let second = queue.enqueue("删除草稿")
        let third = queue.enqueue("关闭窗口")
        queue.markRunning(first)
        queue.markCompleted(first, detail: "完成")
        queue.markRunning(second)
        queue.markAwaitingApproval(second)
        let cancelled = queue.cancelAllUnfinished(detail: "用户打断")
        #expect(cancelled == 2)
        #expect(queue.segments.first?.status == .completed)
        #expect(queue.segments[1].status == .cancelled)
        #expect(queue.segments[2].status == .cancelled)
        #expect(queue.activeID == nil)
        #expect(!queue.hasUnfinished)

        // 打断后的新任务（如非危险操作）可以立即入队执行。
        let replacement = queue.enqueue("打开设置")
        #expect(queue.nextQueued?.id == replacement)
        _ = third
    }

    @Test("只取消排队分句时不影响等待确认的当前分句")
    func cancelQueuedPreservesActive() {
        var queue = VoiceSessionQueue()
        let first = queue.enqueue("删除草稿")
        let second = queue.enqueue("关闭窗口")
        queue.markRunning(first)
        queue.markAwaitingApproval(first)
        let count = queue.cancelQueued()
        #expect(count == 1)
        #expect(queue.awaitingApprovalID == first)
        #expect(queue.segments[1].status == .cancelled)
        _ = second
    }
}
