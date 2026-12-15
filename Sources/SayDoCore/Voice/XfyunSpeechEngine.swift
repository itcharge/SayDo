@preconcurrency import AVFoundation
import Foundation

/// 科大讯飞语音听写（流式版）引擎。
///
/// 流程：AVAudioEngine 采集麦克风 → AVAudioConverter 重采样为 16kHz / 16bit / 单声道 PCM →
/// 按 40ms（1280 字节）分帧，经鉴权后的 WebSocket（`wss://iat-api.xfyun.cn/v2/iat`）实时上传 →
/// 解析服务端返回的 `ws/cw/w` 与 `pgs/rg/sn/ls` 动态修正结果，输出 partial / final。
///
/// 录音只存在于内存中、不写盘；使用讯飞时不依赖系统“语音识别”权限与“听写”开关，只需要麦克风权限。
@MainActor
public final class XfyunSpeechEngine: SpeechEngine {
    private static let setupQueue = DispatchQueue(
        label: "com.saydo.xfyun.setup",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let config: XfyunConfig
    private let host: String
    private let path: String

    public init(
        config: XfyunConfig,
        host: String = XfyunAuth.defaultHost,
        path: String = XfyunAuth.defaultPath
    ) {
        self.config = config
        self.host = host
        self.path = path
    }

    public func start(locale: Locale) async throws -> any SpeechSession {
        let config = self.config.trimmed
        guard config.isComplete else {
            throw VoiceEngineError.xfyunNotConfigured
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

        let host = self.host
        let path = self.path
        let queue = Self.setupQueue
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<any SpeechSession, Error>) in
            queue.async {
                do {
                    let session = try Self.buildSession(config: config, locale: locale, host: host, path: path)
                    Self.log("engine ready host=\(host) language=\(XfyunRequestOptions.forLocale(locale).language)")
                    continuation.resume(returning: session)
                } catch {
                    Self.log("engine build failed: \(error.localizedDescription)")
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func buildSession(
        config: XfyunConfig,
        locale: Locale,
        host: String,
        path: String
    ) throws -> XfyunSpeechSession {
        log("build begin locale=\(locale.identifier) host=\(host)")
        guard let url = XfyunAuth.signedURL(config: config, host: host, path: path, date: Date()) else {
            throw VoiceEngineError.xfyunNotConfigured
        }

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
            throw VoiceEngineError.audioStartFailed("无法创建讯飞识别所需的音频格式")
        }
        guard let converter = AVAudioConverter(from: format, to: targetFormat) else {
            throw VoiceEngineError.audioStartFailed("无法初始化音频重采样器")
        }
        // 实时采集场景不做预填充，降低首帧延迟。
        converter.primeMethod = .none

        let sink = SpeechEventSink()
        let stats = AudioTapStats()
        let session = XfyunSpeechSession(
            config: config,
            options: .forLocale(locale),
            host: host,
            path: path,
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

        session.begin()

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
        DiagnosticLog.info("xfyun", message)
    }
}

/// 讯飞听写会话：串行队列保护音频转换、WebSocket 发送与结果拼装；生命周期方法可在任意线程调用。
///
/// 支持「说完一句就立刻收句」：`finalizePhrase()` 会给当前 WebSocket 发送结束帧，
/// 让讯飞对已上传的音频给出带标点的最终结果（以 `.phraseFinal` 事件返回），
/// 同时在同一路麦克风采集上立即建立新的识别连接继续听后面的内容。
/// 分句边界由「麦克风停顿 + 讯飞最终结果」决定，既不用等松手，也不会因为 partial 滞后把一句话切成半截。
public final class XfyunSpeechSession: SpeechSession, @unchecked Sendable {
    public let events: AsyncStream<SpeechEvent>
    public var supportsPhraseFinalization: Bool { true }

    private let config: XfyunConfig
    private let options: XfyunRequestOptions
    private let host: String
    private let path: String
    private let audioEngine: AVAudioEngine
    private let inputNode: AVAudioInputNode
    private let sourceFormat: AVAudioFormat
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let sink: SpeechEventSink
    private let tapStats: AudioTapStats

    private let queue = DispatchQueue(label: "com.saydo.xfyun.session", qos: .userInitiated)

    /// 一条讯飞 WebSocket 连接（一场识别会话）。轮换分句时旧连接收尾、新连接继续接收音频。
    /// 只在 `queue` 上读写。
    private final class Connection: @unchecked Sendable {
        let urlSession: URLSession
        let webSocket: URLSessionWebSocketTask
        var receiveTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?
        var chunker = XfyunAudioChunker()
        var assembler = XfyunResultAssembler()
        var sentFirstFrame = false
        var sentAudioFrames = 0
        var lastEmittedText = ""
        /// 已发送结束帧，正在等待这一句的最终结果。
        var closing = false
        /// 结束帧是否已经发出（避免在收尾流程里重复发送）。
        var sentLastFrame = false
        /// 这条连接的结果要作为整次采集的 `.final` 发给上层（松手收尾）。
        var isFinalConnection = false
        /// 收到最终结果后的文本；nil 表示还在等。
        var finalText: String?

        init(urlSession: URLSession, webSocket: URLSessionWebSocketTask) {
            self.urlSession = urlSession
            self.webSocket = webSocket
        }
    }

    // 以下状态只在 queue 上读写。
    private var connections: [Connection] = []
    private var inputEnded = false
    private var cancelled = false
    private var closed = false
    private var tapInstalled = true
    private var emittedPhraseFinals = 0
    /// 是否已经向扬声器送出过非空的识别结果（用于判断松手时是否真的有内容，而不是误报「没听到语音」）。
    private var emittedSpeech = false

    init(
        config: XfyunConfig,
        options: XfyunRequestOptions,
        host: String,
        path: String,
        audioEngine: AVAudioEngine,
        inputNode: AVAudioInputNode,
        sourceFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter,
        sink: SpeechEventSink,
        tapStats: AudioTapStats
    ) {
        self.config = config
        self.options = options
        self.host = host
        self.path = path
        self.audioEngine = audioEngine
        self.inputNode = inputNode
        self.sourceFormat = sourceFormat
        self.targetFormat = targetFormat
        self.converter = converter
        self.sink = sink
        self.tapStats = tapStats
        self.events = sink.stream
    }

    private var activeConnection: Connection? { connections.last }

    /// 建立 WebSocket 连接并开始接收识别结果。
    func begin() {
        queue.async { [self] in
            guard !cancelled, !closed else { return }
            guard connections.isEmpty else { return }
            _ = startConnection()
        }
    }

    @discardableResult
    private func startConnection() -> Connection? {
        guard !cancelled, !closed,
              let url = XfyunAuth.signedURL(config: config, host: host, path: path, date: Date()) else {
            return nil
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        let ws = session.webSocketTask(with: url)
        ws.maximumMessageSize = 1_000_000
        ws.resume()
        let connection = Connection(urlSession: session, webSocket: ws)
        connections.append(connection)
        startReceiveLoop(connection)
        XfyunSpeechEngine.log("websocket connecting host=\(url.host ?? "-") connections=\(connections.count)")
        return connection
    }

    private func startReceiveLoop(_ connection: Connection) {
        let ws = connection.webSocket
        connection.receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await ws.receive()
                    let text: String?
                    switch message {
                    case .string(let value):
                        text = value
                    case .data(let data):
                        text = String(data: data, encoding: .utf8)
                    @unknown default:
                        text = nil
                    }
                    guard let self, let text else { continue }
                    self.queue.async { self.handle(messageText: text, from: connection) }
                } catch {
                    guard let self else { return }
                    let description = error.localizedDescription
                    let status = (ws.response as? HTTPURLResponse)?.statusCode
                    self.queue.async {
                        self.handleReceiveError(description, status: status, from: connection)
                    }
                    return
                }
            }
        }
    }

    /// 音频线程回调：复制一份音频进内存，交给串行队列做重采样与分帧发送。
    func append(_ buffer: AVAudioPCMBuffer) {
        guard let copy = Self.copyBuffer(buffer) else { return }
        queue.async { [self] in
            guard !cancelled, !closed, !inputEnded else { return }
            convertAndSend(copy)
        }
    }

    private func convertAndSend(_ input: AVAudioPCMBuffer) {
        var errorMessage: String?
        guard let output = PCM16Resampler.convert(
            input,
            using: converter,
            sourceSampleRate: sourceFormat.sampleRate,
            targetSampleRate: targetFormat.sampleRate,
            targetFormat: targetFormat,
            errorMessage: &errorMessage
        ) else {
            XfyunSpeechEngine.log("resample failed: \(errorMessage ?? "unknown")")
            return
        }
        let frames = Int(output.frameLength)
        guard frames > 0, let channel = output.int16ChannelData?[0] else { return }
        let data = Data(bytes: channel, count: frames * MemoryLayout<Int16>.size)
        guard let connection = activeConnection, !connection.closing else { return }
        for chunk in connection.chunker.feed(data) {
            sendAudioChunk(chunk, on: connection)
        }
    }

    private func sendAudioChunk(_ pcm: Data, on connection: Connection) {
        guard !cancelled, !closed, !connection.closing else { return }
        let base64 = pcm.base64EncodedString()
        let payload: String
        if !connection.sentFirstFrame {
            guard let first = XfyunFrame.first(appID: config.appID, options: options, audioBase64: base64) else {
                return
            }
            payload = first
            connection.sentFirstFrame = true
        } else {
            payload = XfyunFrame.continuation(audioBase64: base64)
        }
        connection.sentAudioFrames += 1
        send(text: payload, on: connection)
    }

    private func send(text: String, on connection: Connection) {
        let ws = connection.webSocket
        ws.send(.string(text)) { [weak self] error in
            guard let error, let self else { return }
            let description = error.localizedDescription
            let status = (ws.response as? HTTPURLResponse)?.statusCode
            self.queue.async {
                self.handleSendError(description, status: status, from: connection)
            }
        }
    }

    private func handle(messageText: String, from connection: Connection) {
        guard !cancelled, !closed else { return }
        guard connections.contains(where: { $0 === connection }) else { return }
        guard let data = messageText.data(using: .utf8) else { return }
        let response: XfyunResponse
        do {
            response = try JSONDecoder().decode(XfyunResponse.self, from: data)
        } catch {
            XfyunSpeechEngine.log("decode response failed: \(error.localizedDescription)")
            return
        }

        if response.code != 0 {
            let reason = XfyunErrorMapper.reason(code: response.code, message: response.message)
            XfyunSpeechEngine.log("service error code=\(response.code) message=\(response.message ?? "-")")
            failConnection(
                .xfyunServiceFailed(code: response.code, reason: reason),
                connection: connection,
                log: "service error"
            )
            return
        }

        let update = connection.assembler.apply(response)
        if update.isFinal {
            let text = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let kind = connection.isFinalConnection ? "final" : "phrase final"
            XfyunSpeechEngine.log("recognition \(kind) chars=\(text.count) frames=\(connection.sentAudioFrames)")
            // 服务端在长时间静音后会按 business.eos 主动收句：这时代码里并没有请求过轮换，
            // 需要把它当作普通分句收尾，并在 drain 末尾补开新连接，否则后续的话会因为没有连接被丢掉。
            let serverEndedActive = !connection.closing
                && !connection.isFinalConnection
                && activeConnection === connection
                && !inputEnded
            if serverEndedActive {
                XfyunSpeechEngine.log("server ended active phrase frames=\(connection.sentAudioFrames)")
                connection.closing = true
            }
            connection.finalText = text
            connection.timeoutTask?.cancel()
            connection.timeoutTask = nil
            drainFinalizedConnections()
        } else if !update.text.isEmpty, update.text != connection.lastEmittedText {
            // 只转发「当前活跃、且前面没有尚未收尾的旧连接」的实时 partial。
            guard !connection.closing, connections.first === connection else { return }
            connection.lastEmittedText = update.text
            sink.emit(.partial(update.text))
        }
    }

    private func handleReceiveError(_ description: String, status: Int?, from connection: Connection) {
        guard !cancelled, !closed else { return }
        guard connections.contains(where: { $0 === connection }) else { return }
        XfyunSpeechEngine.log("receive error: \(description) http=\(status.map(String.init) ?? "-")")
        failConnection(description: description, status: status, connection: connection)
    }

    private func handleSendError(_ description: String, status: Int?, from connection: Connection) {
        guard !cancelled, !closed else { return }
        guard connections.contains(where: { $0 === connection }) else { return }
        XfyunSpeechEngine.log("send error: \(description) http=\(status.map(String.init) ?? "-")")
        failConnection(description: description, status: status, connection: connection)
    }

    /// 握手被拒（HTTP 401/403 等）时给出鉴权相关提示；其余按网络异常处理。
    private func failConnection(description: String, status: Int?, connection: Connection) {
        if let status, status != 101 {
            switch status {
            case 401:
                failConnection(
                    .xfyunAuthFailed("HTTP 401，签名或密钥不正确"),
                    connection: connection,
                    log: description
                )
            case 403:
                failConnection(
                    .xfyunAuthFailed("HTTP 403，请检查电脑时间是否准确或控制台是否设置了 IP 白名单"),
                    connection: connection,
                    log: description
                )
            default:
                failConnection(
                    .xfyunNetworkFailed("服务端返回 HTTP \(status)"),
                    connection: connection,
                    log: description
                )
            }
            return
        }
        failConnection(.xfyunNetworkFailed(description), connection: connection, log: description)
    }

    private func failConnection(_ error: VoiceEngineError, connection: Connection, log: String) {
        // 已经轮换出去的旧分句连接出错：只丢弃这一句，不影响正在聆听后面的新连接。
        if connection.closing, !connection.isFinalConnection, connections.first !== connection {
            XfyunSpeechEngine.log("phrase connection failed: \(log)")
            connection.finalText = ""
            connection.timeoutTask?.cancel()
            connection.timeoutTask = nil
            drainFinalizedConnections()
            return
        }
        fail(error)
    }

    /// 请求对当前这一句收句：发送结束帧让讯飞返回最终结果，同时建立新连接继续聆听。
    public func finalizePhrase() {
        queue.async { [self] in
            rotatePhrase()
        }
    }

    private func rotatePhrase() {
        guard !cancelled, !closed, !inputEnded else { return }
        guard let current = activeConnection, !current.closing else { return }
        // 当前连接还没有任何音频（用户尚未开口或上一句刚结束）：不轮换，继续使用同一条连接。
        guard current.sentFirstFrame else { return }
        if let remainder = current.chunker.flush() {
            sendAudioChunk(remainder, on: current)
        }
        current.closing = true
        sendLastIfNeeded(on: current)
        schedulePhraseTimeout(current)
        XfyunSpeechEngine.log("phrase flush sent frames=\(current.sentAudioFrames)")
        _ = startConnection()
    }

    /// 停止采集、发送最后一帧并等待最终识别结果。
    public func finish() {
        queue.async { [self] in
            guard !cancelled, !closed, !inputEnded else { return }
            inputEnded = true
            tapStats.flush(reason: "finish")
            guard let current = activeConnection else {
                finishWithoutActiveConnection()
                return
            }
            if current.closing {
                // 已经请求过收句但新连接未建立：把当前这条收尾连接当作整次采集的最终结果。
                markAsFinal(current)
                XfyunSpeechEngine.log("finish on closing phrase")
                return
            }
            if !current.sentFirstFrame {
                // 这一句没有任何音频（用户说完上一句停顿后直接松手）：移除空连接，由上一句的连接收尾。
                connections.removeLast()
                teardown(current)
                if let previous = activeConnection {
                    markAsFinal(previous)
                    XfyunSpeechEngine.log("finish on previous phrase")
                    return
                }
                finishWithoutActiveConnection()
                return
            }
            if let remainder = current.chunker.flush() {
                sendAudioChunk(remainder, on: current)
            }
            current.closing = true
            markAsFinal(current)
            XfyunSpeechEngine.log("finish sent frames=\(current.sentAudioFrames)")
        }
    }

    /// 松手时已经没有活跃连接（例如长静音被服务端收句后清掉了所有连接）。
    /// 之前已经送出过识别结果就正常收尾，只有从头到尾都没听到内容才报错。
    /// 必须在 queue 上调用。
    private func finishWithoutActiveConnection() {
        if emittedSpeech || emittedPhraseFinals > 0 {
            closed = true
            stopEngineIfNeeded()
            XfyunSpeechEngine.log("finish after finalized phrases")
            sink.finish(text: "")
            closeAllConnections()
            return
        }
        XfyunSpeechEngine.log("finish without audio")
        fail(.noSpeechDetected)
    }

    private func markAsFinal(_ connection: Connection) {
        connection.isFinalConnection = true
        connection.closing = true
        connection.timeoutTask?.cancel()
        connection.timeoutTask = nil
        if connection.finalText == nil {
            sendLastIfNeeded(on: connection)
            scheduleFinalTimeout(connection)
        }
        stopEngineIfNeeded()
        if connection.finalText != nil {
            drainFinalizedConnections()
        }
    }

    /// 结束帧只发一次：收句轮换时已经发过的连接，在松手收尾时不再重复发送。
    /// 必须在 queue 上调用。
    private func sendLastIfNeeded(on connection: Connection) {
        guard !connection.sentLastFrame else { return }
        connection.sentLastFrame = true
        send(text: XfyunFrame.last, on: connection)
    }

    /// 保证总有一条可以继续上传音频的连接：没有活跃连接（或它已收尾）时新开一条。
    /// 必须在 queue 上调用。
    private func ensureActiveConnection() {
        guard !cancelled, !closed, !inputEnded else { return }
        if let active = activeConnection, !active.closing, active.finalText == nil {
            return
        }
        _ = startConnection()
    }

    /// 按连接先后顺序把已经拿到最终结果的句子发出去；最后一条连接的结果作为 `.final`。
    private func drainFinalizedConnections() {
        while let first = connections.first, first.finalText != nil {
            connections.removeFirst()
            teardown(first)
            let text = first.finalText ?? ""
            if first.isFinalConnection {
                closed = true
                stopEngineIfNeeded()
                if text.isEmpty && !emittedSpeech {
                    sink.fail(.noSpeechDetected)
                } else {
                    sink.finish(text: text)
                }
                closeAllConnections()
                return
            }
            if !text.isEmpty {
                emittedSpeech = true
            }
            emittedPhraseFinals += 1
            sink.emit(.phraseFinal(text))
        }
        ensureActiveConnection()
    }

    /// 立即取消采集与识别，丢弃未完成结果。
    public func cancel() {
        queue.async { [self] in
            guard !cancelled else { return }
            cancelled = true
            tapStats.flush(reason: "cancel")
            closeAllConnections()
            stopEngineIfNeeded()
            sink.close()
        }
    }

    /// 音频引擎启动失败时的同步清理（在后台构建队列上调用）。
    func abort() {
        queue.sync {
            guard !cancelled else { return }
            cancelled = true
            closeAllConnections()
            guard tapInstalled else { return }
            tapInstalled = false
            inputNode.removeTap(onBus: 0)
            if audioEngine.isRunning { audioEngine.stop() }
            sink.close()
        }
    }

    private func schedulePhraseTimeout(_ connection: Connection) {
        connection.timeoutTask?.cancel()
        connection.timeoutTask = Task { [weak self, weak connection] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let self, let connection else { return }
            self.queue.async {
                guard !self.cancelled, !self.closed else { return }
                guard self.connections.contains(where: { $0 === connection }),
                      connection.finalText == nil else { return }
                XfyunSpeechEngine.log("phrase final timeout frames=\(connection.sentAudioFrames)")
                connection.finalText = ""
                self.drainFinalizedConnections()
            }
        }
    }

    private func scheduleFinalTimeout(_ connection: Connection) {
        connection.timeoutTask?.cancel()
        connection.timeoutTask = Task { [weak self, weak connection] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self, let connection else { return }
            self.queue.async {
                guard !self.cancelled, !self.closed else { return }
                guard self.connections.contains(where: { $0 === connection }),
                      connection.finalText == nil else { return }
                XfyunSpeechEngine.log("final timeout frames=\(connection.sentAudioFrames)")
                self.fail(.recognitionFailed("讯飞语音识别超时，请重试。"))
            }
        }
    }

    /// 必须在 queue 上调用。
    private func fail(_ error: VoiceEngineError) {
        guard !closed else { return }
        closed = true
        sink.fail(error)
        closeAllConnections()
        stopEngineIfNeeded()
    }

    /// 必须在 queue 上调用。
    private func teardown(_ connection: Connection) {
        connection.receiveTask?.cancel()
        connection.receiveTask = nil
        connection.timeoutTask?.cancel()
        connection.timeoutTask = nil
        connection.webSocket.cancel(with: .normalClosure, reason: nil)
        connection.urlSession.invalidateAndCancel()
    }

    /// 必须在 queue 上调用。
    private func closeAllConnections() {
        let all = connections
        connections.removeAll()
        for connection in all {
            teardown(connection)
        }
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
