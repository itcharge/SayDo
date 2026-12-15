import Foundation

/// 一帧不可变屏幕快照；JPEG 数据只存在内存中，不默认落盘。
public struct FrameSnapshot: Sendable, Equatable {
    public let sequence: UInt64
    public let capturedAt: Date
    public let imageData: Data
    public let geometry: DisplayGeometry

    public init(sequence: UInt64, capturedAt: Date = Date(), imageData: Data, geometry: DisplayGeometry) {
        self.sequence = sequence
        self.capturedAt = capturedAt
        self.imageData = imageData
        self.geometry = geometry
    }

    public var pixelWidth: Int { geometry.pixelWidth }
    public var pixelHeight: Int { geometry.pixelHeight }
    public var jpegBase64: String { imageData.base64EncodedString() }
    public var byteCount: Int { imageData.count }
}
