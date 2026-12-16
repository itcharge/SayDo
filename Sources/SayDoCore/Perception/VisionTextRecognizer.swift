import CoreGraphics
import Foundation
import ImageIO
import Vision

/// 当辅助功能读不到窗口控件（Web 画布、Electron 自绘、游戏等）时，用屏幕文字识别补出带坐标的标签清单。
public protocol FrameTextRecognizing: Sendable {
    func recognize(in frame: FrameSnapshot) async -> [AXElementSummary]
}

/// Apple Vision 文字识别：把截图中的可见文字转成 0..1000 归一化坐标的标签，作为元素清单的兜底。
public struct VisionTextRecognizer: FrameTextRecognizing {
    /// 识别出的文字条数上限，避免把整屏正文塞进提示词。
    public let maxElements: Int
    public let recognitionLanguages: [String]

    public init(maxElements: Int = 32, recognitionLanguages: [String] = ["zh-Hans", "en-US"]) {
        self.maxElements = max(4, min(80, maxElements))
        self.recognitionLanguages = recognitionLanguages
    }

    public func recognize(in frame: FrameSnapshot) async -> [AXElementSummary] {
        guard let image = Self.decodeImage(frame.imageData) else { return [] }
        let languages = recognitionLanguages
        let limit = maxElements
        return await Task.detached(priority: .userInitiated) {
            Self.recognizeText(in: image, languages: languages, maxElements: limit)
        }.value
    }

    /// 一个识别出的文字块：中心点用 0..1 归一化坐标，`centerYTopDown` 原点在左上角。
    public struct TextBox: Sendable, Equatable {
        public let text: String
        public let centerX: Double
        public let centerYTopDown: Double
        public let width: Double
        public let height: Double

        public init(text: String, centerX: Double, centerYTopDown: Double, width: Double, height: Double) {
            self.text = text
            self.centerX = centerX
            self.centerYTopDown = centerYTopDown
            self.width = width
            self.height = height
        }
    }

    /// 纯函数：把文字块整理成元素标签（过滤空白/极小/重复项，按从上到下、从左到右排序并截断）。
    public static func summaries(from boxes: [TextBox], maxElements: Int = 32) -> [AXElementSummary] {
        let limit = max(1, maxElements)
        let prepared: [(box: TextBox, label: String)] = boxes.compactMap { box in
            let cleaned = sanitizedLabel(box.text)
            guard !cleaned.isEmpty,
                  box.centerX.isFinite, box.centerYTopDown.isFinite,
                  box.width.isFinite, box.height.isFinite,
                  box.width >= 0.004, box.height >= 0.003 else { return nil }
            return (box, cleaned)
        }.sorted { lhs, rhs in
            if abs(lhs.box.centerYTopDown - rhs.box.centerYTopDown) > 0.012 {
                return lhs.box.centerYTopDown < rhs.box.centerYTopDown
            }
            return lhs.box.centerX < rhs.box.centerX
        }

        var result: [AXElementSummary] = []
        var accepted: [(x: Int, y: Int, label: String)] = []
        for item in prepared {
            guard result.count < limit else { break }
            let x = min(1000, max(0, Int((item.box.centerX * 1000).rounded())))
            let y = min(1000, max(0, Int((item.box.centerYTopDown * 1000).rounded())))
            if accepted.contains(where: { $0.label == item.label && abs($0.x - x) <= 8 && abs($0.y - y) <= 8 }) {
                continue
            }
            accepted.append((x, y, item.label))
            result.append(
                AXElementSummary(
                    role: AXElementSummary.ocrRole,
                    label: item.label,
                    isTextInput: false,
                    normalizedX: x,
                    normalizedY: y,
                    dialogTitle: nil
                )
            )
        }
        return result
    }

    private static func sanitizedLabel(_ raw: String) -> String {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let scalars = collapsed.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar) && !CharacterSet.newlines.contains(scalar)
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?，。；：！？…·-—"))
        guard cleaned.count >= 1 else { return "" }
        // 纯符号/标点（如分隔线、装饰符号）对定位没有价值。
        let hasContent = cleaned.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        guard hasContent else { return "" }
        if cleaned.count <= 32 { return cleaned }
        return String(cleaned.prefix(32))
    }

    static func decodeImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    static func recognizeText(in image: CGImage, languages: [String], maxElements: Int) -> [AXElementSummary] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        if !languages.isEmpty {
            request.recognitionLanguages = languages
        }
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            DiagnosticLog.debug("ocr", "Vision 文字识别失败：\(error.localizedDescription)")
            return []
        }
        let boxes: [TextBox] = (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.3 else {
                return nil
            }
            let box = observation.boundingBox
            return TextBox(
                text: candidate.string,
                centerX: Double(box.midX),
                centerYTopDown: Double(1 - box.midY),
                width: Double(box.width),
                height: Double(box.height)
            )
        }
        return summaries(from: boxes, maxElements: maxElements)
    }
}
