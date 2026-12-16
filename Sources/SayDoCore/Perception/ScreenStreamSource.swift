import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// 跨隔离域传递的像素缓冲（持有 CF 引用，保证在编码任务执行前不被回收）。
struct PixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

/// 持续屏幕流采屏：常驻 `SCStream`（帧率上限 ≤6fps）+ 变化门控 + 最新帧邮箱。
///
/// 替代每步重建 `SCShareableContent` 再调用 `SCScreenshotManager` 的轮询截图：
/// 首帧与动作后的画面沉降直接复用流里送来的新帧，不再为每一帧重新协商采集会话。
/// 隐私遮罩与 JPEG 编码复用 `ScreenFrameSource` 的同一套逻辑。
public actor ScreenStreamSource: FrameProviding {
    private let maxSide: Int
    private let jpegQuality: Double
    private let maxFramesPerSecond: Int
    private var privateMode: Bool

    private let outputQueue = DispatchQueue(label: "com.saydo.screenstream.output", qos: .userInitiated)
    private var stream: SCStream?
    private var delegate: StreamFrameDelegate?
    private var currentDisplay: (id: UInt32, frame: CGRect)?
    private var targetPixelSize: (width: Int, height: Int)?
    private var sequence: UInt64 = 0
    private var ring = FrameRing(capacity: 8)
    /// 最新一帧（只保留变化过的帧）。
    private var latest: FrameSnapshot?
    /// 隐私模式切换代数：编码期间切换模式时，旧的编码结果必须丢弃，避免未遮罩画面进入邮箱。
    private var privacyEpoch: UInt64 = 0
    private var lastCommittedPresentationSeconds: Double = -.infinity
    private var lastActivityAt = Date()
    private var idleTask: Task<Void, Never>?

    /// 连续空闲这么久没有任何采屏请求就自动停止 SCStream，避免任务结束后常驻占用屏幕采集。
    public static let idleStopInterval: TimeInterval = 20

    public init(
        maxSide: Int = 1440,
        jpegQuality: Double = 0.72,
        privateMode: Bool = false,
        maxFramesPerSecond: Int = 6
    ) {
        self.maxSide = max(256, min(4096, maxSide))
        self.jpegQuality = max(0.3, min(0.95, jpegQuality))
        self.privateMode = privateMode
        self.maxFramesPerSecond = max(1, min(15, maxFramesPerSecond))
    }

    /// 运行时切换隐私模式：清空已缓存帧并重新放行下一帧，确保不会有未遮罩画面残留。
    public func setPrivateMode(_ enabled: Bool) {
        guard enabled != privateMode else { return }
        privateMode = enabled
        privacyEpoch &+= 1
        latest = nil
        lastCommittedPresentationSeconds = -.infinity
        delegate?.resetChangeGate()
    }

    // MARK: - FrameProviding

    public func capture() async throws -> FrameSnapshot {
        lastActivityAt = Date()
        try await ensureStreamStarted()
        if let latest { return latest }

        // 流已启动但首帧还没到：最多等 1.5 秒；仍没有就回退一次性截图，保证首步不被卡住。
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            if Task.isCancelled { throw CancellationError() }
            if let latest { return latest }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        if let latest { return latest }
        DiagnosticLog.warn("capture", "SCStream 首帧等待超时，回退一次性截图")
        let fallback = ScreenFrameSource(maxSide: maxSide, jpegQuality: jpegQuality, privateMode: privateMode)
        return try await fallback.capture()
    }

    /// 动作后等待画面相对 `baseline` 变化：只检查最新帧邮箱，不重建采集会话、不额外截图。
    public func waitForChange(from baseline: FrameSnapshot, timeoutMs: Int, pollMs: Int) async -> FrameChangeOutcome {
        guard timeoutMs > 0 else { return .unsupported }
        lastActivityAt = Date()
        let baselineDigest = FrameFingerprint.digest(of: baseline.imageData)
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        let intervalMs = max(10, min(pollMs, 40))
        while Date() < deadline {
            if Task.isCancelled { return .unchanged }
            if let latest, FrameFingerprint.digest(of: latest.imageData) != baselineDigest {
                return .changed(latest)
            }
            try? await Task.sleep(nanoseconds: UInt64(intervalMs) * 1_000_000)
        }
        if let latest, FrameFingerprint.digest(of: latest.imageData) != baselineDigest {
            return .changed(latest)
        }
        return .unchanged
    }

    public func recentFrames(limit: Int = 8) -> [FrameSnapshot] {
        ring.recentFrames(limit: limit)
    }

    // MARK: - Stream lifecycle

    /// 停止常驻流并清空缓存帧（任务结束或空闲超时时调用）。
    public func stop() async {
        idleTask?.cancel()
        idleTask = nil
        let running = stream
        stream = nil
        delegate = nil
        currentDisplay = nil
        targetPixelSize = nil
        latest = nil
        lastCommittedPresentationSeconds = -.infinity
        if let running {
            try? await running.stopCapture()
            DiagnosticLog.info("capture", "SCStream 已停止")
        }
    }

    private func ensureStreamStarted() async throws {
        guard stream == nil else { return }
        guard SystemPermissions.screenRecording().isGranted else {
            throw FrameCaptureError.screenRecordingPermissionRequired
        }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            let mapped = ScreenFrameSource.mapCaptureError(error)
            DiagnosticLog.error("capture", "stream SCShareableContent 失败：\(mapped.localizedDescription)")
            throw mapped
        }
        let preferredDisplayID = await DisplayResolver.preferredDisplayIDForCurrentContext()
        guard let display = content.displays.first(where: { $0.displayID == preferredDisplayID })
            ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? content.displays.first else {
            throw FrameCaptureError.noDisplay
        }
        let displayFrame = display.frame
        let pointWidth = Double(displayFrame.width)
        let pointHeight = Double(displayFrame.height)
        guard pointWidth > 0, pointHeight > 0 else { throw FrameCaptureError.noDisplay }
        let scale = min(1.0, Double(maxSide) / max(pointWidth, pointHeight))
        let targetWidth = max(1, Int((pointWidth * scale).rounded()))
        let targetHeight = max(1, Int((pointHeight * scale).rounded()))

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
        let filter = SCContentFilter(display: display, excludingWindows: ownWindows)

        let configuration = SCStreamConfiguration()
        configuration.width = targetWidth
        configuration.height = targetHeight
        configuration.showsCursor = false
        configuration.scalesToFit = false
        configuration.preservesAspectRatio = true
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.queueDepth = 3
        configuration.minimumFrameInterval = CMTime(
            value: 1,
            timescale: CMTimeScale(maxFramesPerSecond)
        )

        let frameDelegate = StreamFrameDelegate(owner: self, outputQueue: outputQueue)
        let newStream = SCStream(filter: filter, configuration: configuration, delegate: frameDelegate)
        do {
            try newStream.addStreamOutput(frameDelegate, type: .screen, sampleHandlerQueue: outputQueue)
            try await newStream.startCapture()
        } catch {
            let mapped = ScreenFrameSource.mapCaptureError(error)
            DiagnosticLog.error("capture", "SCStream 启动失败 display=\(display.displayID)：\(mapped.localizedDescription)")
            throw mapped
        }
        stream = newStream
        delegate = frameDelegate
        currentDisplay = (display.displayID, displayFrame)
        targetPixelSize = (targetWidth, targetHeight)
        lastCommittedPresentationSeconds = -.infinity
        lastActivityAt = Date()
        DiagnosticLog.info(
            "capture",
            "SCStream 已启动 display=\(display.displayID) target=\(targetWidth)x\(targetHeight) maxFps=\(maxFramesPerSecond)"
        )
        startIdleWatcher()
    }

    private func startIdleWatcher() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { return }
                guard let self else { return }
                if await self.shouldStopForIdle() {
                    await self.stop()
                    return
                }
            }
        }
    }

    private func shouldStopForIdle() -> Bool {
        stream != nil && Date().timeIntervalSince(lastActivityAt) >= Self.idleStopInterval
    }

    // MARK: - Frame ingestion

    /// 供 delegate 在采集队列上调用：把通过变化门控的新帧交给 actor 编码入邮箱。
    nonisolated func enqueue(_ box: PixelBufferBox, presentationTime: CMTime) {
        Task { [weak self] in
            await self?.ingest(box, presentationTime: presentationTime)
        }
    }

    /// 供 delegate 在流意外中断时调用。
    nonisolated func streamDidStop(errorDescription: String) {
        Task { [weak self] in
            await self?.handleStreamStopped(errorDescription: errorDescription)
        }
    }

    private func handleStreamStopped(errorDescription: String) {
        DiagnosticLog.warn("capture", "SCStream 中断：\(errorDescription)")
        stream = nil
        delegate = nil
        currentDisplay = nil
        targetPixelSize = nil
        latest = nil
        lastCommittedPresentationSeconds = -.infinity
    }

    private func ingest(_ box: PixelBufferBox, presentationTime: CMTime) async {
        guard let display = currentDisplay, let pixelSize = targetPixelSize else { return }
        let presentationSeconds = CMTimeGetSeconds(presentationTime)
        if presentationSeconds.isFinite, presentationSeconds <= lastCommittedPresentationSeconds {
            return
        }
        let capturedAt: Date
        if presentationSeconds.isFinite {
            let host = CMClockGetTime(CMClockGetHostTimeClock())
            let age = CMTimeGetSeconds(CMTimeSubtract(host, presentationTime))
            capturedAt = age.isFinite && age > 0 ? Date().addingTimeInterval(-age) : Date()
        } else {
            capturedAt = Date()
        }
        let privateMode = self.privateMode
        let encodeEpoch = privacyEpoch
        let jpegQuality = self.jpegQuality
        let displayFrame = display.frame
        let encoded: (data: Data, pixelWidth: Int, pixelHeight: Int)? = await Task.detached(priority: .userInitiated) {
            let ciImage = CIImage(cvPixelBuffer: box.buffer)
            guard let cgImage = Self.sharedContext.createCGImage(ciImage, from: ciImage.extent) else { return nil }
            var image = cgImage
            if privateMode {
                guard let redacted = ScreenFrameSource.privacyRedacted(cgImage, displayFrame: displayFrame)
                    ?? PrivacyMaskApplier.blackImage(width: cgImage.width, height: cgImage.height) else {
                    return nil
                }
                image = redacted
            }
            guard let data = try? ScreenFrameSource.encodeJPEG(image, quality: jpegQuality) else { return nil }
            return (data, image.width, image.height)
        }.value
        guard let encoded else { return }
        // 编码期间流可能被停止或隐私模式切换；失效后丢弃结果，避免过期或未遮罩画面进入邮箱。
        guard currentDisplay?.id == display.id, targetPixelSize?.width == pixelSize.width else { return }
        guard privacyEpoch == encodeEpoch else { return }
        if presentationSeconds.isFinite, presentationSeconds <= lastCommittedPresentationSeconds { return }
        if presentationSeconds.isFinite { lastCommittedPresentationSeconds = presentationSeconds }

        let geometry: DisplayGeometry
        do {
            geometry = try DisplayGeometry(
                displayID: display.id,
                originX: Double(displayFrame.origin.x),
                originY: Double(displayFrame.origin.y),
                width: Double(displayFrame.width),
                height: Double(displayFrame.height),
                pixelWidth: encoded.pixelWidth,
                pixelHeight: encoded.pixelHeight
            )
        } catch {
            return
        }
        sequence &+= 1
        let snapshot = FrameSnapshot(
            sequence: sequence,
            capturedAt: capturedAt,
            imageData: encoded.data,
            geometry: geometry
        )
        latest = snapshot
        ring.record(snapshot)
    }

    private static let sharedContext = CIContext(options: [.cacheIntermediates: false])
}

/// SCStream 输出代理：在采集队列上做状态过滤与变化门控（像素网格指纹），只有真正变化的完整帧才交给 actor 编码。
final class StreamFrameDelegate: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private weak var owner: ScreenStreamSource?
    private let outputQueue: DispatchQueue
    private let gateLock = NSLock()
    private var lastLumaSamples: [UInt8]?

    /// 变化门控的采样网格（宽 x 高），约 0.2ms 完成一次比对。
    private static let sampleColumns = 160
    private static let sampleRows = 90
    /// 单个采样点亮度差超过该值才计入变化，过滤采集噪声。
    private static let lumaDeltaThreshold = 6
    /// 至少这么多个采样点变化才算画面变化，过滤单像素抖动。
    private static let changedSampleCountThreshold = 2

    init(owner: ScreenStreamSource, outputQueue: DispatchQueue) {
        self.owner = owner
        self.outputQueue = outputQueue
        super.init()
    }

    func resetChangeGate() {
        gateLock.withLock {
            lastLumaSamples = nil
        }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, sampleBuffer.isValid else { return }
        // 只处理完整帧：SCK 在画面静止时会送 idle/blank 等状态帧，天然形成一层变化门控。
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete else {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if !shouldAccept(pixelBuffer) { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        owner?.enqueue(PixelBufferBox(buffer: pixelBuffer), presentationTime: pts)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        owner?.streamDidStop(errorDescription: error.localizedDescription)
    }

    /// 在低分辨率亮度网格上比较与上一帧的差异；返回 true 表示画面已变化，应交给 actor 编码。
    private func shouldAccept(_ buffer: CVPixelBuffer) -> Bool {
        let samples = Self.lumaSamples(of: buffer)
        guard let samples else { return true }
        return gateLock.withLock {
            defer { lastLumaSamples = samples }
            guard let previous = lastLumaSamples, previous.count == samples.count else { return true }
            var changed = 0
            for index in samples.indices {
                let diff = Int(samples[index]) - Int(previous[index])
                if diff > Self.lumaDeltaThreshold || diff < -Self.lumaDeltaThreshold {
                    changed += 1
                    if changed >= Self.changedSampleCountThreshold { return true }
                }
            }
            return false
        }
    }

    private static func lumaSamples(of buffer: CVPixelBuffer) -> [UInt8]? {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0, bytesPerRow > 0 else { return nil }
        let pixelFormat = CVPixelBufferGetPixelFormatType(buffer)
        guard pixelFormat == kCVPixelFormatType_32BGRA || pixelFormat == kCVPixelFormatType_32RGBA else {
            return nil
        }
        let columns = min(sampleColumns, width)
        let rows = min(sampleRows, height)
        guard columns > 0, rows > 0 else { return nil }
        let pointer = base.assumingMemoryBound(to: UInt8.self)
        // BGRA / RGBA 的前三个通道都是颜色通道，字节顺序不影响近似亮度比较。
        let bytesPerPixel = 4
        var samples: [UInt8] = []
        samples.reserveCapacity(columns * rows)
        for row in 0..<rows {
            let y = min(height - 1, row * height / rows)
            let rowStart = y * bytesPerRow
            for column in 0..<columns {
                let x = min(width - 1, column * width / columns)
                let offset = rowStart + x * bytesPerPixel
                if offset + 2 >= bytesPerRow * height { continue }
                let b = Int(pointer[offset])
                let g = Int(pointer[offset + 1])
                let r = Int(pointer[offset + 2])
                // 近似亮度：0.3R + 0.6G + 0.1B
                let luma = (3 * r + 6 * g + b) / 10
                samples.append(UInt8(clamping: luma))
            }
        }
        return samples
    }
}
