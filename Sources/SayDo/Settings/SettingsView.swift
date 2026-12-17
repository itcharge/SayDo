import AppKit
import SayDoCore
import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: AppModel
    /// 右侧显示哪个面板：模型配置（某个模型档案）或全局语音配置。
    @State private var showsVoiceSettings = false

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider().overlay(Theme.line)
            HStack(spacing: 0) {
                sidebar
                Divider().overlay(Theme.line)
                if showsVoiceSettings {
                    VoiceSettingsEditor(model: model)
                } else {
                    ProfileEditor(model: model, profile: model.currentProfile)
                        .id(model.selectedProfileID)
                }
            }
        }
        .frame(minWidth: 800, minHeight: 560)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Top bar

    private var topBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                BrandOrb(size: 30)
                Text("SayDo")
                    .font(Theme.wordmark)
                    .tracking(-0.25)
                Text("设置")
                    .font(Theme.heading)
                    .foregroundStyle(Theme.dim)
                Spacer(minLength: 12)
                Picker("运行模式", selection: runModeBinding) {
                    ForEach(RunMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 300)
                Toggle("隐私模式", isOn: privacyModeBinding)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .help("只采集目标应用窗口，其他应用窗口与密码输入框在编码前涂黑；找不到目标时整帧涂黑。")
                Button("权限与引导") {
                    model.openOnboarding?()
                }
                .buttonStyle(PillButtonStyle(compact: true))
                .help("查看并授予辅助功能、屏幕录制等系统权限")
            }
            Text("当前是“\(model.runMode.title)”模式：\(model.runMode.explanation)。只有保存、发送、删除、支付等危险操作会停下来请你确认。")
                .font(Theme.detail)
                .foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
            if model.privacyModeEnabled {
                Text("隐私模式已开启：模型只会看到目标应用窗口，其他应用窗口与密码输入框会被涂黑。")
                    .font(Theme.detail)
                    .foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var runModeBinding: Binding<RunMode> {
        Binding(
            get: { model.runMode },
            set: { model.setRunMode($0) }
        )
    }

    private var privacyModeBinding: Binding<Bool> {
        Binding(
            get: { model.privacyModeEnabled },
            set: { model.setPrivacyModeEnabled($0) }
        )
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                sectionHeader("模型配置")
                VStack(spacing: 4) {
                    ForEach(model.profiles) { profile in
                        profileRow(profile)
                    }
                }
                Button {
                    showsVoiceSettings = false
                    _ = model.addProfile()
                } label: {
                    Label("新增配置", systemImage: "plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 6)
                .padding(.bottom, 4)

                Divider().overlay(Theme.line).padding(.vertical, 4)

                sectionHeader("语音配置")
                voiceRow
                Text("语音输入为全局设置，独立于上方模型配置。")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 14)
        }
        .frame(width: 236)
        .background(Color.primary.opacity(0.022))
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.dim)
            .tracking(0.4)
            .padding(.horizontal, 6)
    }

    private func profileRow(_ profile: ModelProfile) -> some View {
        let selected = !showsVoiceSettings && profile.id == model.selectedProfileID
        let subtitle = profile.adapter == .replay ? "离线回放" : profile.modelID
        return sidebarRow(
            title: profile.title,
            subtitle: subtitle.isEmpty ? "未填写模型 ID" : subtitle,
            icon: profile.adapter == .replay ? "arrow.triangle.2.circlepath" : "cpu",
            selected: selected
        ) {
            showsVoiceSettings = false
            model.selectProfile(profile.id)
        }
    }

    private var voiceRow: some View {
        sidebarRow(
            title: "语音输入",
            subtitle: model.voiceEnginePreference.title,
            icon: "waveform",
            selected: showsVoiceSettings
        ) {
            showsVoiceSettings = true
        }
    }

    private func sidebarRow(
        title: String,
        subtitle: String,
        icon: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(selected ? Theme.accent.opacity(0.14) : Theme.well)
                        .frame(width: 30, height: 30)
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(selected ? Theme.accent : Theme.dim)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if selected {
                    Circle()
                        .fill(Theme.accent)
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Theme.selected.gradient)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Theme.line, lineWidth: 0.75)
                        )
                        .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Profile editor

private struct ProfileEditor: View {
    @ObservedObject var model: AppModel
    let profileID: String

    @State private var draft: ModelProfile
    @State private var baseURLString: String
    @State private var apiKeyInput = ""
    @State private var keyMessage: String?
    @State private var keyFailed = false
    @State private var saveMessage: String?
    @State private var saveFailed = false
    @State private var testing = false
    @State private var testResult: String?
    @State private var confirmingDelete = false

    init(model: AppModel, profile: ModelProfile) {
        self.model = model
        self.profileID = profile.id
        _draft = State(initialValue: profile)
        _baseURLString = State(initialValue: profile.baseURL.absoluteString)
    }

    private var isBuiltIn: Bool {
        profileID == ModelProfile.deepSeekFlashID
    }

    private var isReplay: Bool {
        draft.adapter == .replay
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    titleRow

                    card("模型配置", icon: "cpu") {
                        fieldRow("显示名称") {
                            TextField("例如：DeepSeek-Flash 4.1", text: $draft.title)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 320)
                        }
                        fieldRow("接口类型") {
                            Picker("接口类型", selection: $draft.adapter) {
                                Text(AdapterKind.openAICompatible.title).tag(AdapterKind.openAICompatible)
                                Text(AdapterKind.replay.title).tag(AdapterKind.replay)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .frame(maxWidth: 220, alignment: .leading)
                        }
                        fieldRow("模型 ID") {
                            TextField(isReplay ? "离线回放可留空" : "例如：deepseek-flash", text: $draft.modelID)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 320)
                                .disabled(isReplay)
                        }
                        fieldRow("Base URL") {
                            TextField("https://api.deepseek.com", text: $baseURLString)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 320)
                                .disabled(isReplay)
                        }
                        fieldRow("数据边界") {
                            Picker("数据边界", selection: $draft.dataBoundary) {
                                Text("云端（截图会发给模型提供方）").tag(DataBoundary.cloud)
                                Text("本机（不离开这台电脑）").tag(DataBoundary.local)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .frame(maxWidth: 280, alignment: .leading)
                        }
                        if isReplay {
                            Text("离线回放不发送任何网络请求也不需要 API Key，用于在无网络、无密钥的情况下验证整条链路。")
                                .font(Theme.detail)
                                .foregroundStyle(Theme.dim)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    card("能力与思考", icon: "brain") {
                        Toggle("支持图像输入（视觉）", isOn: $draft.capabilities.vision)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        Toggle("支持 JSON 输出约束（response_format: json_object）", isOn: $draft.capabilities.jsonObjectMode)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        Toggle("支持严格 JSON Schema（response_format: json_schema，输出更稳定；不支持会自动降级）", isOn: $draft.capabilities.jsonSchemaMode)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        Toggle("支持流式输出（stream，边生成边预跑安全校验）", isOn: $draft.capabilities.streaming)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        fieldRow("思考模式") {
                            Picker("思考模式", selection: $draft.reasoning) {
                                ForEach(ReasoningMode.allCases, id: \.self) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .frame(maxWidth: 180, alignment: .leading)
                        }
                        fieldRow("关闭思考字段") {
                            Picker("关闭思考字段", selection: $draft.thinkingParameter) {
                                ForEach(ThinkingParameter.allCases, id: \.self) { parameter in
                                    Text(parameter.title).tag(parameter)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .frame(maxWidth: 320, alignment: .leading)
                        }
                        Text("规划器依赖图像输入，关闭视觉能力后该配置无法执行任务。实时操作建议关闭思考。")
                            .font(Theme.detail)
                            .foregroundStyle(Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    card("截图与请求限制", icon: "camera.viewfinder") {
                        Stepper(
                            "截图最长边：\(draft.imagePolicy.maxSide) px",
                            value: $draft.imagePolicy.maxSide,
                            in: 256...4096,
                            step: 64
                        )
                        .font(Theme.body)
                        HStack(spacing: 10) {
                            Text("JPEG 质量：\(Int((draft.imagePolicy.jpegQuality * 100).rounded()))%")
                                .font(Theme.body)
                                .frame(width: 160, alignment: .leading)
                            Slider(value: $draft.imagePolicy.jpegQuality, in: 0.3...0.95, step: 0.01)
                                .frame(maxWidth: 240)
                        }
                        fieldRow("图像细节") {
                            Picker("图像细节", selection: $draft.imagePolicy.detail) {
                                Text("高（high）").tag(ImageDetail.high)
                                Text("低（low）").tag(ImageDetail.low)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .frame(maxWidth: 160, alignment: .leading)
                        }
                        Stepper(
                            "请求超时：\(Int(draft.limits.timeout)) 秒",
                            value: $draft.limits.timeout,
                            in: 5...300,
                            step: 5
                        )
                        .font(Theme.body)
                        Stepper(
                            "最大输出：\(draft.limits.maxOutputTokens) tokens",
                            value: $draft.limits.maxOutputTokens,
                            in: 64...8192,
                            step: 64
                        )
                        .font(Theme.body)
                        Stepper(
                            "5xx 重试次数：\(draft.limits.maxRetries)",
                            value: $draft.limits.maxRetries,
                            in: 0...3
                        )
                        .font(Theme.body)
                    }

                    if !isReplay {
                        keyCard
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider().overlay(Theme.line)
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(Color.primary.opacity(0.018))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert("删除模型配置？", isPresented: $confirmingDelete) {
            Button("删除", role: .destructive) {
                deleteProfile()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除“\(draft.title)”及保存在钥匙串中的对应密钥，且无法恢复。")
        }
    }

    // MARK: - Subviews

    private var titleRow: some View {
        HStack(spacing: 8) {
            Text(draft.title.isEmpty ? "未命名配置" : draft.title)
                .font(.system(size: 18, weight: .semibold))
                .lineLimit(1)
            CapsuleTag(draft.adapter.title)
            if isBuiltIn {
                CapsuleTag("内置预设", icon: "seal", tint: Theme.accent)
            }
            Spacer(minLength: 8)
        }
    }

    private var keyCard: some View {
        card("模型 API Key（调用上方模型，只存钥匙串）", icon: "key") {
            fieldRow("当前状态") {
                HStack(spacing: 6) {
                    Image(systemName: model.keyConfigured ? "checkmark.seal.fill" : "key.slash")
                        .foregroundStyle(model.keyConfigured ? Theme.green : Theme.orange)
                    Text(model.keyStatusMessage)
                        .font(Theme.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            fieldRow("模型 API Key") {
                HStack(spacing: 8) {
                    SecureField("粘贴模型 API Key 后点击保存", text: $apiKeyInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 260)
                    Button("保存密钥") {
                        saveKey()
                    }
                    .buttonStyle(PillButtonStyle(compact: true))
                    .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("删除") {
                        deleteKey()
                    }
                    .buttonStyle(PillButtonStyle(mode: .danger, compact: true))
                    .disabled(!model.keyConfigured)
                    .help("删除已保存到钥匙串的模型密钥")
                }
            }
            if let keyMessage {
                Text(keyMessage)
                    .font(Theme.detail)
                    .foregroundStyle(keyFailed ? Theme.red : Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            fieldRow("连接测试") {
                HStack(spacing: 8) {
                    Button(testing ? "测试中…" : "测试连接") {
                        runTest()
                    }
                    .buttonStyle(PillButtonStyle(compact: true))
                    .disabled(testing || !model.keyConfigured)
                    if testing {
                        ProgressView()
                            .controlSize(.small)
                    }
                    if let testResult {
                        Text(testResult)
                            .font(Theme.detail)
                            .foregroundStyle(Theme.dim)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Text("这里保存的是调用上方模型（例如 DeepSeek）的 API Key，只存在本机钥匙串；与左侧「语音配置」里的讯飞 APIKey / OpenAI API Key 相互独立。测试只发送一条极小的文本请求，用于验证鉴权、模型名与响应格式，不会发送屏幕内容或截图。")
                .font(Theme.detail)
                .foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("保存修改") {
                save()
            }
            .buttonStyle(PillButtonStyle(mode: .primary))

            Button("还原") {
                reload()
            }
            .buttonStyle(PillButtonStyle())

            if let saveMessage {
                Text(saveMessage)
                    .font(Theme.detail)
                    .foregroundStyle(saveFailed ? Theme.red : Theme.green)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button("删除此配置") {
                confirmingDelete = true
            }
            .buttonStyle(PillButtonStyle(mode: .danger))
            .disabled(isBuiltIn)
            .help(isBuiltIn ? "内置 DeepSeek 预设不可删除" : "删除该配置及钥匙串中对应的密钥")
        }
        .padding(.top, 2)
    }

    // MARK: - Layout helpers

    private func card<Content: View>(
        _ title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.dim)
                    .tracking(0.2)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.well, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.line, lineWidth: 0.75)
        }
    }

    private func fieldRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(Theme.body)
                .foregroundStyle(Theme.dim)
                .frame(width: 128, alignment: .leading)
            content()
        }
    }

    // MARK: - Actions

    private func save() {
        let trimmedURL = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL), url.scheme != nil, url.host != nil else {
            saveMessage = "Base URL 格式无效，例如 https://api.deepseek.com。"
            saveFailed = true
            return
        }
        draft.baseURL = url
        if let error = model.saveProfileEdits(draft) {
            saveMessage = error
            saveFailed = true
        } else {
            if let saved = model.profile(withID: profileID) {
                draft = saved
                baseURLString = saved.baseURL.absoluteString
            }
            saveMessage = "已保存。"
            saveFailed = false
            testResult = nil
        }
    }

    private func reload() {
        if let latest = model.profile(withID: profileID) {
            draft = latest
            baseURLString = latest.baseURL.absoluteString
        }
        apiKeyInput = ""
        saveMessage = nil
        keyMessage = nil
        testResult = nil
    }

    private func deleteProfile() {
        if let error = model.deleteProfile(id: profileID) {
            saveMessage = error
            saveFailed = true
        }
    }

    private func saveKey() {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if let error = model.saveAPIKey(trimmed, forProfileID: profileID) {
            keyMessage = error
            keyFailed = true
        } else {
            apiKeyInput = ""
            keyMessage = "已把密钥保存到钥匙串。"
            keyFailed = false
            testResult = nil
        }
    }

    private func deleteKey() {
        if let error = model.deleteSavedAPIKey(forProfileID: profileID) {
            keyMessage = error
            keyFailed = true
        } else {
            keyMessage = "已删除钥匙串中的密钥。"
            keyFailed = false
            testResult = nil
        }
    }

    private func runTest() {
        testing = true
        testResult = nil
        var snapshot = draft
        let trimmedURL = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmedURL), url.scheme != nil, url.host != nil {
            snapshot.baseURL = url
        }
        Task { @MainActor in
            let result = await model.testConnection(profile: snapshot)
            testResult = result
            testing = false
        }
    }
}

// MARK: - Voice settings editor（全局语音配置，独立于模型配置）

private struct VoiceSettingsEditor: View {
    @ObservedObject var model: AppModel
    @State private var voiceSnapshot: PermissionsSnapshot = SystemPermissions.snapshot()
    @State private var xfyunAppID = ""
    @State private var xfyunAPIKeyInput = ""
    @State private var xfyunAPISecretInput = ""
    @State private var xfyunMessage: String?
    @State private var xfyunMessageFailed = false
    @State private var openAIKeyInput = ""
    @State private var openAIModelInput = OpenAIVoiceConfig.defaultModel
    @State private var openAIBaseURLInput = OpenAIVoiceConfig.defaultBaseURL
    @State private var openAIMessage: String?
    @State private var openAIMessageFailed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Text("语音配置")
                        .font(.system(size: 18, weight: .semibold))
                    CapsuleTag(model.voiceEnginePreference.title)
                    Spacer(minLength: 8)
                }
                Text("语音输入是全局设置，与左侧「模型配置」相互独立：这里负责把语音转成文字，再交给当前模型配置去理解与执行。")
                    .font(Theme.detail)
                    .foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)

                card("语音输入", icon: "waveform") {
                    Toggle(
                        "边说边做：分句稳定后立即执行",
                        isOn: Binding(
                            get: { model.voiceStreamingEnabled },
                            set: { model.setVoiceStreamingEnabled($0) }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(model.voiceEnginePreference == .openAI)
                    .help(model.voiceEnginePreference == .openAI ? "OpenAI 语音直连是结束聆听后整段整理，不支持边说边做" : "")

                    fieldRow("语音语言") {
                        Picker("语音语言", selection: Binding(
                            get: { model.voiceLocalePreference },
                            set: { model.setVoiceLocalePreference($0) }
                        )) {
                            ForEach(VoiceLocalePreference.allCases, id: \.self) { preference in
                                Text(preference.title).tag(preference)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: 200, alignment: .leading)
                    }

                    fieldRow("识别引擎") {
                        Picker("识别引擎", selection: Binding(
                            get: { model.voiceEnginePreference },
                            set: { model.setVoiceEnginePreference($0) }
                        )) {
                            ForEach(VoiceEnginePreference.allCases, id: \.self) { engine in
                                Text(engine.title).tag(engine)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: 220, alignment: .leading)
                    }

                    Text(engineExplanationText)
                        .font(Theme.detail)
                        .foregroundStyle(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)

                    fieldRow("语音权限") {
                        HStack(spacing: 10) {
                            voicePermissionTag("麦克风", state: voiceSnapshot.microphone)
                            Button("重新检查") {
                                voiceSnapshot = SystemPermissions.snapshot()
                            }
                            .buttonStyle(PillButtonStyle(compact: true))
                            Button("权限与引导") {
                                model.openOnboarding?()
                            }
                            .buttonStyle(PillButtonStyle(compact: true))
                        }
                    }

                    if !SystemPermissions.hasAudioInputDevice() {
                        Text("未检测到音频输入设备（麦克风）：连接麦克风或带麦克风的耳机后，语音输入才能采集。")
                            .font(Theme.detail)
                            .foregroundStyle(Theme.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(model.voiceStreamingEnabled && !model.voiceClickToggleFinishes
                        ? "点击指令框里的麦克风按钮进入持续聆听；已确认的分句会立即排队执行。遇到保存、发送、删除、支付等危险操作时，会先停下来等你确认；聆听中点击语音按钮或按 Esc 可取消本次聆听并清空未执行队列。"
                        : "点击指令框里的麦克风按钮进入持续聆听（再次点击语音按钮结束并提交，按 Esc 取消）；把整段识别结果作为一条指令执行。")
                        .font(Theme.detail)
                        .foregroundStyle(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if model.voiceEnginePreference == .xfyun {
                    xfyunConfigSection
                } else {
                    openAIVoiceConfigSection
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            voiceSnapshot = SystemPermissions.snapshot()
            model.refreshXfyunStatus()
            model.refreshOpenAIVoiceStatus()
            if xfyunAppID.isEmpty {
                xfyunAppID = model.xfyunConfig.appID
            }
            if openAIKeyInput.isEmpty {
                openAIModelInput = model.openAIVoiceConfig.model
                openAIBaseURLInput = model.openAIVoiceConfig.baseURL
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            voiceSnapshot = SystemPermissions.snapshot()
        }
    }

    private var engineExplanationText: String {
        switch model.voiceEnginePreference {
        case .xfyun:
            return model.voiceLocalePreference.explanation + "。当前使用讯飞语音听写：音频会通过加密 WebSocket 实时发送到科大讯飞语音听写服务（iat-api.xfyun.cn），只在内存中处理、不写入磁盘，也不会上传给规划模型。"
        case .openAI:
            return "当前使用 OpenAI 语音直连大模型：结束聆听后把整段音频（16kHz PCM）通过 HTTPS 直接发给 OpenAI 多模态模型，由模型理解语义并整理成一条指令文本，再交给规划模型执行；音频只在内存中处理、不写入磁盘。不支持边说边做，结束后整段执行。"
        }
    }

    private var openAIVoiceConfigSection: some View {
        card("OpenAI 语音直连配置", icon: "key") {
            fieldRow("配置状态") {
                HStack(spacing: 6) {
                    Image(systemName: model.openAIVoiceConfigured ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(model.openAIVoiceConfigured ? Theme.green : Theme.orange)
                    Text(model.openAIVoiceStatusMessage.isEmpty ? "未配置 OpenAI 语音直连" : model.openAIVoiceStatusMessage)
                        .font(Theme.body)
                        .foregroundStyle(model.openAIVoiceStatusFailed ? Theme.red : (model.openAIVoiceConfigured ? Color.primary : Theme.orange))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            fieldRow("OpenAI API Key") {
                SecureField(model.openAIVoiceConfigured ? "已保存，留空则保持不变" : "OpenAI API Key（sk-…）", text: $openAIKeyInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 320)
            }
            fieldRow("模型") {
                TextField("例如：\(OpenAIVoiceConfig.defaultModel)", text: $openAIModelInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 320)
            }
            fieldRow("Base URL") {
                TextField("https://api.openai.com/v1", text: $openAIBaseURLInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 320)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button("保存 OpenAI 配置") {
                    saveOpenAIVoice()
                }
                .buttonStyle(PillButtonStyle(compact: true))
                .disabled(openAIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !model.openAIVoiceConfigured)
                Button("清除配置") {
                    clearOpenAIVoice()
                }
                .buttonStyle(PillButtonStyle(mode: .danger, compact: true))
                .disabled(!model.openAIVoiceConfigured && openAIKeyInput.isEmpty)
                if let openAIMessage {
                    Text(openAIMessage)
                        .font(Theme.detail)
                        .foregroundStyle(openAIMessageFailed ? Theme.red : Theme.green)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("在 platform.openai.com 创建 API Key 后填入；API Key 只保存在本机钥匙串，模型与 Base URL 保存在偏好设置（请求发送到 Base URL/responses，请求体设置 store=false）。Responses API 的音频输入目前需要使用支持音频理解的模型（默认 \(OpenAIVoiceConfig.defaultModel)）；gpt-6.1 Terra、gpt-6.1 Sol 等只支持文本与图片输入，不能用于语音直连。通过代理访问时把 Base URL 改成代理地址即可。使用 OpenAI 语音直连只需要麦克风权限。")
                .font(Theme.detail)
                .foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var xfyunConfigSection: some View {
        card("讯飞语音听写配置", icon: "key") {
            fieldRow("配置状态") {
                HStack(spacing: 6) {
                    Image(systemName: model.xfyunConfigured ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(model.xfyunConfigured ? Theme.green : Theme.orange)
                    Text(model.xfyunStatusMessage.isEmpty ? "未配置讯飞语音听写" : model.xfyunStatusMessage)
                        .font(Theme.body)
                        .foregroundStyle(model.xfyunStatusFailed ? Theme.red : (model.xfyunConfigured ? Color.primary : Theme.orange))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            fieldRow("AppID") {
                TextField("讯飞开放平台应用的 AppID", text: $xfyunAppID)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 320)
            }
            fieldRow("APIKey") {
                SecureField(model.xfyunConfigured ? "已保存，留空则保持不变" : "讯飞应用的 APIKey", text: $xfyunAPIKeyInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 320)
            }
            fieldRow("APISecret") {
                SecureField(model.xfyunConfigured ? "已保存，留空则保持不变" : "讯飞应用的 APISecret", text: $xfyunAPISecretInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 320)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button("保存讯飞配置") {
                    saveXfyun()
                }
                .buttonStyle(PillButtonStyle(compact: true))
                .disabled(xfyunAppID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !model.xfyunConfigured)
                Button("清除配置") {
                    clearXfyun()
                }
                .buttonStyle(PillButtonStyle(mode: .danger, compact: true))
                .disabled(!model.xfyunConfigured && xfyunAppID.isEmpty)
                if let xfyunMessage {
                    Text(xfyunMessage)
                        .font(Theme.detail)
                        .foregroundStyle(xfyunMessageFailed ? Theme.red : Theme.green)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("在讯飞开放平台（console.xfyun.cn）创建应用并开通「语音听写（流式版）」后，把 AppID、APIKey 与 APISecret 填入。AppID 保存在偏好设置，APIKey 与 APISecret 只保存在本机钥匙串；语音输入只需要麦克风权限。这里保存的是讯飞语音听写应用的凭证，与左侧模型配置里的模型 API Key 相互独立。")
                .font(Theme.detail)
                .foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func voicePermissionTag(_ title: String, state: PermissionState) -> some View {
        let granted = state.isGranted
        return HStack(spacing: 5) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 11))
            Text("\(title)：\(state.title)")
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(granted ? Theme.green : Theme.orange)
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background((granted ? Theme.green : Theme.orange).opacity(0.10), in: Capsule())
    }

    // MARK: - Layout helpers

    private func card<Content: View>(
        _ title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.dim)
                    .tracking(0.2)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.well, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.line, lineWidth: 0.75)
        }
    }

    private func fieldRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(Theme.body)
                .foregroundStyle(Theme.dim)
                .frame(width: 128, alignment: .leading)
            content()
        }
    }

    // MARK: - Actions

    private func saveXfyun() {
        if let error = model.saveXfyunConfig(
            appID: xfyunAppID,
            apiKey: xfyunAPIKeyInput,
            apiSecret: xfyunAPISecretInput
        ) {
            xfyunMessage = error
            xfyunMessageFailed = true
        } else {
            xfyunAPIKeyInput = ""
            xfyunAPISecretInput = ""
            xfyunAppID = model.xfyunConfig.appID
            xfyunMessage = "已保存讯飞配置。"
            xfyunMessageFailed = false
        }
    }

    private func clearXfyun() {
        if let error = model.clearXfyunConfig() {
            xfyunMessage = error
            xfyunMessageFailed = true
        } else {
            xfyunAppID = ""
            xfyunAPIKeyInput = ""
            xfyunAPISecretInput = ""
            xfyunMessage = "已清除讯飞配置。"
            xfyunMessageFailed = false
        }
    }

    private func saveOpenAIVoice() {
        if let error = model.saveOpenAIVoiceConfig(
            apiKey: openAIKeyInput,
            model: openAIModelInput,
            baseURL: openAIBaseURLInput
        ) {
            openAIMessage = error
            openAIMessageFailed = true
        } else {
            openAIKeyInput = ""
            openAIModelInput = model.openAIVoiceConfig.model
            openAIBaseURLInput = model.openAIVoiceConfig.baseURL
            openAIMessage = "已保存 OpenAI 配置。"
            openAIMessageFailed = false
        }
    }

    private func clearOpenAIVoice() {
        if let error = model.clearOpenAIVoiceConfig() {
            openAIMessage = error
            openAIMessageFailed = true
        } else {
            openAIKeyInput = ""
            openAIModelInput = OpenAIVoiceConfig.defaultModel
            openAIBaseURLInput = OpenAIVoiceConfig.defaultBaseURL
            openAIMessage = "已清除 OpenAI 配置。"
            openAIMessageFailed = false
        }
    }
}
