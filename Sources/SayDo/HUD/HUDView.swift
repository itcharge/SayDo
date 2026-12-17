import SayDoCore
import SwiftUI

struct HUDView: View {
    @ObservedObject var model: AppModel
    @FocusState private var commandFocused: Bool
    @Environment(\.colorScheme) private var appearance

    var body: some View {
        Group {
            switch model.hudPhase {
            case .command:
                commandView
            case .voice:
                voiceView
            case .running:
                runningView
            case .reviewing:
                reviewView(annotated: false)
            case .annotated:
                reviewView(annotated: true)
            case .finished:
                finishedView
            case .hidden:
                EmptyView()
            }
        }
        .padding(model.hudPhase == .running ? 12 : 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sayClickPanel()
        .onChange(of: model.hudPhase) { _, newPhase in
            commandFocused = (newPhase == .command)
        }
        .onAppear {
            if model.hudPhase == .command {
                commandFocused = true
            }
        }
        .onExitCommand {
            switch model.hudPhase {
            case .command:
                model.cancelCommandEntry()
            case .annotated, .finished:
                model.dismissResult()
            case .voice:
                model.stop()
            case .running, .reviewing:
                model.stop()
            case .hidden:
                break
            }
        }
    }

    // MARK: - Command entry

    private var commandView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                BrandOrb(size: 32)
                Text("SayDo")
                    .font(Theme.wordmark)
                    .tracking(-0.25)
                Text(profileBadge)
                    .font(Theme.detail)
                    .foregroundStyle(Theme.dim)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                CapsuleTag(model.runMode.title, icon: modeSymbolName)
                    .help(model.runMode.explanation)
                GlyphButton("slider.horizontal.3", "设置") {
                    model.openSettings?()
                }
            }

            composer

            if let error = model.inputError {
                inputErrorRow(error)
            } else {
                commandFooter
            }

            if !model.permissionsReady {
                permissionRow
            }
        }
    }

    private var composer: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let empty = model.draftInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 8) {
            TextField(
                "",
                text: $model.draftInstruction,
                prompt: Text("告诉我要在电脑上做什么，例如：打开访达…").foregroundStyle(Theme.dim)
            )
            .font(.system(size: 16))
            .textFieldStyle(.plain)
            .focused($commandFocused)
            .onSubmit {
                model.submitInstruction()
            }
            .onChange(of: model.draftInstruction) { _, _ in
                model.clearInputError()
            }
            VoiceMicButton {
                model.toggleVoiceButton?()
            }
            if empty {
                ShortcutKey("↵")
                    .accessibilityHidden(true)
            } else {
                Button {
                    model.submitInstruction()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Theme.onKey)
                        .frame(width: 34, height: 34)
                        .background { RoundControl(primary: true) }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("执行")
                .help("执行 · Enter")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background(Theme.inset.opacity(appearance == .dark ? 0.34 : 0.64), in: shape)
        .overlay {
            shape.strokeBorder(
                commandFocused ? Theme.accent.opacity(0.62) : Theme.line,
                lineWidth: commandFocused ? 1.25 : 1
            )
            .allowsHitTesting(false)
        }
    }

    private var commandFooter: some View {
        HStack(spacing: 8) {
            Text(model.runMode.explanation)
                .font(Theme.detail)
                .foregroundStyle(Theme.dim)
                .lineLimit(1)
                .help(model.runMode.explanation)
            Spacer(minLength: 8)
            ShortcutKey("↵ 执行")
            ShortcutKey("esc 收起")
        }
    }

    private func inputErrorRow(_ error: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Theme.orange)
            Text(error)
                .font(Theme.detail)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if !model.keyConfigured, model.currentProfile.adapter == .openAICompatible {
                Button("打开设置") {
                    model.openSettings?()
                }
                .buttonStyle(QuietButtonStyle())
                .fixedSize()
            }
        }
    }

    private var permissionRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.orange)
            Text("尚未授予辅助功能或屏幕录制权限，任务会在观察或执行阶段失败。")
                .font(Theme.detail)
                .foregroundStyle(Theme.orange)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("权限引导") {
                model.openOnboarding?()
            }
            .buttonStyle(PillButtonStyle(compact: true))
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Theme.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Voice

    private var voiceView: some View {
        let voice = model.voice
        let streaming = voice.streamingEnabled
        let clickToggleFinishes = model.voiceClickToggleFinishes
        let phaseTitle: String
        let phaseSubtitle: String
        switch voice.phase {
        case .idle:
            phaseTitle = "语音输入"
            phaseSubtitle = "点击麦克风按钮开始说话"
        case .preparing:
            phaseTitle = "正在准备麦克风…"
            phaseSubtitle = "音频只在内存中处理，不写入磁盘"
        case .listening:
            phaseTitle = streaming ? "正在聆听 · 边说边做" : "正在聆听"
            phaseSubtitle = clickToggleFinishes
                ? "点击右上角完成并执行 · Esc 取消"
                : "点击右上角取消聆听 · Esc 取消"
        case .finalizing:
            phaseTitle = "正在识别最后一句…"
            phaseSubtitle = "稍候整理结果"
        }
        let active = voice.phase == .listening || voice.phase == .preparing || voice.phase == .finalizing
        // 聆听中某个分句执行完/失败后，把结果直接显示在语音 HUD 标题上（仍在聆听、但不弹结果卡），
        // 让用户在当前停留的画面上就能看到「任务完成 · 已在提醒事项中新建待办“买牛奶”」。
        let recentOutcome: (title: String, detail: String, succeeded: Bool)? = {
            guard !model.isRunning, !model.outcomeTitle.isEmpty else { return nil }
            return (model.outcomeTitle, model.outcomeDetail, model.outcomeSucceeded)
        }()
        let shownTitle = recentOutcome?.title ?? phaseTitle
        let shownSubtitle = recentOutcome?.detail ?? phaseSubtitle
        let subtitleTint: Color = recentOutcome.map { $0.succeeded ? Theme.green : Theme.orange } ?? Theme.dim

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                BrandOrb(size: 30, active: active)
                VStack(alignment: .leading, spacing: 1) {
                    Text(shownTitle)
                        .font(Theme.heading)
                    Text(shownSubtitle)
                        .font(Theme.detail)
                        .foregroundStyle(subtitleTint)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 8)
                if voice.elapsedMs > 0 {
                    CapsuleTag(String(format: "%.0f 秒", Double(voice.elapsedMs) / 1000.0), icon: "timer")
                }
                CapsuleTag(streaming ? "边说边做" : "整段执行", icon: "waveform")
            }
            // 聆听时右上角悬浮语音切换按钮（独立小面板承接点击），这里为它留出位置。
            .padding(.trailing, voice.showsToggle ? 44 : 0)

            HStack(spacing: 10) {
                VoiceWaveform(level: voice.level, active: active)
                Text(voice.draft.isEmpty ? (voice.phase == .listening ? "请开始说话…" : "等待语音…") : voice.draft)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(voice.draft.isEmpty ? Theme.dim : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.inset.opacity(appearance == .dark ? 0.34 : 0.64), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Theme.line, lineWidth: 1)
                    .allowsHitTesting(false)
            }

            voiceSegmentSummary(voice)

            HStack(spacing: 6) {
                Text(streaming ? "分句稳定后立即执行，危险操作会先暂停等你确认" : "说完一整段后再执行")
                    .font(Theme.detail)
                    .foregroundStyle(Theme.dim)
                    .lineLimit(1)
                Spacer(minLength: 8)
                ShortcutKey(clickToggleFinishes ? "点击右上角完成 · Esc 取消" : "点击右上角取消 · Esc")
            }
        }
    }

    @ViewBuilder
    private func voiceSegmentSummary(_ voice: VoiceDisplay) -> some View {
        if voice.segments.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.rectangle")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.dim)
                Text(voice.streamingEnabled ? "已确认的分句会排入队列并立即执行" : "结束聆听后整段识别结果会作为一条指令执行")
                    .font(Theme.detail)
                    .foregroundStyle(Theme.dim)
                    .lineLimit(1)
            }
            .frame(height: 20)
        } else {
            let recent = Array(voice.segments.suffix(2))
            let startIndex = voice.segments.count - recent.count
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(recent.enumerated()), id: \.element.id) { offset, segment in
                    HStack(spacing: 6) {
                        Image(systemName: segmentSymbol(segment.status))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(segmentTint(segment.status))
                        Text("\(startIndex + offset + 1). \(segment.text)")
                            .font(Theme.detail)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 6)
                        Text(segmentStatusTitle(segment.status))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(segmentTint(segment.status))
                            .lineLimit(1)
                    }
                }
                if voice.segments.count > 2 {
                    Text("…共 \(voice.segments.count) 段，已完成 \(voice.completedCount) 段")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func segmentSymbol(_ status: VoiceSegmentStatus) -> String {
        switch status {
        case .queued: return "clock"
        case .running: return "play.circle.fill"
        case .awaitingApproval: return "hand.raised.fill"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .cancelled: return "minus.circle"
        case .merged: return "arrow.triangle.merge"
        }
    }

    private func segmentTint(_ status: VoiceSegmentStatus) -> Color {
        switch status {
        case .queued: return Theme.dim
        case .running: return Theme.accent
        case .awaitingApproval: return Theme.orange
        case .completed: return Theme.green
        case .failed: return Theme.red
        case .cancelled: return Theme.dim
        case .merged: return Theme.accent
        }
    }

    private func segmentStatusTitle(_ status: VoiceSegmentStatus) -> String {
        switch status {
        case .queued: return "排队中"
        case .running: return "执行中"
        case .awaitingApproval: return "等你确认"
        case .completed: return "已完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        case .merged: return "已并入当前指令"
        }
    }

    // MARK: - Running

    private var runningView: some View {
        HStack(spacing: 10) {
            BrandOrb(size: 32, active: true)
            VStack(alignment: .leading, spacing: 1) {
                Text("正在执行任务")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .tracking(0.3)
                Text(model.phaseLine.isEmpty ? "正在处理…" : model.phaseLine)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(model.phaseLine)
            }
            Spacer(minLength: 6)
            HStack(spacing: 5) {
                ShortcutKey(model.shortcutHint)
                Text("停止")
                    .font(Theme.detail)
                    .foregroundStyle(Theme.dim)
            }
            .fixedSize()
        }
    }

    // MARK: - Review / Annotated

    @ViewBuilder
    private func reviewView(annotated: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill((annotated ? Theme.accent : riskTint).opacity(0.12))
                        .frame(width: 32, height: 32)
                    Image(systemName: annotated ? "eye.fill" : riskIconName)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(annotated ? Theme.accent : riskTint)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(annotated ? "标注模式 · 不会执行" : riskHeadline)
                        .font(Theme.heading)
                    Text(annotated ? "只展示计划与定位，不向桌面注入任何操作" : (model.currentPlan?.isScopedApproval == true ? "只需确认标出的危险动作，其余普通动作直接执行" : "核对动作与目标后，再决定是否允许这一步"))
                        .font(Theme.detail)
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if let plan = model.currentPlan {
                    CapsuleTag("第 \(plan.step) 步", icon: "list.number")
                }
            }

            if let plan = model.currentPlan {
                let actions = plan.approvalActions

                if !plan.plan.note.isEmpty {
                    Text(plan.plan.note)
                        .font(Theme.body)
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if actions.isEmpty {
                    Text("这一步没有需要执行的界面动作。")
                        .font(Theme.body)
                        .foregroundStyle(Theme.dim)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(actions.enumerated()), id: \.offset) { index, reviewed in
                            HStack(spacing: 8) {
                                Text(String(format: "%02d", index + 1))
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(Theme.dim)
                                    .frame(width: 18, alignment: .leading)
                                Text(reviewed.action.displaySummary)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                Text(reviewed.risk.title)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(riskColor(reviewed.risk))
                                    .lineLimit(1)
                                    .padding(.horizontal, 7)
                                    .frame(height: 20)
                                    .background(riskColor(reviewed.risk).opacity(0.10), in: Capsule())
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 30)

                            if index < actions.count - 1 {
                                Divider()
                                    .overlay(Theme.line)
                                    .padding(.leading, 36)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Theme.line, lineWidth: 0.75)
                    }
                }

                if plan.isScopedApproval {
                    Text("本计划共 \(plan.executableSummaries.count) 个动作，其余普通动作将直接执行。")
                        .font(Theme.detail)
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    Text("本计划风险 \(plan.review.maxRisk.title)")
                        .foregroundStyle(riskColor(plan.review.maxRisk))
                    Text("·")
                    Text("任务基线 \(plan.review.taskRisk.title)")
                }
                .font(Theme.detail)
                .foregroundStyle(Theme.dim)
                .lineLimit(1)

                if let downgrade = plan.review.downgradeReason {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.caption)
                            .foregroundStyle(Theme.orange)
                        Text(downgrade)
                            .font(Theme.detail)
                            .foregroundStyle(Theme.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if plan.plan.isDone, let summary = plan.plan.summary, !summary.isEmpty {
                    Text("完成后汇报：\(summary)")
                        .font(Theme.detail)
                        .foregroundStyle(Theme.dim)
                        .lineLimit(2)
                }

                Spacer(minLength: 0)

                HStack(spacing: 8) {
                    if annotated {
                        Text("没有向桌面注入任何操作。")
                            .font(Theme.detail)
                            .foregroundStyle(Theme.dim)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Button("关闭") {
                            model.dismissResult()
                        }
                        .buttonStyle(PillButtonStyle(mode: .primary))
                    } else {
                        Text("只允许这一步；画面变化会作废并重新规划。")
                            .font(Theme.detail)
                            .foregroundStyle(Theme.dim)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Button("取消") {
                            model.denyCurrentPlan()
                        }
                        .buttonStyle(PillButtonStyle())
                        Button("允许这一步") {
                            model.approveCurrentPlan()
                        }
                        .buttonStyle(PillButtonStyle(mode: .primary))
                    }
                }
            } else {
                Text(annotated ? "计划已结束。" : "等待计划内容…")
                    .font(Theme.body)
                    .foregroundStyle(Theme.dim)
                Spacer(minLength: 0)
                if annotated {
                    HStack {
                        Spacer()
                        Button("关闭") {
                            model.dismissResult()
                        }
                        .buttonStyle(PillButtonStyle(mode: .primary))
                    }
                }
            }
        }
    }

    // MARK: - Finished

    private var finishedView: some View {
        let tint = model.outcomeSucceeded ? Theme.green : Theme.orange
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(tint.opacity(0.12))
                        .frame(width: 32, height: 32)
                    Image(systemName: model.outcomeSucceeded ? "checkmark" : "info")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(tint)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.outcomeTitle.isEmpty ? "已结束" : model.outcomeTitle)
                        .font(Theme.heading)
                    if !model.outcomeMeta.isEmpty {
                        Text(model.outcomeMeta)
                            .font(Theme.detail)
                            .foregroundStyle(Theme.dim)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
            }

            Text(model.outcomeDetail)
                .font(Theme.body)
                .foregroundStyle(.primary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Theme.line, lineWidth: 0.75)
                }

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    ShortcutKey(model.shortcutHint)
                    Text("开始新任务")
                        .font(Theme.detail)
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if !model.outcomeSucceeded, (model.outcomeDetail.contains("尚未配置") || model.outcomeDetail.contains("鉴权失败")) {
                    Button("语音设置") {
                        model.openSettings?()
                    }
                    .buttonStyle(QuietButtonStyle())
                    .fixedSize()
                } else if !model.outcomeSucceeded, model.outcomeDetail.contains("权限") {
                    Button("权限与引导") {
                        model.openOnboarding?()
                    }
                    .buttonStyle(QuietButtonStyle())
                    .fixedSize()
                }
                Button("关闭") {
                    model.dismissResult()
                }
                .buttonStyle(PillButtonStyle(mode: .primary))
            }
        }
    }

    // MARK: - Helpers

    private var modeSymbolName: String {
        switch model.runMode {
        case .annotate: return "eye"
        case .confirm: return "hand.raised"
        case .auto: return "checkmark.shield"
        }
    }

    private var riskLevel: RiskLevel {
        model.currentPlan?.review.maxRisk ?? .l2
    }

    private var riskIconName: String {
        riskLevel >= .l3 ? "exclamationmark.octagon.fill" : "hand.raised.fill"
    }

    private var riskTint: Color {
        riskLevel >= .l3 ? Theme.red : Theme.orange
    }

    private var riskHeadline: String {
        riskLevel >= .l3 ? "高风险操作 · 请确认" : "危险操作 · 请确认"
    }

    private func riskColor(_ risk: RiskLevel) -> Color {
        switch risk {
        case .l0: return Theme.dim
        case .l1: return Theme.accent
        case .l2: return Theme.orange
        case .l3: return Theme.red
        }
    }

    private var profileBadge: String {
        let profile = model.currentProfile
        if profile.adapter == .replay {
            return "\(profile.title) · 离线回放"
        }
        return "\(profile.modelID) · \(profile.dataBoundary == .cloud ? "云端" : "本机")"
    }
}


/// 指令框里的语音按钮：点击进入持续聆听，聆听态由语音 HUD 右上角的同一按钮取消/完成。
private struct VoiceMicButton: View {
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "mic.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(hovered ? Theme.accent : .primary)
                .frame(width: 34, height: 34)
                .background {
                    Circle()
                        .fill(hovered ? Theme.accent.opacity(0.16) : Theme.inset.opacity(0.34))
                }
                .overlay {
                    Circle()
                        .strokeBorder(hovered ? Theme.accent.opacity(0.7) : Theme.line, lineWidth: 1)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel("开始语音输入")
        .help("点击开始语音输入")
    }
}

/// 语音电平波形：由输入 tap 的 40ms 节流电平驱动。
private struct VoiceWaveform: View {
    let level: Float
    let active: Bool

    private static let weights: [CGFloat] = [0.4, 0.7, 1.0, 0.78, 1.0, 0.72, 0.38]

    var body: some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(0..<Self.weights.count, id: \.self) { index in
                let clamped = CGFloat(min(max(level, 0), 1))
                let base: CGFloat = active ? 3.5 : 2.5
                let height = base + clamped * 17 * Self.weights[index]
                Capsule()
                    .fill(active ? Theme.accent : Theme.dim.opacity(0.5))
                    .frame(width: 2.5, height: height)
            }
        }
        .frame(width: 40, height: 22)
    }
}
