import CoreGraphics
import Foundation
import ImageIO

/// 画面变化强度分析：把两帧缩小成粗粒度灰度网格，统计发生明显变化的格子比例。
///
/// 用于区分“界面真的发生了变化”与“只有焦点环、悬停高亮、光标闪烁等细微变化”：
/// 单纯的 JPEG 字节摘要只要有一个像素不同就会变化，容易把点击后只有焦点样式的变化当成进展。
/// 解码失败（例如测试里的占位字节）返回 nil，由调用方回退到摘要比较。
public enum FrameChangeAnalyzer {
    public struct Difference: Sendable, Equatable {
        /// 亮度变化超过阈值的格子数。
        public let changedCells: Int
        public let totalCells: Int
        /// 单个格子的最大亮度差（0–255）。
        public let maxCellDelta: Int

        public var changedFraction: Double {
            totalCells > 0 ? Double(changedCells) / Double(totalCells) : 0
        }

        public var isSubstantive: Bool {
            changedFraction >= FrameChangeAnalyzer.substantiveFractionThreshold
        }

        /// 供日志/反馈使用的百分比描述，例如 `2.3%`。
        public var percentText: String {
            let percent = (changedFraction * 100 * 10).rounded() / 10
            return percent >= 1 ? "\(Int(percent))%" : String(format: "%.1f%%", changedFraction * 100)
        }
    }

    /// 粗粒度灰度网格尺寸（与采集端的变化门控同一量级）。
    public static let gridWidth = 64
    public static let gridHeight = 36
    /// 单个格子的亮度差超过该值才算变化。
    public static let cellLumaDeltaThreshold = 10
    /// 至少 1.5% 的格子发生变化，才认定为“实质进展”。
    public static let substantiveFractionThreshold = 0.015

    /// 比较两帧的实质变化程度；任一帧无法解码时返回 nil。
    public static func analyze(from oldData: Data, to newData: Data) -> Difference? {
        guard let old = lumaGrid(from: oldData),
              let new = lumaGrid(from: newData),
              old.count == new.count,
              !old.isEmpty else {
            return nil
        }
        var changed = 0
        var maxDelta = 0
        for index in old.indices {
            let delta = abs(old[index] - new[index])
            if delta > maxDelta { maxDelta = delta }
            if delta >= cellLumaDeltaThreshold { changed += 1 }
        }
        return Difference(changedCells: changed, totalCells: old.count, maxCellDelta: maxDelta)
    }

    private static func lumaGrid(from data: Data) -> [Int]? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let width = gridWidth
        let height = gridHeight
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        return pixels.map { Int($0) }
    }
}
