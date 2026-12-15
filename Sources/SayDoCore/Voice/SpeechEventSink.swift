import Foundation

/// 线程安全的事件汇集器：把音频线程的电平与识别队列的结果汇入 AsyncStream。
final class SpeechEventSink: @unchecked Sendable {
    let stream: AsyncStream<SpeechEvent>
    private let continuation: AsyncStream<SpeechEvent>.Continuation
    private let lock = NSLock()
    private var closed = false
    private var lastLevelAt: TimeInterval = 0
    private var lastAudioAt: TimeInterval = 0

    init() {
        var captured: AsyncStream<SpeechEvent>.Continuation?
        self.stream = AsyncStream { continuation in
            captured = continuation
        }
        self.continuation = captured!
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    func emit(_ event: SpeechEvent) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        continuation.yield(event)
    }

    func emitLevel(_ level: Float) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        guard !closed, now - lastLevelAt >= 0.04 else { return }
        lastLevelAt = now
        continuation.yield(.level(level))
    }

    /// 约 25Hz 发送原始 RMS 供停顿断句（VAD）使用，与波形电平分开节流。
    func emitAudioRMS(_ rms: Float) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        guard !closed, now - lastAudioAt >= 0.04 else { return }
        lastAudioAt = now
        continuation.yield(.audioRMS(rms))
    }

    func finish(text: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        continuation.yield(.final(text))
        continuation.finish()
    }

    func fail(_ error: VoiceEngineError) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        continuation.yield(.failed(error))
        continuation.finish()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        continuation.finish()
    }
}
