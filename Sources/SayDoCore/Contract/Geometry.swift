import CoreGraphics
import Foundation

public enum GeometryError: Error, Equatable, LocalizedError, Sendable {
    case invalidDisplay(String)
    case normalizedOutOfRange(axis: String, value: Double)

    public var errorDescription: String? {
        switch self {
        case .invalidDisplay(let reason):
            return "显示器几何无效：\(reason)"
        case .normalizedOutOfRange(let axis, let value):
            return "\(axis) 超出 0..1000 范围：\(value)"
        }
    }
}

/// 单显示器的坐标几何：所有模型坐标到全局 CGEvent 坐标的换算只经过这里。
public struct DisplayGeometry: Codable, Sendable, Equatable {
    public let displayID: UInt32
    /// 显示器左上角在全局显示坐标中的位置（points，左上原点）。
    public let originX: Double
    public let originY: Double
    /// 显示器尺寸（points，左上原点）。
    public let width: Double
    public let height: Double
    /// 本次采集并发送给模型的像素尺寸。
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(
        displayID: UInt32,
        originX: Double,
        originY: Double,
        width: Double,
        height: Double,
        pixelWidth: Int,
        pixelHeight: Int
    ) throws {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else {
            throw GeometryError.invalidDisplay("宽高必须为正数")
        }
        guard originX.isFinite, originY.isFinite else {
            throw GeometryError.invalidDisplay("原点必须是有限数值")
        }
        guard pixelWidth > 0, pixelHeight > 0 else {
            throw GeometryError.invalidDisplay("像素尺寸必须为正数")
        }
        self.displayID = displayID
        self.originX = originX
        self.originY = originY
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    public var globalOrigin: CGPoint {
        CGPoint(x: originX, y: originY)
    }

    public var pointSize: CGSize {
        CGSize(width: width, height: height)
    }

    public var pixelSize: CGSize {
        CGSize(width: pixelWidth, height: pixelHeight)
    }

    /// 把模型输出的 0..1000 归一化坐标换算成全局 points 坐标。
    public func globalPoint(normalizedX: Double, normalizedY: Double) throws -> CGPoint {
        guard normalizedX.isFinite, (0.0...1000.0).contains(normalizedX) else {
            throw GeometryError.normalizedOutOfRange(axis: "x", value: normalizedX)
        }
        guard normalizedY.isFinite, (0.0...1000.0).contains(normalizedY) else {
            throw GeometryError.normalizedOutOfRange(axis: "y", value: normalizedY)
        }
        return CGPoint(
            x: originX + (normalizedX / 1000.0) * width,
            y: originY + (normalizedY / 1000.0) * height
        )
    }

    /// 全局 points 坐标反向映射到 0..1000，用于日志或上层标注（不保证落在屏幕内）。
    public func normalizedPoint(globalPoint: CGPoint) -> (x: Double, y: Double) {
        let nx = ((Double(globalPoint.x) - originX) / width) * 1000.0
        let ny = ((Double(globalPoint.y) - originY) / height) * 1000.0
        return (nx, ny)
    }
}
