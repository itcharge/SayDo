@preconcurrency import AVFoundation
import Foundation

/// OpenAI 语音直连大模型引擎。
///
/// 流程：AVAudioEngine 采集麦克风 → AVAudioConverter 重采样为 16kHz / 16bit / 单声道 PCM（只在内存）→
/// 松手后把整段音频 base64 后通过 Responses API 的 `input_audio` 直接发给 OpenAI 多模态模型 →
/// 模型理解语义并输出一条规范化的指令文本（作为 `.final` 事件）。
///
/// 不依赖系统“语音识别”权限与“听写”开关，只需要麦克风权限；松手后整段执行，不支持边说边做。
@MainActor
public final class OpenAIVoiceEngine: SpeechEngine {
    private static let setupQueue = DispatchQueue(
        label: "com.saydo.openai.voice.setup",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let config: OpenAIVoiceConfig

    public init(config: OpenAIVoiceConfig) {
        self.config = config
    }

    public func start(locale: Locale) async throws -> any SpeechSession {
        let config = self.config.trimmed
        guard config.isComplete else {
            throw VoiceEngineError.openAINotConfigured
        }

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            let granted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                AVCaptureDevice.requestAccess(for: .audio) { allowed in
                    continuation.resume(returning: allowed)
                }
            }
            guard granted else { throw VoiceEngineError.microphonePermissionDenied }
        case .denied, .restricted:
            throw VoiceEngineError.microphonePermissionDenied
        @unknown default:
            throw VoiceEngineError.microphonePermissionDenied
        }

        let queue = Self.setupQueue
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<any SpeechSession, Error>) in
            queue.async {
                do {
                    let session = try Self.buildSession(config: config, locale: locale)
                    Self.log("engine ready model=\(config.model)")
                    continuation.resume(returning: session)
                } catch {
                    Self.log("engine build failed: \(error.localizedDescription)")
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func buildSession(
        config: OpenAIVoiceConfig,
        locale: Locale
    ) throws -> OpenAIVoiceSession {
        log("build begin locale=\(locale.identifier) model=\(config.model)")
        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        log("input format sr=\(Int(format.sampleRate)) ch=\(format.channelCount)")
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw VoiceEngineError.audioStartFailed("未检测到音频输入设备，请连接麦克风后再试")
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16000,
            channels: 1,
            interleaved: true
        ) else {
            throw VoiceEngineError.audioStartFailed("无法创建 OpenAI 语音所需的音频格式")
        }
        guard let converter = AVAudioConverter(from: format, to: targetFormat) else {
            throw VoiceEngineError.audioStartFailed("无法初始化音频重采样器")
        }
        converter.primeMethod = .none

        let sink = SpeechEventSink()
        let stats = AudioTapStats()
        let session = OpenAIVoiceSession(
            config: config,
            locale: locale,
            audioEngine: audioEngine,
            inputNode: inputNode,
            sourceFormat: format,
            targetFormat: targetFormat,
            converter: converter,
            sink: sink,
            tapStats: stats
        )

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak session] buffer, _ in
            let rms = AudioProbe.rawRMS(of: buffer)
            stats.record(rms: rms, frames: Int(buffer.frameLength))
            sink.emitLevel(AudioProbe.level(from: buffer))
            sink.emitAudioRMS(rms)
            session?.append(buffer)
        }
        log("tap installed")

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            session.abort()
            throw VoiceEngineError.audioStartFailed(error.localizedDescription)
        }
        log("audio start done")
        return session
    }

    nonisolated static func log(_ message: String) {
        DiagnosticLog.info("openai-voice", message)
    }
}

/// OpenAI 语音直连会话：串行队列保护音频转换与 PCM 缓存；松手后上传整段音频并等待模型返回。
public final class OpenAIVoiceSession: SpeechSession, @unchecked Sendable {
    /// 单次录音最多保留的 PCM 字节数（16kHz 16bit 单声道 20 分钟 ≈ 38.4MB），与 OpenAI 单段音频上限一致。
    private static let maxPCMBytes = 16_000 * 2 * 60 * 20
    /// 至少 0.1 秒音频才值得上传，否则直接提示没听到。
    private static let minPCMBytes = 1600 * 2

    public let events: AsyncStream<SpeechEvent>

    private let config: OpenAIVoiceConfig
    private let locale: Locale
    private let audioEngine: AVAudioEngine
    private let inputNode: AVAudioInputNode
    private let sourceFormat: AVAudioFormat
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let sink: SpeechEventSink
    private let tapStats: AudioTapStats

    private let queue = DispatchQueue(label: "com.saydo.openai.voice.session", qos: .userInitiated)

    // 以下状态只在 queue 上读写。
    private var pcm = Data()
    private var truncated = false
    private var urlSession: URLSession?
    private var httpTask: URLSessionDataTask?
    private var inputEnded = false
    private var requestSent = false
    private var cancelled = false
    private var closed = false
    private var tapInstalled = true

    init(
        config: OpenAIVoiceConfig,
        locale: Locale,
        audioEngine: AVAudioEngine,
        inputNode: AVAudioInputNode,
        sourceFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter,
        sink: SpeechEventSink,
        tapStats: AudioTapStats
    ) {
        self.config = config
        self.locale = locale
        self.audioEngine = audioEngine
        self.inputNode = inputNode
        self.sourceFormat = sourceFormat
        self.targetFormat = targetFormat
        self.converter = converter
        self.sink = sink
        self.tapStats = tapStats
        self.events = sink.stream
    }

    /// 音频线程回调：复制一份音频进内存，交给串行队列做重采样并缓存。
    func append(_ buffer: AVAudioPCMBuffer) {
        guard let copy = Self.copyBuffer(buffer) else { return }
        queue.async { [self] in
            guard !cancelled, !closed, !inputEnded else { return }
            convertAndBuffer(copy)
        }
    }

    private func convertAndBuffer(_ input: AVAudioPCMBuffer) {
        var errorMessage: String?
        guard let output = PCM16Resampler.convert(
            input,
            using: converter,
            sourceSampleRate: sourceFormat.sampleRate,
            targetSampleRate: targetFormat.sampleRate,
            targetFormat: targetFormat,
            errorMessage: &errorMessage
        ) else {
            OpenAIVoiceEngine.log("resample failed: \(errorMessage ?? "unknown")")
            return
        }
        let frames = Int(output.frameLength)
        guard frames > 0, let channel = output.int16ChannelData?[0] else { return }
        let bytes = frames * MemoryLayout<Int16>.size
        if pcm.count + bytes <= Self.maxPCMBytes {
            pcm.append(Data(bytes: channel, count: bytes))
        } else if !truncated {
            truncated = true
            OpenAIVoiceEngine.log("pcm truncated at max bytes=\(pcm.count)")
        }
    }

    /// 停止采集并把整段音频发给 OpenAI，等待模型返回指令文本。
    public func finish() {
        queue.async { [self] in
            guard !cancelled, !closed, !inputEnded else { return }
            inputEnded = true
            tapStats.flush(reason: "finish")
            stopEngineIfNeeded()

            let bytes = pcm.count
            let seconds = Double(bytes) / (16_000 * 2)
            guard bytes >= Self.minPCMBytes else {
                OpenAIVoiceEngine.log("finish too short bytes=\(bytes)")
                fail(.noSpeechDetected)
                return
            }
            guard let request = OpenAIVoiceRequest.urlRequest(
                config: config,
                pcm: pcm,
                sampleRate: 16_000,
                locale: locale,
                timeout: 20
            ) else {
                fail(.openAINotConfigured)
                return
            }
            // 已编码进请求体，清空内存中的原始 PCM。
            pcm = .init()
            requestSent = true
            OpenAIVoiceEngine.log("sending audio bytes=\(bytes) seconds=\(String(format: "%.1f", seconds)) model=\(config.model)")
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 20
            configuration.timeoutIntervalForResource = 25
            let session = URLSession(configuration: configuration)
            urlSession = session
            let task = session.dataTask(with: request) { [weak self] data, response, error in
                guard let self else { return }
                let status = (response as? HTTPURLResponse)?.statusCode
                let description = error?.localizedDescription
                self.queue.async {
                    self.handleResponse(data: data, status: status, errorDescription: description)
                }
            }
            httpTask = task
            task.resume()
        }
    }

    private func handleResponse(data: Data?, status: Int?, errorDescription: String?) {
        guard !cancelled, !closed else { return }
        if let errorDescription {
            OpenAIVoiceEngine.log("request error: \(errorDescription)")
            fail(.openAINetworkFailed(errorDescription))
            return
        }
        let code = status ?? 0
        guard code == 200 else {
            let detail = OpenAIVoiceRequest.errorMessage(from: data) ?? "HTTP \(code)"
            OpenAIVoiceEngine.log("request failed status=\(code) detail=\(detail)")
            fail(OpenAIVoiceRequest.mapError(status: code, data: data, fallback: "HTTP \(code)"))
            return
        }
        guard let raw = data.flatMap({ OpenAIVoiceRequest.outputText(from: $0) }) else {
            OpenAIVoiceEngine.log("response has no text")
            fail(.recognitionFailed("OpenAI 没有返回指令文本"))
            return
        }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            OpenAIVoiceEngine.log("response text empty")
            fail(.noSpeechDetected)
            return
        }
        OpenAIVoiceEngine.log("response ok chars=\(text.count)")
        closed = true
        sink.finish(text: text)
        closeConnection()
    }

    /// 立即取消采集与请求，丢弃未完成结果。
    public func cancel() {
        queue.async { [self] in
            guard !cancelled else { return }
            cancelled = true
            tapStats.flush(reason: "cancel")
            pcm = .init()
            httpTask?.cancel()
            httpTask = nil
            closeConnection()
            stopEngineIfNeeded()
            sink.close()
        }
    }

    /// 音频引擎启动失败时的同步清理（在后台构建队列上调用）。
    func abort() {
        queue.sync {
            guard !cancelled else { return }
            cancelled = true
            pcm = .init()
            httpTask?.cancel()
            httpTask = nil
            closeConnection()
            guard tapInstalled else { return }
            tapInstalled = false
            inputNode.removeTap(onBus: 0)
            if audioEngine.isRunning { audioEngine.stop() }
            sink.close()
        }
    }

    /// 必须在 queue 上调用。
    private func fail(_ error: VoiceEngineError) {
        guard !closed else { return }
        closed = true
        sink.fail(error)
        closeConnection()
        stopEngineIfNeeded()
    }

    /// 必须在 queue 上调用。
    private func closeConnection() {
        let session = urlSession
        urlSession = nil
        session?.invalidateAndCancel()
    }

    /// 必须在 queue 上调用；音频引擎的停止放到后台队列，避免阻塞调用方。
    private func stopEngineIfNeeded() {
        guard tapInstalled else { return }
        tapInstalled = false
        let audioEngine = self.audioEngine
        let inputNode = self.inputNode
        DispatchQueue.global(qos: .userInitiated).async {
            inputNode.removeTap(onBus: 0)
            if audioEngine.isRunning { audioEngine.stop() }
        }
    }

    private nonisolated static func copyBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = Int(buffer.frameLength)
        guard frames > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return nil
        }
        copy.frameLength = buffer.frameLength
        let channels = Int(buffer.format.channelCount)
        if let src = buffer.floatChannelData, let dst = copy.floatChannelData {
            for channel in 0..<channels {
                memcpy(dst[channel], src[channel], frames * MemoryLayout<Float>.size)
            }
            return copy
        }
        if let src = buffer.int16ChannelData, let dst = copy.int16ChannelData {
            for channel in 0..<channels {
                memcpy(dst[channel], src[channel], frames * MemoryLayout<Int16>.size)
            }
            return copy
        }
        if let src = buffer.int32ChannelData, let dst = copy.int32ChannelData {
            for channel in 0..<channels {
                memcpy(dst[channel], src[channel], frames * MemoryLayout<Int32>.size)
            }
            return copy
        }
        return nil
    }
}
