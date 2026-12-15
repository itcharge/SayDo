import Foundation
import SayDoCore

enum VoiceCaptureUIPhase: Equatable {
    case idle
    case preparing
    case listening
    case finalizing
}

struct VoiceSegmentDisplay: Identifiable, Equatable {
    let id: UUID
    let text: String
    var status: VoiceSegmentStatus
    var detail: String?
}

/// 语音 HUD 的展示状态。采集阶段字段由 VoiceController 写入，执行队列字段由 AppModel 写入。
struct VoiceDisplay: Equatable {
    var phase: VoiceCaptureUIPhase = .idle
    var draft: String = ""
    var level: Float = 0
    var elapsedMs: Int = 0
    var streamingEnabled = true
    var segments: [VoiceSegmentDisplay] = []
    var pendingRisk = false

    var isCapturing: Bool { phase != .idle }

    /// 聆听中显示右上角可复用的「取消 / 完成」按钮（准备与聆听阶段）。
    var showsToggle: Bool {
        phase == .preparing || phase == .listening
    }

    var committedCount: Int { segments.count }
    var completedCount: Int { segments.filter { $0.status == .completed }.count }
    var queuedCount: Int { segments.filter { $0.status == .queued }.count }

    var activeSegment: VoiceSegmentDisplay? {
        segments.first { $0.status == .running || $0.status == .awaitingApproval }
    }

    static func phase(from capturePhase: VoiceCapturePhase) -> VoiceCaptureUIPhase {
        switch capturePhase {
        case .idle: return .idle
        case .preparing: return .preparing
        case .listening: return .listening
        case .finalizing: return .finalizing
        }
    }
}
