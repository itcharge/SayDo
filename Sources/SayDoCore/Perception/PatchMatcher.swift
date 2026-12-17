import CoreGraphics
import Foundation
import ImageIO

/// 单个动作执行后的结果判定。
public enum ActionOutcome: Sendable, Equatable {
    /// 动作执行后目标区域出现了可见变化（或该动作无需验证）。
    case changed
    /// 动作执行后目标区域前后对比没有可见变化。
    case unchanged
}

/// 动作验证的结果：除了判定，还带回验证时采到的最新一帧，供同一计划里的下一个动作作为对比基线。
public struct VerificationResult: Sendable, Equatable {
    public let outcome: ActionOutcome
    public let observed: FrameSnapshot?

    public init(outcome: ActionOutcome, observed: FrameSnapshot? = nil) {
        self.outcome = outcome
        self.observed = observed
    }
}

/// 局部区块对比：以点击落点为中心截取 240×108 像素区域（其它动作取整幅），
/// 统计 `|Δr|+|Δg|+|Δb| > 84` 的像素数，超过「0.3% 且封顶 320 像素」才算有可见变化。
/// 阈值参考 OpenSky `controls/review.js` 的 `patchMatches`。
///
/// 真机补充（2026-12-17）：只比较落点附近会漏掉「控件在这里、结果显示在别处」的动作
/// （典型：计算器数字键、表单校验提示）。因此当落点区块无变化时，再检查整幅画面
/// （排除顶部菜单栏，避免时钟跳动误报）是否有达到 `globalMinChangedPixels` 的变化。
public struct PatchMatcher: Sendable {
    public struct Tuning: Sendable, Equatable {
        /// 落点区块的像素尺寸（按画面像素坐标，夹到画面内）。
        public var patchWidth: Int
        public var patchHeight: Int
        /// 单像素 RGB 三通道绝对差之和超过该值才算「差异像素」。
        public var pixelThreshold: Int
        /// 允许的差异像素比例（相对区块总像素）。
        public var allowedRatio: Double
        /// 允许的差异像素上限。
        public var maxAllowedPixels: Int
        /// 落点区块外、整幅画面（不含顶部菜单栏）至少变化多少像素才算有可见变化。
        public var globalMinChangedPixels: Int
        /// 顶部菜单栏占画面高度的比例：该区域内的变化（时钟等）不计入整幅变化。
        public var globalTopExcludedRatio: Double

        public init(
            patchWidth: Int = 240,
            patchHeight: Int = 108,
            pixelThreshold: Int = 84,
            allowedRatio: Double = 0.003,
            maxAllowedPixels: Int = 320,
            globalMinChangedPixels: Int = 48,
            globalTopExcludedRatio: Double = 0.03
        ) {
            self.patchWidth = max(1, patchWidth)
            self.patchHeight = max(1, patchHeight)
            self.pixelThreshold = max(0, pixelThreshold)
            self.allowedRatio = max(0, allowedRatio)
            self.maxAllowedPixels = max(0, maxAllowedPixels)
            self.globalMinChangedPixels = max(1, globalMinChangedPixels)
            self.globalTopExcludedRatio = max(0, min(0.2, globalTopExcludedRatio))
        }
    }

    public let tuning: Tuning

    public init(tuning: Tuning = Tuning()) {
        self.tuning = tuning
    }

    /// 判断 `after` 相对 `before` 在归一化落点（0..1000，左上原点）附近是否有可见变化。
    /// `point` 为 nil 时比较整幅画面。
    public func hasVisibleChange(before: FrameSnapshot, after: FrameSnapshot, atNormalized point: CGPoint?) -> Bool {
        guard before.pixelWidth == after.pixelWidth, before.pixelHeight == after.pixelHeight else {
            return true
        }
        guard let oldPixels = Self.rgbaBytes(of: before.imageData),
              let newPixels = Self.rgbaBytes(of: after.imageData),
              oldPixels.count == newPixels.count else {
            // 解码失败：退化为字节级比较（至少能识别完全相同的帧）。
            return before.imageData != after.imageData
        }

        let width = before.pixelWidth
        let height = before.pixelHeight
        let region = Self.region(width: width, height: height, point: point, tuning: tuning)
        let totalPixels = region.width * region.height
        guard totalPixels > 0 else { return false }
        let wholeFrame = point == nil
        let allowed = wholeFrame
            ? tuning.globalMinChangedPixels - 1
            : min(tuning.maxAllowedPixels, Int((Double(totalPixels) * tuning.allowedRatio).rounded()))
        let topBand = Int((Double(height) * tuning.globalTopExcludedRatio).rounded())
        var patchChanged = 0
        var outsidePatchChanged = 0

        // CGBitmapContext 的像素缓冲区第 0 行就是画面顶行，top-left 的 y 直接对应缓冲区行 `y`。
        // 之前写成 `height - 1 - y` 会把区块上下翻转：落点不在画面垂直中心时，
        // 实际比较的是关于画面中心对称的另一块区域（例如计算器在下半屏会永远判「无变化」）。
        for y in 0..<height {
            let row = y
            let rowBase = row * width * 4
            for x in 0..<width {
                let index = rowBase + x * 4
                let dr = abs(Int(oldPixels[index]) - Int(newPixels[index]))
                let dg = abs(Int(oldPixels[index + 1]) - Int(newPixels[index + 1]))
                let db = abs(Int(oldPixels[index + 2]) - Int(newPixels[index + 2]))
                guard dr + dg + db > tuning.pixelThreshold else { continue }
                let inPatch = x >= region.minX && x < region.maxX && y >= region.minY && y < region.maxY
                if inPatch {
                    // 整幅比较时排除顶部菜单栏（时钟跳动等噪声）。
                    if wholeFrame && y < topBand { continue }
                    patchChanged += 1
                    if patchChanged > allowed { return true }
                } else if y >= topBand {
                    outsidePatchChanged += 1
                    if outsidePatchChanged >= tuning.globalMinChangedPixels { return true }
                }
            }
        }
        return false
    }

    // MARK: - Helpers

    private struct Region {
        let minX: Int
        let minY: Int
        let width: Int
        let height: Int
        var maxX: Int { minX + width }
        var maxY: Int { minY + height }
    }

    private static func region(width: Int, height: Int, point: CGPoint?, tuning: Tuning) -> Region {
        guard let point, point.x.isFinite, point.y.isFinite else {
            return Region(minX: 0, minY: 0, width: width, height: height)
        }
        let patchWidth = min(tuning.patchWidth, width)
        let patchHeight = min(tuning.patchHeight, height)
        let centerX = Int((Double(point.x) / 1000.0 * Double(width)).rounded())
        let centerY = Int((Double(point.y) / 1000.0 * Double(height)).rounded())
        let minX = max(0, min(width - patchWidth, centerX - patchWidth / 2))
        let minY = max(0, min(height - patchHeight, centerY - patchHeight / 2))
        return Region(minX: minX, minY: minY, width: patchWidth, height: patchHeight)
    }

    private static func rgbaBytes(of data: Data) -> [UInt8]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return false
            }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? buffer : nil
    }
}
