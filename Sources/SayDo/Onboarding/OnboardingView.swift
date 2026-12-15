import AppKit
import Combine
import SayDoCore
import SwiftUI

struct OnboardingView: View {
    @ObservedObject var model: AppModel
    var onClose: (() -> Void)?

    @State private var snapshot: PermissionsSnapshot = SystemPermissions.snapshot()
    @State private var note: String?
    @State private var showResetConfirm = false
    @State private var audioInputCount = SystemPermissions.audioInputDeviceCount()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header

            VStack(spacing: 10) {
                ForEach(PermissionKind.allCases, id: \.self) { kind in
                    permissionCard(kind)
                }
            }

            Text("文本任务需要“辅助功能 + 屏幕录制”；当前语音识别引擎是\(model.voiceEnginePreference.title)（在设置 › 语音输入中配置），语音输入只需要“麦克风”权限。屏幕录制授权后必须重启应用才会生效，请点“重启并检查”。若系统设置里的开关已打开但这里仍显示未授权（或之前误点了“不允许”），点“重置授权记录…”清除旧记录并重启后重新请求。")
                .font(Theme.detail)
                .foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.well, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Theme.line, lineWidth: 0.75)
                }

            Spacer(minLength: 0)

            bottomBar
        }
        .padding(24)
        .frame(width: 680, height: 648, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            snapshot = SystemPermissions.snapshot()
            audioInputCount = SystemPermissions.audioInputDeviceCount()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // 用户从系统设置切回来时自动刷新权限状态。
            snapshot = SystemPermissions.snapshot()
            audioInputCount = SystemPermissions.audioInputDeviceCount()
        }
        .alert("重置授权记录？", isPresented: $showResetConfirm) {
            Button("重置并重启", role: .destructive) {
                resetPendingTCCAuthorizations()
            }
            Button("取消", role: .cancel) {}
        } message: {
            let targets = resetTargets
            Text("会清除系统设置中 SayDo 的\(targets.map(\.title).joined(separator: "、"))授权记录并重启应用，用于解决开关已打开却不生效、或之前误点拒绝后不再弹窗的问题；辅助功能授权不受影响。重启后请重新点“请求授权”。")
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            BrandOrb(size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text("权限与引导")
                    .font(.system(size: 20, weight: .semibold))
                    .tracking(-0.2)
                Text("SayDo 通过系统权限观察屏幕并执行操作，所有动作都在本机原生策略校验之后才会发生。")
                    .font(Theme.body)
                    .foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            CapsuleTag(
                snapshot.isReadyForTextRun ? "文本任务就绪" : "尚缺权限",
                icon: snapshot.isReadyForTextRun ? "checkmark" : "exclamationmark",
                tint: snapshot.isReadyForTextRun ? Theme.green : Theme.orange
            )
            .fixedSize()
        }
    }

    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let note {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.accent)
                    Text(note)
                        .font(Theme.detail)
                        .foregroundStyle(Theme.dim)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                Button("重新检查") {
                    recheck()
                }
                .buttonStyle(PillButtonStyle())
                Button("重启并检查") {
                    relaunchAndRecheck()
                }
                .buttonStyle(PillButtonStyle())
                .help("退出并重新打开 SayDo，再读取系统权限状态；屏幕录制授权后必须重启才生效。")
                if !resetTargets.isEmpty {
                    Button("重置授权记录…") {
                        showResetConfirm = true
                    }
                    .buttonStyle(QuietButtonStyle())
                    .help("清除本应用未授权的系统权限记录并重启，用于开关已打开却不生效、或之前误点拒绝后不再弹窗的情况。")
                }
                Spacer(minLength: 8)
                Button("完成") {
                    onClose?()
                }
                .buttonStyle(PillButtonStyle(mode: .primary))
            }
        }
    }

    private func permissionCard(_ kind: PermissionKind) -> some View {
        let state = snapshot[kind]
        let tint = state.isGranted ? Theme.green : Theme.orange
        return HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(tint.opacity(0.12))
                    .frame(width: 38, height: 38)
                Image(systemName: permissionIcon(kind))
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(state.isGranted ? Theme.accent : tint)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(kind.title)
                        .font(.system(size: 14, weight: .semibold))
                    CapsuleTag(
                        kind.isRequiredForTextRun ? "文本任务必需" : "语音阶段",
                        tint: kind.isRequiredForTextRun ? Theme.accent : nil
                    )
                    .fixedSize()
                    Spacer(minLength: 4)
                }
                Text(kind.purpose)
                    .font(Theme.detail)
                    .foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
                if kind == .microphone, audioInputCount == 0 {
                    Text("未检测到音频输入设备（当前电脑没有麦克风或未连接），连接麦克风后语音输入才能采集。")
                        .font(Theme.detail)
                        .foregroundStyle(Theme.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .trailing, spacing: 7) {
                HStack(spacing: 5) {
                    Image(systemName: state.isGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                    Text(state.title)
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(tint)
                .fixedSize()

                HStack(spacing: 6) {
                    if !state.isGranted {
                        Button("请求授权") {
                            request(kind)
                        }
                        .buttonStyle(PillButtonStyle(mode: .primary, compact: true))
                    }
                    Button("系统设置") {
                        SystemPermissions.openSystemSettings(for: kind)
                    }
                    .buttonStyle(PillButtonStyle(compact: true))
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.well, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.line, lineWidth: 0.75)
        }
    }

    private func permissionIcon(_ kind: PermissionKind) -> String {
        switch kind {
        case .accessibility: return "cursorarrow.motionlines"
        case .screenRecording: return "display"
        case .microphone: return "mic"
        }
    }

    // MARK: - Actions

    private func recheck() {
        snapshot = SystemPermissions.snapshot()
        audioInputCount = SystemPermissions.audioInputDeviceCount()
        DiagnosticLog.info("perm", "重新检查 \(Self.describe(snapshot))")
        let voiceReady = snapshot.isReadyForVoice
        if !snapshot.isReadyForTextRun {
            note = "仍缺少文本任务所需权限；若已在系统设置打开屏幕录制开关，请点“重启并检查”。"
        } else if !voiceReady {
            note = "文本任务所需权限已就绪；语音输入还缺少麦克风权限。若系统设置开关已开，请点“重启并检查”；仍显示未授权可点“重置授权记录…”。"
        } else if audioInputCount == 0 {
            note = "权限已全部就绪，但未检测到音频输入设备（麦克风），语音输入无法采集。"
        } else {
            note = "所需权限已全部就绪。"
        }
    }

    private func relaunchAndRecheck() {
        note = "正在重启 SayDo 并重新检查权限…"
        DiagnosticLog.info("perm", "请求重启并检查")
        if let error = AppRelaunch.relaunchForPermissionRecheck(terminate: { NSApp.terminate(nil) }) {
            DiagnosticLog.error("perm", "重启失败：\(error)")
            note = error
        }
    }

    /// 需要重置的 TCC 权限：当前未授权的屏幕录制 / 麦克风（辅助功能不归 tccutil 管）。
    private var resetTargets: [PermissionKind] {
        [.screenRecording, .microphone].filter { !snapshot[$0].isGranted }
    }

    private func resetPendingTCCAuthorizations() {
        let targets = resetTargets
        guard !targets.isEmpty else { return }
        for kind in targets {
            if let error = SystemPermissions.resetAuthorization(kind) {
                DiagnosticLog.error("perm", "重置\(kind.title)授权失败：\(error)")
                note = "重置\(kind.title)授权失败：\(error)"
                return
            }
        }
        DiagnosticLog.info("perm", "已重置授权记录 kinds=\(targets.map(\.rawValue).joined(separator: ","))，准备重启")
        relaunchAndRecheck()
    }

    private static func describe(_ snapshot: PermissionsSnapshot) -> String {
        "ax=\(snapshot.accessibility.rawValue) screen=\(snapshot.screenRecording.rawValue) mic=\(snapshot.microphone.rawValue) ready=\(snapshot.isReadyForTextRun) audioInputs=\(SystemPermissions.audioInputDeviceCount())"
    }

    private func request(_ kind: PermissionKind) {
        note = nil
        DiagnosticLog.info("perm", "请求授权 kind=\(kind.rawValue) before{ \(Self.describe(SystemPermissions.snapshot())) }")
        switch kind {
        case .accessibility:
            _ = SystemPermissions.promptAccessibility()
            snapshot = SystemPermissions.snapshot()
            if snapshot.accessibility.isGranted {
                note = "已获得辅助功能权限。"
            } else {
                SystemPermissions.openSystemSettings(for: .accessibility)
                note = "已打开“系统设置 › 隐私与安全性 › 辅助功能”。请打开 SayDo 的开关，然后点“重新检查”。"
            }

        case .screenRecording:
            let systemAllowed = SystemPermissions.promptScreenRecording()
            snapshot = SystemPermissions.snapshot()
            DiagnosticLog.info("perm", "屏幕录制请求返回 allowed=\(systemAllowed) after{ \(Self.describe(snapshot)) }")
            if snapshot.screenRecording.isGranted {
                note = "已获得屏幕录制权限。"
            } else if systemAllowed {
                // 系统已经记录授权，但当前进程仍在使用旧的 TCC 状态。
                note = "系统已允许屏幕录制；请点“重启并检查”让授权生效。"
            } else {
                // 之前请求过时系统不会再弹窗，也不会自动打开设置；直接带用户去开关页。
                SystemPermissions.openSystemSettings(for: .screenRecording)
                note = "已打开“系统设置 › 隐私与安全性 › 屏幕录制”。请打开 SayDo 的开关，再点“重启并检查”。若开关已打开但仍显示未授权，请点“重置屏幕录制授权…”后重新请求。"
            }

        case .microphone:
            Task { @MainActor in
                let granted = await SystemPermissions.promptMicrophone()
                snapshot = SystemPermissions.snapshot()
                audioInputCount = SystemPermissions.audioInputDeviceCount()
                if granted {
                    note = audioInputCount == 0
                        ? "已获得麦克风权限；但未检测到音频输入设备，请连接麦克风后再试。"
                        : "已获得麦克风权限。"
                } else if snapshot.microphone == .denied {
                    note = "麦克风权限已被拒绝（系统不会再次弹窗）。请点“系统设置”打开 SayDo 开关，或点“重置授权记录…”清除记录后重启重新请求。"
                } else {
                    note = "未获得麦克风权限；可点“系统设置”手动开启。"
                }
            }

        }
    }
}
