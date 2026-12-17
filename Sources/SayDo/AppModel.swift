import AppKit
import Combine
import Foundation
import SayDoCore

enum HUDPhase: Equatable {
    case hidden
    case command
    case voice
    case running
    case reviewing
    case annotated
    case finished
}

@MainActor
final class AppModel: ObservableObject {
    /// 单次任务最大步数：模型小步规划（每步 1–6 个动作），40 步足够完成保存文件等长流程；上限见 RunOptions。
    static let maxSteps = 40
    // MARK: - HUD state

    @Published var hudPhase: HUDPhase = .hidden {
        didSet {
            if oldValue != hudPhase {
                hudLayoutChanged?(hudPhase)
            }
        }
    }

    @Published var draftInstruction = ""
    @Published var inputError: String?
    @Published var phaseLine = ""
    @Published var currentPlan: PlanPresentation?
    @Published var executedCount = 0
    @Published var currentActionLine = ""
    @Published var outcomeTitle = ""
    @Published var outcomeDetail = ""
    @Published var outcomeMeta = ""
    @Published var outcomeSucceeded = false
    @Published var voice = VoiceDisplay()

    // MARK: - Settings

    @Published private(set) var profiles: [ModelProfile]
    @Published private(set) var selectedProfileID: String
    @Published private(set) var runMode: RunMode
    /// 隐私模式：只采目标应用窗口，其他窗口与密码框在编码前涂黑；找不到目标时整帧涂黑。
    @Published private(set) var privacyModeEnabled = false
    @Published private(set) var keyConfigured = false
    @Published private(set) var keyStatusMessage = ""
    @Published private(set) var permissionsReady = true
    @Published var shortcutHint = "⌃⌥Space"
    @Published private(set) var voiceStreamingEnabled = true
    @Published private(set) var voiceLocalePreference: VoiceLocalePreference = .system
    @Published private(set) var voiceEnginePreference: VoiceEnginePreference = .xfyun
    @Published private(set) var xfyunConfig = XfyunConfig()
    @Published private(set) var xfyunConfigured = false
    @Published private(set) var xfyunStatusMessage = "未配置讯飞语音听写"
    @Published private(set) var xfyunStatusFailed = false
    @Published private(set) var openAIVoiceConfig = OpenAIVoiceConfig()
    @Published private(set) var openAIVoiceConfigured = false
    @Published private(set) var openAIVoiceStatusMessage = "未配置 OpenAI 语音直连"
    @Published private(set) var openAIVoiceStatusFailed = false

    /// 点击式聆听里语音按钮在聆听中默认是「取消」；但整段式引擎（OpenAI 语音直连，或关闭了边说边做）
    /// 没有中途自动收尾，此时按钮变为「结束聆听并提交」，否则只能等到最长聆听时间。
    var voiceClickToggleFinishes: Bool {
        voiceEnginePreference == .openAI || !voiceStreamingEnabled
    }

    // MARK: - Run state (not published)

    @Published private(set) var isRunning = false

    var hudLayoutChanged: ((HUDPhase) -> Void)?
    var yieldFocus: (() async -> Void)?
    var presentRunningHUD: (() -> Void)?
    var hideHUD: (() -> Void)?
    var refocusTargetApp: (() async -> Void)?
    var openSettings: (() -> Void)?
    var openOnboarding: (() -> Void)?
    /// 壳层的虚拟鼠标浮层（只做视觉反馈，不移动系统指针）；由 AppDelegate 注入。
    var pointerOverlay: (any PointerOverlay)?
    /// `open` 动作打开新应用后通知焦点协调器更新目标应用。
    var noteOpenedApp: ((pid_t, String?) -> Void)?
    /// 语音输入接线：记录目标应用、取消/中止采集、语音按钮点击切换。
    var captureTarget: (() -> Void)?
    var cancelVoiceCapture: (() -> Void)?
    var abortVoiceCapture: (() -> Void)?
    var toggleVoiceButton: (() -> Void)?

    private let defaults: UserDefaults
    private let keyStore: any APIKeyStore
    private let xfyunStore: any XfyunConfigStore
    private let openAIVoiceStore: any OpenAIVoiceConfigStore
    private let traceFileURL: URL
    private var runTask: Task<Void, Never>?
    private var activeEngine: LoopEngine?
    private var activeFrameSource: ScreenStreamSource?
    private var activeModelID = ""
    private var currentRunID: String?
    private var approvalContinuation: CheckedContinuation<ApprovalDecision, Never>?
    private var autoDismissTask: Task<Void, Never>?

    // MARK: - Voice session state

    private struct InterruptedRunInfo {
        let completedSegments: Int
        let executedActions: Int
    }

    private var voiceQueue = VoiceSessionQueue()
    private var voiceSessionActive = false
    private var voiceCaptureActive = false
    private var currentVoiceSegmentID: UUID?
    private var deferredApprovalRequest: ApprovalRequest?
    private var voiceSessionNotice: String?
    private var voiceStopQueueAfterCurrent = false
    private var voiceAccumulatedElapsedMs: Double = 0
    private var voiceAccumulatedSteps = 0
    private var voiceAccumulatedPlans = 0
    private var voiceAccumulatedActions = 0
    private var voiceReturnPhase: HUDPhase = .hidden
    private var voiceReturnDraft = ""
    private var interruptedRunInfo: InterruptedRunInfo?

    private enum DefaultsKey {
        static let profiles = "saydo.profiles.v1"
        static let selectedProfileID = "saydo.selectedProfileID.v1"
        static let runMode = "saydo.runMode.v2"
        static let legacyRunMode = "saydo.runMode.v1"
        static let voiceStreaming = "saydo.voice.streaming.v1"
        static let voiceLocale = "saydo.voice.locale.v1"
        static let voiceEngine = "saydo.voice.engine.v1"
        static let privacyMode = "saydo.privacy.v1"
    }

    // MARK: - Init

    init(
        defaults: UserDefaults = .standard,
        keyStore: (any APIKeyStore)? = nil,
        xfyunStore: (any XfyunConfigStore)? = nil,
        openAIVoiceStore: (any OpenAIVoiceConfigStore)? = nil
    ) {
        self.defaults = defaults
        self.keyStore = keyStore ?? CompositeAPIKeyStore(
            primary: KeychainAPIKeyStore(),
            fallback: EnvironmentAPIKeyStore()
        )
        self.xfyunStore = xfyunStore ?? KeychainXfyunConfigStore(defaults: defaults)
        self.openAIVoiceStore = openAIVoiceStore ?? KeychainOpenAIVoiceConfigStore(defaults: defaults)
        self.traceFileURL = Self.makeTraceFileURL()

        // 从旧名称 SayClick（旧 Bundle ID）升级过来时，把旧偏好设置域里的配置复制到新域。
        // 钥匙串迁移放到后台执行（见 migrateLegacyKeychainIfNeeded），避免系统授权弹窗阻塞启动。
        LegacySettingsMigration.migrateIfNeeded(defaults: defaults)

        var loaded = Self.loadProfiles(from: defaults)
        if !loaded.contains(where: { $0.id == ModelProfile.deepSeekFlashID }) {
            loaded.insert(.deepSeekFlash, at: 0)
        }
        self.profiles = loaded

        let savedID = defaults.string(forKey: DefaultsKey.selectedProfileID) ?? ""
        if loaded.contains(where: { $0.id == savedID }) {
            self.selectedProfileID = savedID
        } else {
            self.selectedProfileID = loaded.first?.id ?? ModelProfile.deepSeekFlashID
        }

        if let rawMode = defaults.string(forKey: DefaultsKey.runMode), let mode = RunMode(rawValue: rawMode) {
            self.runMode = mode
        } else if let legacyRaw = defaults.string(forKey: DefaultsKey.legacyRunMode),
                  let legacy = RunMode(rawValue: legacyRaw) {
            // 旧版本默认是步步确认；升级后默认改为“仅危险确认”，只保留用户主动选的标注模式。
            let migrated: RunMode = legacy == .annotate ? .annotate : .auto
            self.runMode = migrated
            defaults.set(migrated.rawValue, forKey: DefaultsKey.runMode)
        } else {
            self.runMode = .auto
        }

        if defaults.object(forKey: DefaultsKey.voiceStreaming) != nil {
            self.voiceStreamingEnabled = defaults.bool(forKey: DefaultsKey.voiceStreaming)
        } else {
            self.voiceStreamingEnabled = true
        }
        self.privacyModeEnabled = defaults.bool(forKey: DefaultsKey.privacyMode)
        if let rawLocale = defaults.string(forKey: DefaultsKey.voiceLocale),
           let preference = VoiceLocalePreference(rawValue: rawLocale) {
            self.voiceLocalePreference = preference
        } else {
            self.voiceLocalePreference = .system
        }
        if let rawEngine = defaults.string(forKey: DefaultsKey.voiceEngine),
           let preference = VoiceEnginePreference(rawValue: rawEngine) {
            self.voiceEnginePreference = preference
        } else {
            // 旧版本默认使用已被移除的 Apple 系统语音识别（"system"），统一迁移为讯飞语音听写。
            self.voiceEnginePreference = .xfyun
            defaults.set(VoiceEnginePreference.xfyun.rawValue, forKey: DefaultsKey.voiceEngine)
        }

        refreshKeyStatus()
        // 启动即读取当前识别引擎的配置，便于 HUD 与设置页直接展示状态。
        switch voiceEnginePreference {
        case .xfyun:
            refreshXfyunStatus()
        case .openAI:
            refreshOpenAIVoiceStatus()
        }
    }

    /// 应用更名后把旧钥匙串 Service 下的 API Key 迁移到新 Service。
    /// 读取旧条目可能弹出系统钥匙串授权窗口，因此放到后台线程，不阻塞主线程与启动流程；
    /// 迁移完成后刷新密钥和引擎配置状态，让界面自动显示为已配置。
    func migrateLegacyKeychainIfNeeded() {
        let defaults = self.defaults
        guard !defaults.bool(forKey: LegacyKeychainMigration.completionFlagKey) else { return }
        DiagnosticLog.info("migrate", "legacy keychain migration started")
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let copied = await LegacyKeychainMigration.migrateAsync() else {
                DiagnosticLog.info("migrate", "legacy keychain migration deferred")
                return
            }
            defaults.set(true, forKey: LegacyKeychainMigration.completionFlagKey)
            if copied > 0 {
                DiagnosticLog.info("migrate", "keychain copied from legacy service items=\(copied)")
            }
            self.refreshKeyStatus()
            switch self.voiceEnginePreference {
            case .xfyun:
                self.refreshXfyunStatus()
            case .openAI:
                self.refreshOpenAIVoiceStatus()
            }
        }
    }

    // MARK: - Computed settings

    var currentProfile: ModelProfile {
        profile(withID: selectedProfileID) ?? profiles.first ?? .deepSeekFlash
    }

    func profile(withID id: String) -> ModelProfile? {
        profiles.first { $0.id == id }
    }

    func selectProfile(_ id: String) {
        guard id != selectedProfileID, profiles.contains(where: { $0.id == id }) else { return }
        selectedProfileID = id
        defaults.set(id, forKey: DefaultsKey.selectedProfileID)
        refreshKeyStatus()
    }

    func setRunMode(_ mode: RunMode) {
        guard mode != runMode else { return }
        runMode = mode
        defaults.set(mode.rawValue, forKey: DefaultsKey.runMode)
    }

    func setVoiceStreamingEnabled(_ enabled: Bool) {
        guard enabled != voiceStreamingEnabled else { return }
        voiceStreamingEnabled = enabled
        defaults.set(enabled, forKey: DefaultsKey.voiceStreaming)
    }

    func setPrivacyModeEnabled(_ enabled: Bool) {
        guard enabled != privacyModeEnabled else { return }
        privacyModeEnabled = enabled
        defaults.set(enabled, forKey: DefaultsKey.privacyMode)
        DiagnosticLog.info("app", "privacy mode changed to \(enabled)")
        if let source = activeFrameSource {
            Task { await source.setPrivateMode(enabled) }
        }
    }

    /// 结束或打断任务时停止常驻屏幕流，释放屏幕采集资源。
    private func stopActiveFrameSource() {
        let source = activeFrameSource
        activeFrameSource = nil
        guard let source else { return }
        Task { await source.stop() }
    }

    func setVoiceLocalePreference(_ preference: VoiceLocalePreference) {
        guard preference != voiceLocalePreference else { return }
        voiceLocalePreference = preference
        defaults.set(preference.rawValue, forKey: DefaultsKey.voiceLocale)
    }

    func setVoiceEnginePreference(_ preference: VoiceEnginePreference) {
        guard preference != voiceEnginePreference else { return }
        voiceEnginePreference = preference
        defaults.set(preference.rawValue, forKey: DefaultsKey.voiceEngine)
        DiagnosticLog.info("voice", "engine preference changed to \(preference.rawValue)")
        switch preference {
        case .xfyun:
            refreshXfyunStatus()
        case .openAI:
            refreshOpenAIVoiceStatus()
        }
    }

    /// 从存储读取 OpenAI 语音直连配置并刷新状态（API Key 在钥匙串，模型与 Base URL 在偏好设置）。
    func refreshOpenAIVoiceStatus() {
        do {
            let config = try openAIVoiceStore.load().trimmed
            openAIVoiceConfig = config
            openAIVoiceConfigured = config.isComplete
            openAIVoiceStatusFailed = false
            if config.isComplete {
                openAIVoiceStatusMessage = "OpenAI 语音直连已配置（模型 \(config.model)）"
            } else {
                let missing = config.missingFieldTitles.joined(separator: "、")
                openAIVoiceStatusMessage = "未配置完整，缺少：\(missing)"
            }
        } catch {
            openAIVoiceConfig = OpenAIVoiceConfig()
            openAIVoiceConfigured = false
            openAIVoiceStatusFailed = true
            openAIVoiceStatusMessage = "读取 OpenAI 配置失败：\(Self.describe(error))"
        }
    }

    /// 保存 OpenAI 语音直连配置；API Key 留空表示沿用已保存的值。返回 nil 表示成功，否则为错误文案。
    @discardableResult
    func saveOpenAIVoiceConfig(apiKey: String, model: String, baseURL: String) -> String? {
        let existing = (try? openAIVoiceStore.load().trimmed) ?? openAIVoiceConfig.trimmed
        var target = existing
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBaseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty { target.apiKey = trimmedKey }
        if !trimmedModel.isEmpty { target.model = trimmedModel }
        if !trimmedBaseURL.isEmpty { target.baseURL = trimmedBaseURL }

        guard target.isComplete else {
            let missing = target.missingFieldTitles.joined(separator: "、")
            let message = "请填写完整的 OpenAI 配置，缺少：\(missing)。"
            openAIVoiceStatusMessage = message
            openAIVoiceStatusFailed = true
            return message
        }
        do {
            try openAIVoiceStore.save(target)
        } catch {
            let message = "保存 OpenAI 配置失败：\(Self.describe(error))"
            openAIVoiceStatusMessage = message
            openAIVoiceStatusFailed = true
            return message
        }
        DiagnosticLog.info("voice", "openai voice config saved model=\(target.model) baseURL=\(target.baseURL)")
        refreshOpenAIVoiceStatus()
        return nil
    }

    @discardableResult
    func clearOpenAIVoiceConfig() -> String? {
        do {
            try openAIVoiceStore.clear()
        } catch {
            let message = "清除 OpenAI 配置失败：\(Self.describe(error))"
            openAIVoiceStatusMessage = message
            openAIVoiceStatusFailed = true
            return message
        }
        openAIVoiceConfig = OpenAIVoiceConfig()
        openAIVoiceConfigured = false
        openAIVoiceStatusFailed = false
        openAIVoiceStatusMessage = "未配置 OpenAI 语音直连"
        DiagnosticLog.info("voice", "openai voice config cleared")
        return nil
    }

    /// 从存储读取讯飞配置并刷新状态（AppID 在偏好设置，APIKey / APISecret 在钥匙串）。
    func refreshXfyunStatus() {
        do {
            let config = try xfyunStore.load().trimmed
            xfyunConfig = config
            xfyunConfigured = config.isComplete
            xfyunStatusFailed = false
            if config.isComplete, config.apiKey == config.apiSecret {
                xfyunStatusFailed = true
                xfyunStatusMessage = "APIKey 与 APISecret 相同，请分别复制控制台「Websocket 服务接口认证信息」中的 APIKey 与 APISecret 重新保存。"
            } else if config.isComplete {
                xfyunStatusMessage = "讯飞语音听写已配置（AppID \(Self.masked(config.appID))）"
            } else {
                let missing = config.missingFieldTitles.joined(separator: "、")
                xfyunStatusMessage = "未配置完整，缺少：\(missing)"
            }
        } catch {
            xfyunConfig = XfyunConfig()
            xfyunConfigured = false
            xfyunStatusFailed = true
            xfyunStatusMessage = "读取讯飞配置失败：\(Self.describe(error))"
        }
    }

    /// 保存讯飞配置；APIKey / APISecret 留空表示沿用已保存的值。返回 nil 表示成功，否则为错误文案。
    @discardableResult
    func saveXfyunConfig(appID: String, apiKey: String, apiSecret: String) -> String? {
        let existing = (try? xfyunStore.load().trimmed) ?? xfyunConfig.trimmed
        var target = existing
        let trimmedID = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = apiSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedID.isEmpty { target.appID = trimmedID }
        if !trimmedKey.isEmpty { target.apiKey = trimmedKey }
        if !trimmedSecret.isEmpty { target.apiSecret = trimmedSecret }

        guard target.isComplete else {
            let missing = target.missingFieldTitles.joined(separator: "、")
            let message = "请填写完整的讯飞配置，缺少：\(missing)。"
            xfyunStatusMessage = message
            xfyunStatusFailed = true
            return message
        }
        guard target.apiKey != target.apiSecret else {
            let message = "APIKey 与 APISecret 不能相同：控制台「Websocket 服务接口认证信息」里 APIKey 与 APISecret 是两串不同的值，请分别复制填入。"
            xfyunStatusMessage = message
            xfyunStatusFailed = true
            return message
        }
        do {
            try xfyunStore.save(target)
        } catch {
            let message = "保存讯飞配置失败：\(Self.describe(error))"
            xfyunStatusMessage = message
            xfyunStatusFailed = true
            return message
        }
        DiagnosticLog.info("voice", "xfyun config saved appID=\(Self.masked(target.appID))")
        refreshXfyunStatus()
        return nil
    }

    @discardableResult
    func clearXfyunConfig() -> String? {
        do {
            try xfyunStore.clear()
        } catch {
            let message = "清除讯飞配置失败：\(Self.describe(error))"
            xfyunStatusMessage = message
            xfyunStatusFailed = true
            return message
        }
        xfyunConfig = XfyunConfig()
        xfyunConfigured = false
        xfyunStatusFailed = false
        xfyunStatusMessage = "未配置讯飞语音听写"
        DiagnosticLog.info("voice", "xfyun config cleared")
        return nil
    }

    private static func masked(_ value: String) -> String {
        guard value.count > 8 else { return String(repeating: "•", count: max(value.count, 1)) }
        return value.prefix(4) + "…" + value.suffix(4)
    }

    func refreshKeyStatus() {
        let profile = currentProfile
        guard profile.adapter != .replay else {
            keyConfigured = true
            keyStatusMessage = "离线回放不需要 API Key"
            return
        }
        do {
            let value = try keyStore.apiKey(for: profile.keychainAccount)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            keyConfigured = !value.isEmpty
            keyStatusMessage = keyConfigured ? "API Key 已配置（钥匙串或环境变量）" : "未配置 API Key"
        } catch {
            keyConfigured = false
            keyStatusMessage = "读取密钥失败：\(Self.describe(error))"
        }
    }

    // MARK: - Profile edits

    /// 校验并保存配置，成功返回 nil，失败返回可直接展示的中文原因。
    @discardableResult
    func saveProfileEdits(_ edited: ModelProfile) -> String? {
        guard !edited.id.isEmpty else { return "配置 ID 无效。" }
        var candidate = edited
        candidate.title = edited.title.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.modelID = edited.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.title.isEmpty else { return "显示名称不能为空。" }

        if candidate.adapter == .openAICompatible {
            guard !candidate.modelID.isEmpty else { return "模型 ID 不能为空。" }
            guard let scheme = candidate.baseURL.scheme?.lowercased(),
                  let host = candidate.baseURL.host?.lowercased(),
                  !host.isEmpty else {
                return "Base URL 格式无效，例如 https://api.deepseek.com。"
            }
            if scheme == "http" {
                let loopback = host == "localhost" || host == "127.0.0.1" || host == "::1"
                guard candidate.dataBoundary == .local, loopback else {
                    return "云端模型必须使用 HTTPS；只有本机地址允许 HTTP。"
                }
            } else if scheme != "https" {
                return "Base URL 必须以 https:// 开头。"
            }
        }

        if let index = profiles.firstIndex(where: { $0.id == candidate.id }) {
            if candidate.keychainAccount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                candidate.keychainAccount = profiles[index].keychainAccount
            }
            profiles[index] = candidate
        } else {
            profiles.append(candidate)
        }
        persistProfiles()
        refreshKeyStatus()
        return nil
    }

    @discardableResult
    func addProfile() -> ModelProfile {
        let uuid = UUID().uuidString.lowercased()
        var profile = ModelProfile.deepSeekFlash
        profile.id = "profile-\(uuid)"
        profile.title = "自定义模型"
        profile.keychainAccount = "saydo.profile.\(uuid)"
        profile.reasoning = .providerDefault
        profile.thinkingParameter = .none
        profiles.append(profile)
        selectedProfileID = profile.id
        persistProfiles()
        defaults.set(profile.id, forKey: DefaultsKey.selectedProfileID)
        refreshKeyStatus()
        return profile
    }

    /// 删除自定义配置；内置 DeepSeek 预设不允许删除。
    func deleteProfile(id: String) -> String? {
        guard id != ModelProfile.deepSeekFlashID else { return "内置 DeepSeek 预设不可删除。" }
        guard profiles.count > 1, let index = profiles.firstIndex(where: { $0.id == id }) else {
            return "至少保留一个模型配置。"
        }
        let removed = profiles.remove(at: index)
        try? keyStore.deleteAPIKey(for: removed.keychainAccount)
        if selectedProfileID == id || !profiles.contains(where: { $0.id == selectedProfileID }) {
            selectedProfileID = profiles.first?.id ?? ModelProfile.deepSeekFlashID
            defaults.set(selectedProfileID, forKey: DefaultsKey.selectedProfileID)
        }
        persistProfiles()
        refreshKeyStatus()
        return nil
    }

    private func persistProfiles() {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        defaults.set(data, forKey: DefaultsKey.profiles)
    }

    private static func loadProfiles(from defaults: UserDefaults) -> [ModelProfile] {
        guard let data = defaults.data(forKey: DefaultsKey.profiles),
              let decoded = try? JSONDecoder().decode([ModelProfile].self, from: data),
              !decoded.isEmpty else {
            return [.deepSeekFlash]
        }
        var seen = Set<String>()
        let unique = decoded.filter { profile in
            !profile.id.isEmpty && seen.insert(profile.id).inserted
        }
        return unique.isEmpty ? [.deepSeekFlash] : unique
    }

    // MARK: - API Key operations

    /// 成功返回 nil，失败返回可直接展示的原因。
    func saveAPIKey(_ rawKey: String, forProfileID id: String) -> String? {
        guard let profile = profile(withID: id) else { return "找不到模型配置。" }
        do {
            let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "API Key 不能为空。" }
            try keyStore.saveAPIKey(trimmed, for: profile.keychainAccount)
            refreshKeyStatus()
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    /// 只删除钥匙串中的密钥；只读环境变量回退不受影响。成功返回 nil。
    func deleteSavedAPIKey(forProfileID id: String) -> String? {
        guard let profile = profile(withID: id) else { return "找不到模型配置。" }
        do {
            try keyStore.deleteAPIKey(for: profile.keychainAccount)
            refreshKeyStatus()
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    func hasConfiguredKey(for profile: ModelProfile) -> Bool {
        guard profile.adapter != .replay else { return true }
        let value = (try? keyStore.apiKey(for: profile.keychainAccount)) ?? nil
        return !(value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 只发一条极小文本请求，验证鉴权、模型名与响应格式；不发送屏幕内容。
    func testConnection(profile: ModelProfile) async -> String {
        guard profile.adapter != .replay else {
            return "离线回放模型不需要网络连接。"
        }
        let client = OpenAICompatibleClient(profile: profile, keyStore: keyStore)
        let request = CompletionRequest(
            system: "你是连接测试助手，只输出 JSON。",
            userText: "请只输出 {\"ok\":true}。",
            image: nil,
            requiresJSONObject: profile.capabilities.jsonObjectMode,
            maxOutputTokens: 64,
            temperature: 0
        )
        do {
            _ = try await client.complete(request)
            return "连接成功：\(profile.modelID) 已返回响应。"
        } catch {
            return "连接失败：\(Self.describe(error))"
        }
    }

    // MARK: - Command entry

    func prepareForCommandEntry() {
        guard !isRunning else { return }
        autoDismissTask?.cancel()
        autoDismissTask = nil
        draftInstruction = ""
        inputError = nil
        permissionsReady = SystemPermissions.snapshot().isReadyForTextRun
        currentPlan = nil
        phaseLine = ""
        currentActionLine = ""
        executedCount = 0
        outcomeTitle = ""
        outcomeDetail = ""
        outcomeMeta = ""
        outcomeSucceeded = false
        hudPhase = .command
        DiagnosticLog.info("app", "进入指令输入 permissionsReady=\(permissionsReady) shortcut=\(shortcutHint)")
    }

    func clearInputError() {
        if inputError != nil {
            inputError = nil
        }
    }

    func cancelCommandEntry() {
        guard !isRunning else { return }
        autoDismissTask?.cancel()
        autoDismissTask = nil
        draftInstruction = ""
        inputError = nil
        hudPhase = .hidden
        hideHUD?()
    }

    func dismissResult() {
        guard !isRunning else { return }
        autoDismissTask?.cancel()
        autoDismissTask = nil
        currentPlan = nil
        inputError = nil
        hudPhase = .hidden
        hideHUD?()
    }

    // MARK: - Run lifecycle

    func submitInstruction() {
        let instruction = draftInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isRunning else { return }
        guard !instruction.isEmpty else {
            inputError = "先输入要让 SayDo 做什么。"
            DiagnosticLog.warn("app", "提交被拒绝：指令为空")
            return
        }

        let profile = currentProfile
        if let error = profileValidationError(profile) {
            inputError = error
            DiagnosticLog.warn("app", "提交被拒绝：\(error) profile=\(profile.id)")
            return
        }

        autoDismissTask?.cancel()
        autoDismissTask = nil
        inputError = nil
        currentPlan = nil
        executedCount = 0
        currentActionLine = ""
        phaseLine = "准备开始…"
        outcomeTitle = ""
        outcomeDetail = ""
        outcomeMeta = ""
        outcomeSucceeded = false
        isRunning = true
        hudPhase = .running

        let runID = UUID().uuidString
        currentVoiceSegmentID = nil
        DiagnosticLog.info(
            "app",
            "提交任务 run=\(runID.prefix(8)) instructionChars=\(instruction.count) profile=\(profile.id) adapter=\(profile.adapter.rawValue) model=\(profile.modelID) mode=\(runMode.rawValue) maxSteps=\(Self.maxSteps)"
        )
        launchRun(instruction: instruction, runID: runID, profile: profile, voiceSegmentID: nil, priorContext: "")
    }

    /// 校验当前模型配置是否可执行；成功返回 nil，失败返回可直接展示的原因。
    private func profileValidationError(_ profile: ModelProfile) -> String? {
        if profile.adapter == .openAICompatible {
            refreshKeyStatus()
            guard keyConfigured else {
                return "尚未配置 API Key。请先打开设置填写并保存，再回来执行。"
            }
        }
        return nil
    }

    private func launchRun(
        instruction: String,
        runID: String,
        profile: ModelProfile,
        voiceSegmentID: UUID?,
        priorContext: String
    ) {
        currentRunID = runID
        currentVoiceSegmentID = voiceSegmentID
        activeModelID = profile.modelID

        let client = Self.makeClient(profile: profile, keyStore: keyStore)
        let planner = Planner(client: client, maxActions: 6)
        // 离线回放不额外消耗脚本回复；真实模型在 done 后用同一客户端做一次独立完成校验。
        let completionVerifier: (any CompletionVerifying)? = profile.adapter == .replay
            ? nil
            : ModelCompletionVerifier(client: client, profile: profile)
        let frameSource = ScreenStreamSource(
            maxSide: profile.imagePolicy.maxSide,
            jpegQuality: profile.imagePolicy.jpegQuality,
            privateMode: privacyModeEnabled
        )
        activeFrameSource = frameSource
        let engine = LoopEngine(
            frameSource: frameSource,
            executor: CGEventExecutor(
                pointerOverlay: pointerOverlay,
                onApplicationOpened: { [weak self] pid, bundle in
                    Task { @MainActor in
                        self?.noteOpenedApp?(pid, bundle)
                    }
                }
            ),
            trace: JSONLTraceSink(fileURL: traceFileURL),
            elementProvider: SystemWindowElementProvider(),
            completionVerifier: completionVerifier,
            textRecognizer: VisionTextRecognizer()
        )
        activeEngine = engine

        let options = RunOptions(mode: runMode, maxSteps: Self.maxSteps, dryRun: false, localFastPath: true)
        let approver = HUDApprover(model: self)

        runTask = Task { [weak self] in
            guard let self else { return }
            DiagnosticLog.info(
                "app",
                "run=\(runID.prefix(8)) 开始：先归还焦点再显示运行 HUD voice=\(voiceSegmentID != nil) captureActive=\(self.voiceCaptureActive)"
            )
            if let yieldFocus = self.yieldFocus {
                await yieldFocus()
            }
            guard runID == self.currentRunID else {
                DiagnosticLog.info("app", "run=\(runID.prefix(8)) 在归还焦点期间已被新任务取代，放弃执行")
                return
            }
            if voiceSegmentID == nil || !self.voiceCaptureActive {
                if let presentRunningHUD = self.presentRunningHUD {
                    presentRunningHUD()
                }
            }
            DiagnosticLog.info("app", "run=\(runID.prefix(8)) 运行 HUD 已显示，进入 LoopEngine")

            let outcome = await engine.run(
                runID: runID,
                instruction: instruction,
                profile: profile,
                planner: planner,
                options: options,
                approver: approver,
                priorContext: priorContext
            ) { [weak self] event in
                guard let self else { return }
                await self.handle(event: event, runID: runID)
            }
            self.finishRun(outcome: outcome, runID: runID)
        }
    }

    func stop() {
        if voiceCaptureActive {
            DiagnosticLog.info("app", "用户请求停止：取消正在采集的语音")
            cancelVoiceCapture?()
            return
        }
        if voiceSessionActive {
            stopVoiceSession()
            return
        }
        guard isRunning else { return }
        DiagnosticLog.info("app", "用户请求停止 run=\(currentRunID?.prefix(8) ?? "-")")
        phaseLine = "正在停止…"
        if let continuation = approvalContinuation {
            approvalContinuation = nil
            deferredApprovalRequest = nil
            continuation.resume(returning: .deny)
        }
        if let engine = activeEngine {
            Task { await engine.cancelCurrentRun() }
        }
        runTask?.cancel()
    }

    private func stopVoiceSession() {
        DiagnosticLog.info("app", "用户请求停止语音任务 completedSegments=\(voiceQueue.completedCount)")
        phaseLine = "正在停止…"
        let carriedExecutedActions = voiceAccumulatedActions + executedCount
        if let continuation = approvalContinuation {
            approvalContinuation = nil
            deferredApprovalRequest = nil
            continuation.resume(returning: .deny)
        }
        if let engine = activeEngine {
            Task { await engine.cancelCurrentRun() }
        }
        runTask?.cancel()
        currentRunID = nil
        currentVoiceSegmentID = nil
        activeEngine = nil
        stopActiveFrameSource()
        runTask = nil
        isRunning = false
        pointerOverlay?.hidePointer()
        if voiceCaptureActive {
            voiceCaptureActive = false
            abortVoiceCapture?()
        }
        voiceQueue.cancelAllUnfinished(detail: "已停止")
        if voiceQueue.segments.isEmpty {
            resetVoiceSessionState()
            showInterruptedRunCard(InterruptedRunInfo(completedSegments: 0, executedActions: carriedExecutedActions))
        } else {
            presentVoiceResult(
                segments: voiceQueue.segments,
                titleOverride: "已停止",
                notice: "你已停止当前任务；未执行的分句与待确认操作已取消，已执行的操作不会撤销。",
                succeededOverride: false
            )
            resetVoiceSessionState()
        }
    }

    // MARK: - Voice session orchestration

    func prepareForVoiceSession() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        voiceReturnPhase = hudPhase
        voiceReturnDraft = draftInstruction
        interruptedRunInfo = nil
        if isRunning || approvalContinuation != nil || voiceSessionActive || voiceCaptureActive || voiceQueue.hasUnfinished {
            interruptedRunInfo = interruptForNewVoicePress()
        }
        inputError = nil
        currentPlan = nil
        resetVoiceSessionState()
        captureTarget?()
        hudPhase = .voice
        phaseLine = "正在准备语音输入…"
        DiagnosticLog.info(
            "voice",
            "voice began previousPhase=\(voiceReturnPhase) interrupted=\(interruptedRunInfo != nil) streaming=\(voiceStreamingEnabled) locale=\(voiceLocalePreference.rawValue) shortcut=\(shortcutHint)"
        )
    }

    /// 标记一次新的聆听会话开始；如果尚未建立会话则清空旧队列。
    func voiceDidEnterListening() {
        if !voiceSessionActive {
            resetVoiceSessionState()
            voiceSessionActive = true
            if voiceReturnPhase == .command {
                draftInstruction = ""
            }
        }
        voiceCaptureActive = true
        DiagnosticLog.info("voice", "listening started streaming=\(voiceStreamingEnabled) locale=\(voiceLocalePreference.rawValue)")
    }

    /// 点击语音按钮/开始新语音立刻打断旧任务、取消待确认危险操作并清空未执行队列；返回用于停止提示卡的信息。
    private func interruptForNewVoicePress() -> InterruptedRunInfo? {
        let hadRunning = isRunning || activeEngine != nil || runTask != nil || approvalContinuation != nil
        let hadVoiceActivity = voiceSessionActive || voiceCaptureActive || !voiceQueue.segments.isEmpty
        var info: InterruptedRunInfo?
        if hadRunning || hadVoiceActivity {
            info = InterruptedRunInfo(
                completedSegments: voiceQueue.completedCount,
                executedActions: voiceAccumulatedActions + executedCount
            )
        }

        if let continuation = approvalContinuation {
            approvalContinuation = nil
            deferredApprovalRequest = nil
            DiagnosticLog.info("voice", "打断：立即拒绝待确认的危险操作，后续新指令可继续")
            continuation.resume(returning: .deny)
        }
        if let engine = activeEngine {
            Task { await engine.cancelCurrentRun() }
        }
        runTask?.cancel()
        currentRunID = nil
        currentVoiceSegmentID = nil
        activeEngine = nil
        stopActiveFrameSource()
        runTask = nil
        isRunning = false
        pointerOverlay?.hidePointer()

        let cancelled = voiceQueue.cancelAllUnfinished(detail: "被打断")
        if cancelled > 0 {
            DiagnosticLog.info("voice", "打断：取消未完成分句 count=\(cancelled)")
        }
        return info
    }

    func voiceDidReceiveSegment(_ text: String) {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        // 口头语（「嗯」「啊」「哦」…）不构成指令：既不排队也不触发运行中转向，避免把正在执行的任务
        // 因为一句口水词重新规划（「…重命名为买牛奶，嗯」曾把「嗯」拼进指令并重置防空转计数）。
        let trimmed = VoiceSessionQueue.stripFillers(raw)
        guard !trimmed.isEmpty else {
            DiagnosticLog.info(
                "voice",
                "忽略口头语片段 chars=\(raw.count) text=\"\(Self.logSafe(raw, limit: 20))\""
            )
            return
        }
        if !voiceSessionActive {
            resetVoiceSessionState()
            voiceSessionActive = true
        }
        interruptedRunInfo = nil
        let segmentID = voiceQueue.enqueue(trimmed)
        syncVoiceSegments()
        DiagnosticLog.info(
            "voice",
            "segment committed index=\(voiceQueue.segments.count) chars=\(trimmed.count) text=\"\(Self.logSafe(trimmed, limit: 60))\" captureActive=\(voiceCaptureActive) streaming=\(voiceStreamingEnabled)"
        )
        if voiceStopQueueAfterCurrent {
            // 当前段已取消/需要用户手动处理：聆听中后续说出的分句也不再排队执行，避免队列卡住。
            let cancelled = voiceQueue.cancelQueued(detail: "等待你手动处理，未执行")
            if cancelled > 0 {
                DiagnosticLog.info("voice", "queue stopped; cancelled newly received segments=\(cancelled)")
            }
            syncVoiceSegments()
            maybeFinishVoiceSessionIfIdle()
            return
        }
        // 最新指令优先（运行中转向 / barge-in）：正在执行某个分句时又来了新分句（如「创建一个待办」
        // 之后补充「叫买牛奶」），不取消当前任务，而是把合并后的最新指令交给正在执行的同一轮任务：
        // 引擎在下一个安全点（动作之间 / 模型返回后 / 等待确认被唤醒后）替换指令并按当前屏幕重新规划，
        // 已经完成的操作保留、不回滚。新分句标记为「已并入当前指令」，不会再单独排队执行。
        if isRunning, let runningSegmentID = currentVoiceSegmentID, runningSegmentID != segmentID, !voiceStopQueueAfterCurrent {
            if VoiceSessionQueue.isFollowUpQuestion(trimmed) {
                // 「你在干什么」「好了吗」这类追问不是任务内容：不改变当前任务指令、不触发转向，
                // 也不清空防空转计数；当前任务按原指令继续执行。
                voiceQueue.markCompleted(segmentID, detail: "提问，未并入任务指令")
                syncVoiceSegments()
                DiagnosticLog.info(
                    "voice",
                    "最新语音是追问/元话语，忽略不转向 run=\(currentRunID?.prefix(8) ?? "-") text=\"\(Self.logSafe(trimmed, limit: 40))\""
                )
                return
            }
            let mergedText = Self.isCorrectionUtterance(trimmed)
                ? trimmed
                : voiceQueue.pendingInstruction(upTo: segmentID)
            let instruction = mergedText.isEmpty ? trimmed : mergedText
            voiceQueue.markMerged(segmentID, detail: "已并入当前任务指令")
            syncVoiceSegments()
            DiagnosticLog.info(
                "voice",
                "最新语音到达，转向当前执行中的任务（不取消）run=\(currentRunID?.prefix(8) ?? "-") segment=\(runningSegmentID.uuidString.prefix(8)) instructionChars=\(instruction.count) text=\"\(Self.logSafe(instruction, limit: 80))\""
            )
            if let engine = activeEngine {
                if let continuation = approvalContinuation {
                    // 正在等待危险操作确认：先让引擎收到转向，再以拒绝唤醒它；引擎会看到新指令并按新指令重新规划。
                    approvalContinuation = nil
                    deferredApprovalRequest = nil
                    voiceQueue.markRunning(runningSegmentID)
                    syncVoiceSegments()
                    hudPhase = voiceCaptureActive ? .voice : .running
                    currentPlan = nil
                    Task {
                        await engine.redirectCurrentRun(instruction: instruction, note: trimmed)
                        continuation.resume(returning: .deny)
                    }
                } else {
                    Task { await engine.redirectCurrentRun(instruction: instruction, note: trimmed) }
                }
            } else if let continuation = approvalContinuation {
                approvalContinuation = nil
                deferredApprovalRequest = nil
                continuation.resume(returning: .deny)
            }
            return
        }
        startNextVoiceSegmentIfIdle()
    }

    func voiceCaptureDidEnd(notice: String?, timedOut: Bool) {
        voiceCaptureActive = false
        if let notice, !notice.isEmpty {
            voiceSessionNotice = mergeNotice(voiceSessionNotice, notice)
        }
        DiagnosticLog.info(
            "voice",
            "capture ended timedOut=\(timedOut) segments=\(voiceQueue.segments.count) notice=\(notice?.isEmpty == false ? "yes" : "no")"
        )

        if approvalContinuation != nil, deferredApprovalRequest != nil {
            presentDeferredVoiceApprovalIfNeeded()
            return
        }

        guard voiceSessionActive else {
            if let notice, !notice.isEmpty {
                showVoiceNotice(notice)
            } else {
                restoreAfterEmptyVoice()
            }
            return
        }

        if voiceQueue.segments.isEmpty {
            let message = voiceSessionNotice ?? notice ?? "没听清，请再点击语音按钮说话。"
            let interrupted = interruptedRunInfo
            resetVoiceSessionState()
            if let interrupted {
                interruptedRunInfo = nil
                showInterruptedRunCard(interrupted)
            } else {
                showVoiceNotice(message)
            }
            return
        }

        if isRunning {
            if hudPhase == .voice {
                hudPhase = .running
            }
            return
        }
        startNextVoiceSegmentIfIdle()
    }

    func voiceDidCancelCapture() {
        voiceCaptureActive = false
        let interrupted = interruptedRunInfo
        interruptedRunInfo = nil
        let hadSegments = !voiceQueue.segments.isEmpty
        let existingNotice = voiceSessionNotice

        if let continuation = approvalContinuation {
            approvalContinuation = nil
            deferredApprovalRequest = nil
            continuation.resume(returning: .deny)
        }
        if let engine = activeEngine {
            Task { await engine.cancelCurrentRun() }
        }
        runTask?.cancel()
        currentRunID = nil
        currentVoiceSegmentID = nil
        activeEngine = nil
        stopActiveFrameSource()
        runTask = nil
        isRunning = false
        pointerOverlay?.hidePointer()

        // 聆听中分句已经全部执行成功、用户只是点按钮结束聆听：这是正常收尾，不是“停止/取消”。
        // 之前这种情况会显示「已停止 / 已被你取消」，把已完成的任务说成被取消（日志里 session finished succeeded=false）。
        if hadSegments, !isRunning,
           !voiceQueue.hasUnfinished,
           voiceQueue.segments.allSatisfy({ $0.status == .completed || $0.status == .merged }) {
            DiagnosticLog.info(
                "voice",
                "capture ended after all segments completed segments=\(voiceQueue.segments.count)"
            )
            finishVoiceSession()
            return
        }

        if hadSegments {
            voiceQueue.cancelAllUnfinished(detail: "已取消")
            let cancelNotice = mergeNotice(
                "已被你取消；未执行的分句与待确认操作已取消，已执行的操作不会撤销。",
                existingNotice ?? ""
            )
            presentVoiceResult(
                segments: voiceQueue.segments,
                titleOverride: "已停止",
                notice: cancelNotice.isEmpty ? nil : cancelNotice,
                succeededOverride: false
            )
            resetVoiceSessionState()
        } else if let interrupted {
            resetVoiceSessionState()
            showInterruptedRunCard(interrupted)
        } else {
            resetVoiceSessionState()
            restoreAfterEmptyVoice()
        }
        DiagnosticLog.info("voice", "capture cancelled hadSegments=\(hadSegments) interrupted=\(interrupted != nil)")
    }

    func voiceCaptureDidConflict(_ message: String) {
        voiceCaptureActive = false
        voiceSessionNotice = mergeNotice(voiceSessionNotice, message)
        if let continuation = approvalContinuation {
            approvalContinuation = nil
            deferredApprovalRequest = nil
            continuation.resume(returning: .deny)
        }
        voiceStopQueueAfterCurrent = true
        voiceQueue.cancelQueued(detail: "识别结果改写，已取消")
        syncVoiceSegments()
        DiagnosticLog.warn("voice", "capture prefix conflict; remaining queue stopped")
        if isRunning {
            if hudPhase == .voice { hudPhase = .running }
            return
        }
        if voiceSessionActive, !voiceQueue.segments.isEmpty {
            finishVoiceSession()
        } else {
            resetVoiceSessionState()
            showVoiceNotice(message)
        }
    }

    func voiceCaptureDidFail(_ message: String, hadCommittedSegments: Bool) {
        voiceCaptureActive = false
        voiceSessionNotice = mergeNotice(voiceSessionNotice, message)
        if let continuation = approvalContinuation {
            approvalContinuation = nil
            deferredApprovalRequest = nil
            continuation.resume(returning: .deny)
        }
        DiagnosticLog.error("voice", "capture failed hadCommitted=\(hadCommittedSegments) messageChars=\(message.count)")
        let hasSegments = voiceSessionActive && !voiceQueue.segments.isEmpty
        if hadCommittedSegments || hasSegments || isRunning {
            voiceStopQueueAfterCurrent = true
            voiceQueue.cancelQueued(detail: "语音中断，已取消")
            syncVoiceSegments()
            if isRunning {
                if hudPhase == .voice { hudPhase = .running }
                return
            }
            if voiceSessionActive, !voiceQueue.segments.isEmpty {
                finishVoiceSession()
                return
            }
        }
        resetVoiceSessionState()
        showVoiceNotice(message)
    }

    /// 全局热键轻点（⌃⌥Space）：打开/收起指令框；任务进行中则打断当前任务并展示停止提示卡。
    func toggleCommandEntryFromHotKey() {
        switch hudPhase {
        case .command:
            DiagnosticLog.info("app", "hotkey click closed command entry")
            cancelCommandEntry()
        case .hidden, .finished, .annotated:
            guard !isRunning else { return }
            permissionsReady = SystemPermissions.snapshot().isReadyForTextRun
            captureTarget?()
            prepareForCommandEntry()
            DiagnosticLog.info("app", "hotkey click opened command entry")
        case .running, .reviewing:
            let interrupted = interruptForNewVoicePress()
            resetVoiceSessionState()
            if let interrupted {
                showInterruptedRunCard(interrupted)
            } else {
                hudPhase = .hidden
                hideHUD?()
            }
        case .voice:
            if voice.phase != .idle {
                cancelVoiceCapture?()
            }
            if hudPhase == .hidden, !isRunning {
                permissionsReady = SystemPermissions.snapshot().isReadyForTextRun
                captureTarget?()
                prepareForCommandEntry()
            }
        }
    }

    private func restoreCommandEntry(draft: String) {
        guard !isRunning else { return }
        autoDismissTask?.cancel()
        autoDismissTask = nil
        draftInstruction = draft
        inputError = nil
        currentPlan = nil
        phaseLine = ""
        currentActionLine = ""
        executedCount = 0
        permissionsReady = SystemPermissions.snapshot().isReadyForTextRun
        hudPhase = .command
    }

    private func showInterruptedRunCard(_ info: InterruptedRunInfo) {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        outcomeTitle = "已停止当前任务"
        if info.completedSegments > 0 {
            outcomeDetail = "已执行 \(info.completedSegments) 段语音指令、\(info.executedActions) 个动作；未执行的分句与待确认操作已取消，已执行的操作不会撤销。"
        } else if info.executedActions > 0 {
            outcomeDetail = "已执行 \(info.executedActions) 个动作；未执行的动作与待确认操作已取消，已执行的操作不会撤销。"
        } else {
            outcomeDetail = "当前任务与未执行的队列已取消，没有继续发送新的操作。"
        }
        outcomeMeta = ""
        outcomeSucceeded = false
        currentPlan = nil
        hudPhase = .finished
    }

    /// 最新一句是不是改口/纠正（「算了」「不要」「改成」等）：这类句子要整体取代前文，不再拼接旧片段。
    private static func isCorrectionUtterance(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["算了", "不要", "不用", "别", "停止", "停下", "取消", "不对", "错了", "改成", "改为", "换个"]
        return prefixes.contains { trimmed.hasPrefix($0) }
    }

    private func startNextVoiceSegmentIfIdle() {
        guard voiceSessionActive, !isRunning, approvalContinuation == nil, !voiceStopQueueAfterCurrent else {
            maybeFinishVoiceSessionIfIdle()
            return
        }
        guard let next = voiceQueue.nextQueued else {
            maybeFinishVoiceSessionIfIdle()
            return
        }
        startVoiceSegmentRun(next)
    }

    private func maybeFinishVoiceSessionIfIdle() {
        guard voiceSessionActive, !isRunning, approvalContinuation == nil, !voiceCaptureActive else { return }
        guard !voiceQueue.hasUnfinished else { return }
        finishVoiceSession()
    }

    private func startVoiceSegmentRun(_ segment: VoiceSegment) {
        let profile = currentProfile
        if let error = profileValidationError(profile) {
            DiagnosticLog.warn("app", "语音分句无法执行：\(error)")
            voiceQueue.markFailed(segment.id, detail: error)
            voiceQueue.cancelQueued(detail: "前序失败，已取消")
            voiceSessionNotice = error
            voiceStopQueueAfterCurrent = true
            syncVoiceSegments()
            if voiceCaptureActive {
                voiceCaptureActive = false
                abortVoiceCapture?()
            }
            finishVoiceSession()
            return
        }

        // 每一段语音都是在上一步结果基础上的新指令：本段只把当前分句当作任务；
        // 完整句子的已说内容和前面各段已经产生的结果放在上下文里，
        // 模型据此在当前画面继续完成，而不是从头重新做一遍（重新打开应用/重新输入网址）。
        let fullVoice = voiceQueue.cumulativeInstruction(upTo: segment.id)
        var contextLines: [String] = []
        if fullVoice.count > segment.text.count {
            contextLines.append("完整语音（本次按顺序说出的全部内容）：\(fullVoice)")
        }
        let priorSegments = voiceQueue.priorContext(upTo: segment.id)
        if !priorSegments.isEmpty {
            contextLines.append("前序分句执行情况（结果已生效在当前屏幕；标为已完成的部分不要重做）：\n\(priorSegments)")
        }
        let priorContext = contextLines.joined(separator: "\n")
        // 指令取“自上一个已完成分句之后到本段为止”的完整片段：被切开或被打断的半句
        // （「创建一个待办」）要跟后续补充（「叫买牛奶」）一起交给模型，而不是各说各的。
        // 若最新一句本身是改口/纠正（「算了，不要创建了」「改成打开设置」），只按最新一句执行。
        let instruction: String
        if Self.isCorrectionUtterance(segment.text) {
            instruction = segment.text
        } else {
            instruction = voiceQueue.pendingInstruction(upTo: segment.id)
        }
        voiceQueue.markRunning(segment.id)
        syncVoiceSegments()

        autoDismissTask?.cancel()
        autoDismissTask = nil
        inputError = nil
        currentPlan = nil
        executedCount = 0
        currentActionLine = ""
        outcomeTitle = ""
        outcomeDetail = ""
        outcomeMeta = ""
        outcomeSucceeded = false

        let runID = UUID().uuidString
        isRunning = true
        currentVoiceSegmentID = segment.id
        if voiceCaptureActive {
            if hudPhase != .voice { hudPhase = .voice }
            phaseLine = "语音分句执行中…"
        } else {
            hudPhase = .running
            let total = max(voiceQueue.segments.count, 1)
            let index = (voiceQueue.segments.firstIndex(where: { $0.id == segment.id }) ?? 0) + 1
            phaseLine = "语音 \(index)/\(total) · 正在准备…"
        }
        DiagnosticLog.info(
            "app",
            "语音分句开始 run=\(runID.prefix(8)) total=\(voiceQueue.segments.count) chars=\(segment.text.count) instructionChars=\(instruction.count) profile=\(profile.id) captureActive=\(voiceCaptureActive) streaming=\(voiceStreamingEnabled)"
        )
        launchRun(
            instruction: instruction,
            runID: runID,
            profile: profile,
            voiceSegmentID: segment.id,
            priorContext: priorContext
        )
    }

    private func finishVoiceSession() {
        guard voiceSessionActive else { return }
        guard !voiceQueue.segments.isEmpty else {
            let message = voiceSessionNotice
            resetVoiceSessionState()
            if let message, !message.isEmpty {
                showVoiceNotice(message)
            } else {
                restoreAfterEmptyVoice()
            }
            return
        }
        presentVoiceResult(
            segments: voiceQueue.segments,
            titleOverride: nil,
            notice: voiceSessionNotice,
            succeededOverride: nil
        )
        resetVoiceSessionState()
    }

    private func presentVoiceResult(
        segments: [VoiceSegment],
        titleOverride: String?,
        notice: String?,
        succeededOverride: Bool?
    ) {
        // 已并入当前任务一起执行的片段（merged）随宿主任务成功而完成，不算未完成。
        let allCompleted = segments.allSatisfy { $0.status == .completed || $0.status == .merged }
        let hasNotice = notice?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let computedSucceeded = allCompleted && !hasNotice
        let succeeded = succeededOverride ?? computedSucceeded

        let computedTitle: String
        if succeeded {
            computedTitle = "任务完成"
        } else if allCompleted {
            computedTitle = "任务完成，有提示"
        } else if segments.contains(where: { if case .failed = $0.status { return true } else { return false } }) {
            computedTitle = "任务未完成"
        } else {
            computedTitle = "已停止"
        }

        var lines: [String] = []
        for (index, segment) in segments.enumerated() {
            let suffix: String
            switch segment.status {
            case .completed:
                let detail = segment.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                suffix = detail.isEmpty ? "已完成" : detail
            case .failed:
                suffix = "失败：\(segment.detail ?? "未完成")"
            case .cancelled:
                suffix = segment.detail ?? "已取消"
            case .merged:
                suffix = segment.detail ?? "已并入当前指令"
            case .queued, .running, .awaitingApproval:
                suffix = "未执行"
            }
            lines.append("\(index + 1). \(segment.text) — \(suffix)")
        }
        if let notice, !notice.isEmpty {
            lines.insert(notice, at: 0)
        }
        var shown = Array(lines.prefix(4))
        if lines.count > 4 {
            shown[3] = "…共 \(segments.count) 段，另有 \(lines.count - 3) 条记录"
        }
        let detailText = shown.joined(separator: "\n")
        let modelID = activeModelID.isEmpty ? currentProfile.modelID : activeModelID
        let meta = String(
            format: "语音 %d 段 · %.1f 秒 · %d 个动作 · %@",
            segments.count,
            voiceAccumulatedElapsedMs / 1000.0,
            voiceAccumulatedActions,
            modelID
        )

        autoDismissTask?.cancel()
        autoDismissTask = nil
        currentPlan = nil
        outcomeTitle = titleOverride ?? computedTitle
        outcomeDetail = detailText.isEmpty ? "语音任务已结束。" : detailText
        outcomeMeta = meta
        outcomeSucceeded = succeeded
        hudPhase = .finished
        DiagnosticLog.info(
            "voice",
            "session finished succeeded=\(succeeded) segments=\(segments.count) actions=\(voiceAccumulatedActions) elapsedMs=\(Int(voiceAccumulatedElapsedMs))"
        )
        if succeeded {
            scheduleAutoDismiss()
        }
    }

    private func resetVoiceSessionState() {
        voiceQueue.reset()
        voiceSessionActive = false
        voiceCaptureActive = false
        currentVoiceSegmentID = nil
        deferredApprovalRequest = nil
        voiceSessionNotice = nil
        voiceStopQueueAfterCurrent = false
        resetVoiceAccumulators()
        var display = voice
        display.segments = []
        display.pendingRisk = false
        display.draft = ""
        display.level = 0
        display.elapsedMs = 0
        if display != voice {
            voice = display
        }
    }

    private func resetVoiceAccumulators() {
        voiceAccumulatedElapsedMs = 0
        voiceAccumulatedSteps = 0
        voiceAccumulatedPlans = 0
        voiceAccumulatedActions = 0
    }

    private func syncVoiceSegments() {
        var updated = voice
        updated.segments = voiceQueue.segments.map { segment in
            VoiceSegmentDisplay(
                id: segment.id,
                text: segment.text,
                status: segment.status,
                detail: segment.detail
            )
        }
        updated.pendingRisk = voiceQueue.awaitingApprovalID != nil
        if updated != voice {
            voice = updated
        }
    }

    private func presentDeferredVoiceApprovalIfNeeded() {
        guard let request = deferredApprovalRequest, approvalContinuation != nil else { return }
        deferredApprovalRequest = nil
        currentPlan = request.presentation
        phaseLine = "\(voiceProgressPrefix())第 \(request.step) 步 · 危险操作，等待你确认"
        hudPhase = .reviewing
        DiagnosticLog.info(
            "app",
            "语音收尾后展示延后的危险确认 run=\(request.runID.prefix(8)) step=\(request.step) actions=[\(request.presentation.approvalSummaries.joined(separator: " | "))]"
        )
    }

    private func mergeNotice(_ first: String?, _ second: String) -> String {
        let a = first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let b = second.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty else { return b }
        guard !b.isEmpty, b != a else { return a }
        return a + " " + b
    }

    /// 语音入口发现麦克风权限未就绪时调用：展示原因与下一步指引。
    func voicePermissionsUnavailable(microphone: PermissionState) {
        let hasDevice = SystemPermissions.hasAudioInputDevice()
        resetVoiceSessionState()
        interruptedRunInfo = nil
        DiagnosticLog.warn(
            "voice",
            "permissions not ready mic=\(microphone.rawValue) audioInputs=\(SystemPermissions.audioInputDeviceCount())"
        )
        var message = "未获得麦克风权限。请在弹出的系统提示中点击“允许”；若已在系统设置打开开关仍显示未授权，请打开“权限与引导”，点“重置授权记录…”后重新请求。"
        if !hasDevice {
            message += " 另外，当前电脑未检测到音频输入设备（麦克风），连接麦克风后语音输入才能采集。"
        }
        showVoiceNotice(message)
    }

    /// 语音入口发现当前电脑没有任何音频输入设备时调用（权限可能已就绪，但仍无法采集）。
    func voiceInputDeviceUnavailable() {
        resetVoiceSessionState()
        interruptedRunInfo = nil
        DiagnosticLog.warn("voice", "no audio input device")
        showVoiceNotice("未检测到音频输入设备（麦克风）。请连接麦克风或带麦克风的耳机后再使用语音输入。")
    }

    /// 系统权限弹窗处理完成后调用：若麦克风权限已齐备，且 HUD 还停在
    /// “语音输入未就绪”提示卡，自动回到指令输入，用户可以直接开始语音输入。
    func voicePermissionsDidBecomeReady() {
        guard !isRunning, voice.phase == .idle, hudPhase == .finished, outcomeTitle == "语音输入未就绪" else { return }
        DiagnosticLog.info("voice", "permissions ready; restore command entry")
        restoreCommandEntry(draft: draftInstruction)
    }

    private func showVoiceNotice(_ message: String) {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        currentPlan = nil
        if message.contains("没听清") || message.contains("没听到") || message.contains("还没开始聆听") {
            outcomeTitle = "没听清"
        } else if message.contains("未获得") || message.contains("尚未配置") || message.contains("鉴权失败") {
            outcomeTitle = "语音输入未就绪"
        } else {
            outcomeTitle = "语音输入未完成"
        }
        outcomeDetail = message
        outcomeMeta = ""
        outcomeSucceeded = false
        hudPhase = .finished
        DiagnosticLog.info("voice", "notice shown title=\(outcomeTitle) detailChars=\(message.count)")
    }

    private func restoreAfterEmptyVoice() {
        if voiceReturnPhase == .command {
            draftInstruction = voiceReturnDraft
            restoreCommandEntry(draft: voiceReturnDraft)
        } else {
            draftInstruction = ""
            inputError = nil
            currentPlan = nil
            hudPhase = .hidden
            hideHUD?()
        }
    }

    // MARK: - Approval bridge

    /// 语音分段运行时给状态行加“语音 i/N · ”前缀。
    private func voiceProgressPrefix() -> String {
        guard let id = currentVoiceSegmentID,
              let index = voiceQueue.segments.firstIndex(where: { $0.id == id }) else {
            return ""
        }
        let total = max(voiceQueue.segments.count, 1)
        return "语音 \(index + 1)/\(total) · "
    }

    func awaitApproval(_ request: ApprovalRequest) async -> ApprovalDecision {
        guard isRunning, request.runID == currentRunID else { return .deny }
        if let segmentID = currentVoiceSegmentID {
            voiceQueue.markAwaitingApproval(segmentID)
            syncVoiceSegments()
        }
        if voiceSessionActive && voiceCaptureActive {
            // 仍在边说边做：先不弹出确认卡，等聆听结束/收尾后再展示；点击式聆听取消时按取消处理。
            deferredApprovalRequest = request
            phaseLine = "语音分句遇到危险操作，待聆听结束后确认；点击语音按钮或 Esc 可取消本次语音…"
            DiagnosticLog.info(
                "app",
                "run=\(request.runID.prefix(8)) step=\(request.step) 聆听中遇到危险操作，延后展示确认：\(request.presentation.approvalSummaries.joined(separator: " | "))"
            )
            return await withCheckedContinuation { continuation in
                approvalContinuation = continuation
            }
        }
        currentPlan = request.presentation
        phaseLine = "\(voiceProgressPrefix())第 \(request.step) 步 · 危险操作，等待你确认"
        hudPhase = .reviewing
        DiagnosticLog.info(
            "app",
            "run=\(request.runID.prefix(8)) step=\(request.step) HUD 切到确认：\(request.presentation.approvalSummaries.joined(separator: " | "))"
        )
        return await withCheckedContinuation { continuation in
            approvalContinuation = continuation
        }
    }

    func approveCurrentPlan() {
        guard hudPhase == .reviewing, let continuation = approvalContinuation else { return }
        approvalContinuation = nil
        if let segmentID = currentVoiceSegmentID {
            voiceQueue.markRunning(segmentID)
            syncVoiceSegments()
        }
        DiagnosticLog.info("app", "用户点击允许这一步 run=\(currentRunID?.prefix(8) ?? "-")：收回确认 HUD 焦点并切回目标应用")
        phaseLine = "\(voiceProgressPrefix())已允许，正在切回目标应用并执行…"
        hudPhase = .running
        let refocus = refocusTargetApp
        Task { @MainActor [weak self] in
            if let refocus {
                await refocus()
            }
            _ = self
            DiagnosticLog.info("app", "焦点切换完成，继续执行已批准计划")
            continuation.resume(returning: .allowOnce)
        }
    }

    func denyCurrentPlan() {
        guard let continuation = approvalContinuation else { return }
        approvalContinuation = nil
        deferredApprovalRequest = nil
        DiagnosticLog.info("app", "用户点击取消，拒绝当前计划 run=\(currentRunID?.prefix(8) ?? "-")")
        phaseLine = "\(voiceProgressPrefix())正在取消，不会执行任何操作…"
        hudPhase = .running
        continuation.resume(returning: .deny)
    }

    // MARK: - Engine events

    private func handle(event: RunEvent, runID: String) {
        guard runID == currentRunID, isRunning else { return }
        let prefix = voiceProgressPrefix()
        switch event {
        case .phase(let phase):
            switch phase {
            case .capturing(let step):
                phaseLine = "\(prefix)第 \(step) 步 · 正在观察屏幕…"
            case .planning(let step):
                phaseLine = "\(prefix)第 \(step) 步 · 正在请求 \(activeModelID) 规划…"
            case .awaitingApproval(let step):
                phaseLine = "\(prefix)第 \(step) 步 · 危险操作，等待你确认"
            case .waitingForUser(let step, let reason):
                phaseLine = "\(prefix)第 \(step) 步 · 需要你手动处理：\(Self.logSafe(reason, limit: 40))（处理完会自动继续）"
            case .executing(let step, let index, let total):
                let summary = currentPlan.flatMap { presentation -> String? in
                    let offset = index - 1
                    guard offset >= 0, offset < presentation.review.actions.count else { return nil }
                    return presentation.review.actions[offset].action.displaySummary
                }
                if let summary {
                    phaseLine = "\(prefix)第 \(step) 步 · 正在执行 \(index)/\(total)：\(summary)"
                } else {
                    phaseLine = "\(prefix)第 \(step) 步 · 正在执行 \(index)/\(total)"
                }
            case .observingResult(let step):
                phaseLine = "\(prefix)第 \(step) 步 · 等待画面稳定…"
            }

        case .plan(let presentation):
            currentPlan = presentation

        case .actionFinished(let step, let index, let action):
            executedCount += 1
            currentActionLine = "第 \(step) 步 · 已完成 \(index)：\(action.displaySummary)"

        case .finished:
            break
        }
    }

    private func finishRun(outcome: RunOutcome, runID: String) {
        guard runID == currentRunID else { return }
        if let continuation = approvalContinuation {
            approvalContinuation = nil
            deferredApprovalRequest = nil
            continuation.resume(returning: .deny)
        }
        let segmentID = currentVoiceSegmentID
        runTask = nil
        activeEngine = nil
        stopActiveFrameSource()
        currentRunID = nil
        currentVoiceSegmentID = nil
        isRunning = false
        pointerOverlay?.hidePointer()
        DiagnosticLog.info(
            "app",
            "run=\(runID.prefix(8)) 结束 status=\(outcome.status.title) detail=\(outcome.status.detail) steps=\(outcome.steps) plans=\(outcome.planCount) actions=\(outcome.executedActions) elapsed=\(outcome.elapsedMs)ms voiceSegment=\(segmentID != nil)"
        )

        if let segmentID, voiceSessionActive {
            voiceAccumulatedElapsedMs += outcome.elapsedMs
            voiceAccumulatedSteps += outcome.steps
            voiceAccumulatedPlans += outcome.planCount
            voiceAccumulatedActions += outcome.executedActions

            switch outcome.status {
            case .completed:
                voiceQueue.markCompleted(segmentID, detail: outcome.status.detail)
            case .annotated:
                voiceQueue.markCompleted(segmentID, detail: "已标注，未执行")
            case .cancelled(let reason):
                voiceQueue.markCancelled(segmentID, detail: reason)
                voiceStopQueueAfterCurrent = true
                voiceQueue.cancelQueued(detail: "前序分句已取消")
            case .blocked(let reason):
                voiceQueue.markFailed(segmentID, detail: reason)
                voiceStopQueueAfterCurrent = true
                voiceQueue.cancelQueued(detail: "前序分句未完成，已取消")
            case .needsUser(let reason):
                voiceQueue.markFailed(segmentID, detail: "需要你手动处理：\(reason)")
                voiceStopQueueAfterCurrent = true
                voiceQueue.cancelQueued(detail: "需要你手动处理登录/验证，未执行")
                voiceSessionNotice = mergeNotice(
                    voiceSessionNotice,
                    "需要你手动完成登录/验证或关闭弹窗后，再点击语音按钮说出指令。"
                )
            case .failed(let message):
                // 分句只是整句话被切开的片段：这一段没做成（例如只听到「找到」），
                // 后续分句带着更完整的累积指令，继续执行而不是把它们全部取消。
                voiceQueue.markFailed(segmentID, detail: message)
            }
            syncVoiceSegments()

            if voiceCaptureActive {
                // 仍在聆听：不切到结果卡，留出继续说下一句的机会；但要把这一步的结果明确展示在语音 HUD 上
                // （之前只改了没人看的 phaseLine，用户完全不知道执行完了，直到手动关闭聆听才看到卡片）。
                if hudPhase != .voice { hudPhase = .voice }
                outcomeTitle = outcome.status.title
                outcomeDetail = outcome.status.detail
                outcomeSucceeded = outcome.status.isCompleted
                outcomeMeta = String(
                    format: "%.1f 秒 · %d 个动作",
                    outcome.elapsedMs / 1000.0,
                    outcome.executedActions
                )
                if case .completed = outcome.status {
                    phaseLine = "语音分句已完成，继续聆听…"
                } else {
                    phaseLine = "语音分句未完成，继续聆听…"
                }
                playVoiceRunCue(succeeded: outcome.status.isCompleted)
                startNextVoiceSegmentIfIdle()
                return
            }
            startNextVoiceSegmentIfIdle()
            return
        }

        deferredApprovalRequest = nil
        outcomeTitle = outcome.status.title
        outcomeDetail = outcome.status.detail
        outcomeSucceeded = outcome.status.isCompleted
        outcomeMeta = String(
            format: "%.1f 秒 · %d 步 · %d 个动作 · %@",
            outcome.elapsedMs / 1000.0,
            outcome.steps,
            outcome.executedActions,
            outcome.modelID
        )

        if case .annotated = outcome.status {
            hudPhase = .annotated
        } else {
            hudPhase = .finished
        }

        if outcome.status.isCompleted {
            scheduleAutoDismiss()
        }
    }

    /// 语音任务在执行中完成/失败时给一个声音提示：此时 HUD 仍停在顶部聆听条，用户注意力在目标应用里，
    /// 没有声音提示很难知道已经执行完了。
    private func playVoiceRunCue(succeeded: Bool) {
        let name = succeeded ? "Glass" : "Basso"
        NSSound(named: NSSound.Name(name))?.play()
    }

    private func scheduleAutoDismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 4_000_000_000)
            } catch {
                return
            }
            guard let self, !self.isRunning, self.hudPhase == .finished else { return }
            self.dismissResult()
        }
    }

    // MARK: - Helpers

    private static func makeClient(profile: ModelProfile, keyStore: any APIKeyStore) -> any ModelClient {
        switch profile.adapter {
        case .openAICompatible:
            return OpenAICompatibleClient(profile: profile, keyStore: keyStore)
        case .replay:
            return ReplayModelClient()
        }
    }

    private static func makeTraceFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("SayDo", isDirectory: true)
            .appendingPathComponent("traces", isDirectory: true)
            .appendingPathComponent("runs.jsonl", isDirectory: false)
    }

    private static func logSafe(_ text: String, limit: Int = 60) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    private static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription,
           !description.isEmpty {
            return description
        }
        return "发生未知错误（\(type(of: error))）。"
    }
}

@MainActor
private final class HUDApprover: PlanApproving {
    private weak var model: AppModel?

    init(model: AppModel) {
        self.model = model
    }

    func requestApproval(_ request: ApprovalRequest) async -> ApprovalDecision {
        guard let model else { return .deny }
        return await model.awaitApproval(request)
    }
}
