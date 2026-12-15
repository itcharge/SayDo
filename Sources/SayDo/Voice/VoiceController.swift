import AppKit
import Foundation
import SayDoCore

/// 原生语音交互协调器：连接麦克风按钮、本地语音引擎与 HUD 状态机。
@MainActor
final class VoiceController {
    private weak var model: AppModel?
    /// 测试/调试用：显式注入引擎时优先使用；正常运行时按设置里的识别引擎动态创建。
    private let speechEngineOverride: (any SpeechEngine)?
    private var state = VoiceInteractionState()

    private var session: (any SpeechSession)?
    private var sessionGeneration = 0
    private var startTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var tickerTimer: Timer?
    /// 采集启动看门狗：超过该时刻仍没有拿到 session 就报错收尾，避免卡在"准备中"。
    private var startDeadlineMs: Int?

    private var lastPublishedPhase: VoiceCapturePhase = .idle
    private var currentLevel: Float = 0
    /// 进入聆听的时刻，用于忽略双击/误触立即取消。
    private var clickStartedAtMs = 0
    /// 聆听开始后多久内的再次点击视为误触。
    private static let clickToggleDebounceMs = 350
    /// 麦克风启动的超时时间，避免权限弹窗或引擎异常时 HUD 永久停在"正在准备麦克风…"。
    private static let captureStartTimeoutMs = 6_000

    init(model: AppModel, speechEngine: (any SpeechEngine)? = nil) {
        self.model = model
        self.speechEngineOverride = speechEngine
    }

    private var engineLogName: String {
        if speechEngineOverride != nil { return "override" }
        switch model?.voiceEnginePreference ?? .xfyun {
        case .xfyun: return "xfyun"
        case .openAI: return "openai"
        }
    }

    private func makeSpeechEngine() -> any SpeechEngine {
        if let speechEngineOverride { return speechEngineOverride }
        switch model?.voiceEnginePreference ?? .xfyun {
        case .xfyun:
            return XfyunSpeechEngine(config: model?.xfyunConfig ?? XfyunConfig())
        case .openAI:
            return OpenAIVoiceEngine(config: model?.openAIVoiceConfig ?? OpenAIVoiceConfig())
        }
    }

    /// OpenAI 语音直连是结束聆听后整段上传，等待模型返回需要更长时间。
    private static let openAIFinalGraceMs = 20_000

    private func configuredFinalGraceMs(for engine: VoiceEnginePreference) -> Int {
        engine == .openAI ? Self.openAIFinalGraceMs : VoiceTuning().finalGraceMs
    }

    // MARK: - Voice button entry

    /// HUD 语音按钮：点击式切换。空闲时点击进入持续聆听；聆听中再次点击取消（或对整段式引擎结束聆听）。
    func handleVoiceButtonClick() {
        guard let model else { return }
        if state.phase == .idle {
            beginSession()
            return
        }
        // 防误触：刚点完开始（或双击）时忽略紧跟着的第二次点击。
        guard nowMs() - clickStartedAtMs >= Self.clickToggleDebounceMs else {
            DiagnosticLog.info("voice", "voice button second click ignored during debounce")
            return
        }
        switch state.phase {
        case .preparing:
            cancelCaptureFromUser()
        case .listening:
            if model.voiceClickToggleFinishes {
                finishListeningFromUser()
            } else {
                cancelCaptureFromUser()
            }
        case .finalizing, .idle:
            // 正在识别最后一句/收尾，忽略点击。
            return
        }
    }

    /// 权限检查 + 进入状态机 + 预热采集。
    private func beginSession() {
        guard let model else { return }

        // 麦克风权限未就绪时不进入流程：系统权限弹窗会占用主 RunLoop 模态循环，
        // 状态机会整体停转，HUD 就会卡在"正在准备麦克风…"。
        // 这里改为先弹出权限请求并展示提示，用户授权后再开始语音输入。
        let permissions = SystemPermissions.snapshot()
        guard permissions.isReadyForVoice else {
            requestMissingVoicePermissions(permissions)
            model.voicePermissionsUnavailable(microphone: permissions.microphone)
            return
        }
        guard SystemPermissions.hasAudioInputDevice() else {
            model.voiceInputDeviceUnavailable()
            return
        }

        if state.phase == .idle {
            state.setStreamingEnabled(model.voiceStreamingEnabled)
            if speechEngineOverride == nil {
                state.setFinalGraceMs(configuredFinalGraceMs(for: model.voiceEnginePreference))
            }
        }
        currentLevel = 0

        let now = nowMs()
        clickStartedAtMs = now
        let initialEffects = state.beginListening(nowMs: now)
        if !initialEffects.isEmpty {
            handle(effects: initialEffects)
        }
        model.prepareForVoiceSession()
        ensureTicker()
        publishState()

        startCapture()
    }

    /// 权限未决定时触发系统授权弹窗；已被拒绝则不再请求，由界面提示用户去系统设置开启。
    private func requestMissingVoicePermissions(_ permissions: PermissionsSnapshot) {
        let micNeedsPrompt = permissions.microphone == .notDetermined
        guard micNeedsPrompt else { return }
        DiagnosticLog.info("voice", "request voice permissions micNotDetermined=\(micNeedsPrompt)")
        let work = Task { @MainActor [weak self] in
            _ = await SystemPermissions.promptMicrophone()
            let snapshot = SystemPermissions.snapshot()
            DiagnosticLog.info(
                "voice",
                "voice permission prompt finished mic=\(snapshot.microphone.rawValue)"
            )
            if snapshot.isReadyForVoice {
                self?.model?.voicePermissionsDidBecomeReady()
            }
        }
        _ = work
    }

    /// Esc 或取消按钮：只有正在采集/收尾时才响应。
    func handleEscape() {
        guard state.phase != .idle else { return }
        cancelCaptureFromUser()
    }

    /// AppModel 停止任务时调用，用于中断正在采集的语音。
    func cancelFromUser() {
        guard state.phase != .idle else { return }
        cancelCaptureFromUser()
    }

    private func cancelCaptureFromUser() {
        let effects = state.cancel(nowMs: nowMs())
        handle(effects: effects)
        publishState()
    }

    /// 点击式聆听里对「整段式」引擎结束聆听并等待最终转写（不丢弃已说内容）。
    private func finishListeningFromUser() {
        let effects = state.finishListening(nowMs: nowMs())
        guard !effects.isEmpty else { return }
        handle(effects: effects)
        publishState()
    }

    /// AppModel 已决定结束本次语音（失败/停止/拒绝），仅静默清理采集，不再回调 AppModel。
    func abortFromModel() {
        cleanupCapture()
        stopTicker()
        state.reset()
        lastPublishedPhase = .idle
        currentLevel = 0
        if let model {
            var voice = model.voice
            voice.phase = .idle
            voice.draft = ""
            voice.level = 0
            voice.elapsedMs = 0
            if voice != model.voice { model.voice = voice }
        }
    }

    func shutdown() {
        cleanupCapture()
        stopTicker()
    }

    // MARK: - Speech capture

    private func startCapture() {
        guard startTask == nil, session == nil else { return }
        guard let model else { return }

        sessionGeneration &+= 1
        let token = sessionGeneration
        let locale = model.voiceLocalePreference.locale
        let needsPrompt = !SystemPermissions.microphone().isGranted

        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if needsPrompt {
                DiagnosticLog.info("voice", "voice permission prompt")
                if SystemPermissions.microphone() == .notDetermined {
                    _ = await SystemPermissions.promptMicrophone()
                }
                guard token == self.sessionGeneration, !Task.isCancelled else { return }
            }

            let mic = SystemPermissions.microphone()
            guard mic.isGranted else {
                guard token == self.sessionGeneration else { return }
                self.startTask = nil
                self.handleStartFailure(message: VoiceEngineError.microphonePermissionDenied.errorDescription ?? "缺少麦克风权限。", token: token)
                return
            }

            do {
                DiagnosticLog.info("voice", "capture start engine=\(self.engineLogName) locale=\(locale.identifier)")
                let newSession = try await self.makeSpeechEngine().start(locale: locale)
                guard token == self.sessionGeneration, !Task.isCancelled else {
                    newSession.cancel()
                    return
                }
                self.startTask = nil
                self.startDeadlineMs = nil
                self.session = newSession
                self.state.setPhraseFinalizationEnabled(newSession.supportsPhraseFinalization)
                let effects = self.state.captureStarted(nowMs: self.nowMs())
                self.handle(effects: effects)
                self.listenToEvents(newSession, token: token)
                self.publishState()
                self.ensureTicker()
            } catch {
                guard token == self.sessionGeneration else { return }
                self.startTask = nil
                self.startDeadlineMs = nil
                let message = (error as? LocalizedError)?.errorDescription ?? "语音启动失败：\(error.localizedDescription)"
                DiagnosticLog.error("voice", "capture start failed: \(message)")
                self.handleStartFailure(message: message, token: token)
            }
        }

        startDeadlineMs = nowMs() + Self.captureStartTimeoutMs
    }

    private func handleStartFailure(message: String, token: Int) {
        guard token == sessionGeneration else { return }
        startDeadlineMs = nil
        failCapture(message: message)
    }

    private func failCapture(message: String) {
        let effects = state.captureFailed(message: message, nowMs: nowMs())
        handle(effects: effects)
        publishState()
    }

    private func listenToEvents(_ session: any SpeechSession, token: Int) {
        eventTask?.cancel()
        eventTask = Task { @MainActor [weak self] in
            for await event in session.events {
                guard let self, !Task.isCancelled, token == self.sessionGeneration else { break }
                switch event {
                case .level(let level):
                    self.currentLevel = level
                    if let model = self.model, model.voice.level != level {
                        model.voice.level = level
                    }
                case .audioRMS(let rms):
                    // 音频能量只用于「停顿断句」：识别文本停滞不算说完，麦克风真正安静了才算。
                    let effects = self.state.audioRMS(rms, nowMs: self.nowMs())
                    if !effects.isEmpty {
                        self.handle(effects: effects)
                        self.publishState()
                    }
                case .partial(let text):
                    DiagnosticLog.debug("voice", "partial chars=\(text.count) text=\"\(Self.logSafe(text))\"")
                    let effects = self.state.partial(text: text, nowMs: self.nowMs())
                    self.handle(effects: effects)
                    self.publishState()
                case .phraseFinal(let text):
                    DiagnosticLog.info("voice", "phrase final chars=\(text.count) text=\"\(Self.logSafe(text, limit: 120))\"")
                    let effects = self.state.phraseFinal(text: text, nowMs: self.nowMs())
                    self.handle(effects: effects)
                    self.publishState()
                case .final(let text):
                    DiagnosticLog.info("voice", "final chars=\(text.count) text=\"\(Self.logSafe(text, limit: 120))\"")
                    let effects = self.state.final(text: text, nowMs: self.nowMs())
                    self.handle(effects: effects)
                    self.publishState()
                    return
                case .failed(let error):
                    DiagnosticLog.error("voice", "speech session failed: \(error.errorDescription ?? "unknown")")
                    self.failCapture(message: error.errorDescription ?? "语音识别失败。")
                    return
                }
            }
        }
    }

    private func handle(effects: [VoiceCaptureEffect]) {
        guard let model else { return }
        for effect in effects {
            switch effect {
            case .startCapture:
                startCapture()
            case .cancelCapture:
                cleanupCapture()
            case .finishCapture:
                session?.finish()
            case .commitSegment(let text):
                model.voiceDidReceiveSegment(text)
            case .flushPhrase:
                session?.finalizePhrase()
            case .captureEnded(let notice, let timedOut):
                cleanupCapture()
                stopTicker()
                model.voiceCaptureDidEnd(notice: notice, timedOut: timedOut)
            case .cancelled:
                cleanupCapture()
                stopTicker()
                model.voiceDidCancelCapture()
            case .failed(let message, let hadCommitted):
                cleanupCapture()
                stopTicker()
                model.voiceCaptureDidFail(message, hadCommittedSegments: hadCommitted)
            case .conflict(let message):
                cleanupCapture()
                stopTicker()
                model.voiceCaptureDidConflict(message)
            }
        }
    }

    private func cleanupCapture() {
        sessionGeneration &+= 1
        startTask?.cancel()
        startTask = nil
        startDeadlineMs = nil
        eventTask?.cancel()
        eventTask = nil
        let current = session
        session = nil
        current?.cancel()
        currentLevel = 0
    }

    // MARK: - State sync / ticker

    private static func logSafe(_ text: String, limit: Int = 80) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    private func publishState() {
        guard let model else { return }
        let snapshot = state.snapshot
        let phase = VoiceDisplay.phase(from: snapshot.phase)
        if snapshot.phase == .listening, lastPublishedPhase != .listening {
            model.voiceDidEnterListening()
        }
        lastPublishedPhase = snapshot.phase

        var voice = model.voice
        if voice.phase != phase { voice.phase = phase }
        if voice.draft != snapshot.draft { voice.draft = snapshot.draft }
        if voice.streamingEnabled != snapshot.streamingEnabled { voice.streamingEnabled = snapshot.streamingEnabled }
        let roundedElapsed = (snapshot.elapsedMs / 1000) * 1000
        if voice.elapsedMs != roundedElapsed { voice.elapsedMs = roundedElapsed }
        if snapshot.phase == .idle {
            if voice.level != 0 { voice.level = 0 }
        }
        let updated = voice
        if updated != model.voice {
            model.voice = updated
        }
    }

    private func ensureTicker() {
        guard tickerTimer == nil else { return }
        guard state.phase != .idle else { return }
        DiagnosticLog.debug("voice", "ticker created phase=\(state.phase.rawValue)")
        // 用 RunLoop Timer 而不是 Task.sleep 驱动状态机：主 Actor 的 Task 唤醒在本机环境里
        // 出现过不恢复的情况，导致 HUD 永久停在"正在准备麦克风…"。Timer 由主 RunLoop 直接驱动。
        let handler: @Sendable (Timer) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickOnce()
            }
        }
        let timer = Timer(timeInterval: 0.04, repeats: true, block: handler)
        RunLoop.main.add(timer, forMode: .common)
        tickerTimer = timer
    }

    private func stopTicker() {
        tickerTimer?.invalidate()
        tickerTimer = nil
    }

    private func tickOnce() {
        guard state.phase != .idle else {
            stopTicker()
            return
        }

        if let deadline = startDeadlineMs, session == nil, nowMs() >= deadline {
            startDeadlineMs = nil
            sessionGeneration &+= 1
            startTask?.cancel()
            startTask = nil
            DiagnosticLog.warn("voice", "capture start timed out phase=\(state.phase.rawValue)")
            failCapture(message: "麦克风启动超时，请重试。")
            return
        }

        let effects = state.tick(nowMs: nowMs())
        if !effects.isEmpty { handle(effects: effects) }
        publishState()

        if state.phase == .idle {
            stopTicker()
        }
    }

    private func nowMs() -> Int {
        Int(ProcessInfo.processInfo.systemUptime * 1000)
    }
}
