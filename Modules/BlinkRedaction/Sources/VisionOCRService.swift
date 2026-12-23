import CoreGraphics
import Foundation
import BlinkCore
import OSLog
import Vision

// MARK: - OCR 服务协议

public protocol OCRService: Sendable {
    /// 在指定选区内执行 OCR，输出的所有坐标均已偏移至整张 `image` 的规范 `PixelRect`。
    func recognize(
        in image: CGImage,
        cropRect: PixelRect,
        languages: [String],
        usesLanguageCorrection: Bool
    ) async throws -> OCRResult

    /// 面向一键 OCR 复制的便捷方法（开启语言纠错，按阅读顺序拼接纯文本）。
    func recognizePlainText(
        in image: CGImage,
        cropRect: PixelRect,
        languages: [String]
    ) async throws -> String
}

public extension OCRService {
    func recognizePlainText(
        in image: CGImage,
        cropRect: PixelRect,
        languages: [String] = ["zh-Hans", "zh-Hant", "en-US"]
    ) async throws -> String {
        let result = try await recognize(
            in: image,
            cropRect: cropRect,
            languages: languages,
            usesLanguageCorrection: true
        )
        return result.plainText
    }
}

// MARK: - 图像裁切与超大图缩放工具（供 OCR 与视觉检测共用）

enum ImageCropUtility {
    /// Vision 识别前允许的最大边长；超过此尺寸时等比缩放并在输出时还原坐标。
    static let maxRecognitionEdge: CGFloat = 8192

    struct PreparedCrop: Sendable {
        let recognitionImage: CGImage
        /// 实际裁切区域（在整张原图坐标系中，已对齐像素并裁剪到原图边界）。
        let effectiveCropRect: PixelRect
        /// 从 `recognitionImage` 还原到 `effectiveCropRect` 的等比放大系数（≥ 1.0）。
        let scaleToOriginal: CGFloat
        /// 整张原图的像素尺寸。
        let fullImageSize: CGSize
    }

    /// 裁切原图到选区，并在长边超过 `maxEdge` 时等比缩小以控制内存与推理耗时。
    static func prepareCrop(
        image: CGImage,
        cropRect: PixelRect,
        maxEdge: CGFloat = maxRecognitionEdge
    ) -> PreparedCrop? {
        let fullSize = CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
        guard fullSize.width > 0, fullSize.height > 0 else {
            return nil
        }

        let clamped = cropRect.clamped(to: fullSize)
        let integralRect = clamped.rect.integral.intersection(CGRect(origin: .zero, size: fullSize))
        guard integralRect.width >= 1, integralRect.height >= 1 else {
            return nil
        }

        let croppedImage: CGImage
        if Int(integralRect.origin.x) == 0,
           Int(integralRect.origin.y) == 0,
           Int(integralRect.width) == image.width,
           Int(integralRect.height) == image.height
        {
            croppedImage = image
        } else if let subImage = image.cropping(to: integralRect) {
            croppedImage = subImage
        } else {
            return nil
        }

        let effectiveCrop = PixelRect(integralRect)
        let (recognitionImage, scaleToOriginal) = downscaleIfNeeded(croppedImage, maxEdge: maxEdge)
        return PreparedCrop(
            recognitionImage: recognitionImage,
            effectiveCropRect: effectiveCrop,
            scaleToOriginal: scaleToOriginal,
            fullImageSize: fullSize
        )
    }

    /// 若图像长边大于 `maxEdge`，按比例等比缩小并返回还原系数。
    static func downscaleIfNeeded(
        _ image: CGImage,
        maxEdge: CGFloat = maxRecognitionEdge
    ) -> (image: CGImage, scaleToOriginal: CGFloat) {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let longestEdge = max(width, height)
        guard longestEdge > maxEdge, maxEdge > 0 else {
            return (image, 1.0)
        }

        let downscaleFactor = maxEdge / longestEdge
        let targetWidth = max(1, Int((width * downscaleFactor).rounded()))
        let targetHeight = max(1, Int((height * downscaleFactor).rounded()))
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()

        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (image, 1.0)
        }

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let scaled = context.makeImage() else {
            return (image, 1.0)
        }

        // 以精确的宽度比例计算还原系数，避免取整误差放大。
        let actualScale = width / CGFloat(targetWidth)
        return (scaled, actualScale)
    }

    /// 将 Vision 归一化矩形转换为整张定格图的规范 `PixelRect`（左上角原点，已加 `cropRect` 偏移并裁剪）。
    static func toFullFramePixelRect(
        _ normalizedRect: Vision.NormalizedRect,
        recognitionSize: CGSize,
        scaleToOriginal: CGFloat,
        effectiveCropRect: PixelRect
    ) -> PixelRect {
        let localRect = normalizedRect.toImageCoordinates(recognitionSize, origin: .upperLeft)
        let origin = effectiveCropRect.rect.origin
        let frameRect = CGRect(
            x: origin.x + localRect.minX * scaleToOriginal,
            y: origin.y + localRect.minY * scaleToOriginal,
            width: localRect.width * scaleToOriginal,
            height: localRect.height * scaleToOriginal
        )
        let clamped = frameRect.intersection(effectiveCropRect.rect)
        return clamped.isNull ? PixelRect(.zero) : PixelRect(clamped)
    }
}

// MARK: - Apple Vision OCR 实现

/// 基于 Apple Vision Swift 并发 API（`RecognizeTextRequest`）的 OCR 服务。
public struct VisionOCRService: OCRService, Sendable {
    public let recognitionLevel: RecognizeTextRequest.RecognitionLevel

    /// 目标最小字形高度（像素）。Vision 默认阈值约为图高的 3.1%，在整屏截图上会把常见小字直接过滤掉。
    static let targetMinimumGlyphHeightPixels: CGFloat = 8
    static let minimumTextHeightFractionRange: ClosedRange<CGFloat> = 0.0025 ... 0.03

    public init(recognitionLevel: RecognizeTextRequest.RecognitionLevel = .accurate) {
        self.recognitionLevel = recognitionLevel
    }

    /// 按识别图高度换算最小文本高度比例，兼顾小字召回与大图中的噪声过滤。
    static func minimumTextHeightFraction(for imageHeight: CGFloat) -> Float {
        guard imageHeight > 0 else { return 0.006 }
        let raw = targetMinimumGlyphHeightPixels / imageHeight
        return Float(min(max(raw, minimumTextHeightFractionRange.lowerBound), minimumTextHeightFractionRange.upperBound))
    }

    public func recognize(
        in image: CGImage,
        cropRect: PixelRect,
        languages: [String] = ["zh-Hans", "zh-Hant", "en-US"],
        usesLanguageCorrection: Bool = false
    ) async throws -> OCRResult {
        try Task.checkCancellation()

        let fullSize = CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
        guard let prepared = ImageCropUtility.prepareCrop(image: image, cropRect: cropRect) else {
            return OCRResult(imageSize: fullSize, lines: [])
        }

        var request = RecognizeTextRequest()
        request.recognitionLevel = recognitionLevel
        request.usesLanguageCorrection = usesLanguageCorrection
        request.minimumTextHeightFraction = Self.minimumTextHeightFraction(
            for: CGFloat(prepared.recognitionImage.height)
        )
        if languages.isEmpty {
            request.automaticallyDetectsLanguage = true
        } else {
            request.automaticallyDetectsLanguage = false
            request.recognitionLanguages = languages.map { Locale.Language(identifier: $0) }
        }

        let observations = try await request.perform(on: prepared.recognitionImage)
        try Task.checkCancellation()

        let recognitionSize = CGSize(
            width: CGFloat(prepared.recognitionImage.width),
            height: CGFloat(prepared.recognitionImage.height)
        )
        let scaleToOriginal = prepared.scaleToOriginal
        let effectiveCropRect = prepared.effectiveCropRect

        var rawItems: [(
            text: String,
            bounds: PixelRect,
            isTitle: Bool,
            shouldWrapToNextLine: Bool?,
            recognized: RecognizedText
        )] = []
        rawItems.reserveCapacity(observations.count)

        for observation in observations {
            guard let candidate = Self.bestCandidate(in: observation) else {
                continue
            }
            let text = candidate.string
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }

            let lineBounds = ImageCropUtility.toFullFramePixelRect(
                observation.boundingBox,
                recognitionSize: recognitionSize,
                scaleToOriginal: scaleToOriginal,
                effectiveCropRect: effectiveCropRect
            )
            guard !lineBounds.isEmpty else {
                continue
            }
            rawItems.append((
                text: text,
                bounds: lineBounds,
                isTitle: observation.isTitle,
                shouldWrapToNextLine: observation.shouldWrapToNextLine,
                recognized: candidate
            ))
        }

        let ordered = Self.sortInReadingOrder(rawItems) { $0.bounds }
        let lines: [OCRLine] = ordered.enumerated().map { idx, item in
            let recognized = item.recognized
            let locator: @Sendable (Range<String.Index>) -> [PixelRect] = { range in
                guard let rectObservation = recognized.boundingBox(for: range) else {
                    return []
                }
                let mapped = ImageCropUtility.toFullFramePixelRect(
                    rectObservation.boundingBox,
                    recognitionSize: recognitionSize,
                    scaleToOriginal: scaleToOriginal,
                    effectiveCropRect: effectiveCropRect
                )
                return mapped.isEmpty ? [] : [mapped]
            }

            return OCRLine(
                index: idx,
                text: item.text,
                bounds: item.bounds,
                isTitle: item.isTitle,
                shouldWrapToNextLine: item.shouldWrapToNextLine,
                rangeLocator: locator
            )
        }

        BlinkLog.redaction.debug("vision ocr finished with \(lines.count) lines")
        return OCRResult(imageSize: fullSize, lines: lines)
    }

    /// 在少量候选中选择「置信度 × 字符合法性」更高者，避免小字号下的首候选空串或明显乱码直接丢行。
    static func bestCandidate(
        in observation: RecognizedTextObservation
    ) -> RecognizedText? {
        let candidates = observation.topCandidates(3)
        guard !candidates.isEmpty else { return nil }

        var best: RecognizedText?
        var bestScore = -Float.greatestFiniteMagnitude
        for candidate in candidates {
            let trimmed = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let replacementPenalty = Float(trimmed.filter { $0 == "\u{FFFD}" }.count) * 0.35
            let symbolPenalty: Float = trimmed.allSatisfy { !$0.isLetter && !$0.isNumber } ? 0.25 : 0
            let score = candidate.confidence - replacementPenalty - symbolPenalty
            if score > bestScore {
                bestScore = score
                best = candidate
            }
        }
        return best
    }

    public func recognizePlainText(
        in image: CGImage,
        cropRect: PixelRect,
        languages: [String] = ["zh-Hans", "zh-Hant", "en-US"]
    ) async throws -> String {
        let result = try await recognize(
            in: image,
            cropRect: cropRect,
            languages: languages,
            usesLanguageCorrection: true
        )
        return result.plainText
    }

    /// 按阅读顺序排序：先按中心 Y 聚类成视觉行（容差为行高 50%），同行内按 X 升序排列。
    static func sortInReadingOrder<T>(_ items: [T], bounds: (T) -> PixelRect) -> [T] {
        guard items.count > 1 else {
            return items
        }

        let sortedByY = items.sorted { lhs, rhs in
            let lRect = bounds(lhs).rect
            let rRect = bounds(rhs).rect
            if abs(lRect.midY - rRect.midY) > 0.5 {
                return lRect.midY < rRect.midY
            }
            return lRect.minX < rRect.minX
        }

        var rows: [(items: [T], avgMidY: CGFloat, avgHeight: CGFloat)] = []
        for item in sortedByY {
            let rect = bounds(item).rect
            if var lastRow = rows.last {
                let tolerance = max(lastRow.avgHeight, rect.height) * 0.5
                if abs(rect.midY - lastRow.avgMidY) <= tolerance {
                    let count = CGFloat(lastRow.items.count)
                    lastRow.items.append(item)
                    lastRow.avgMidY = (lastRow.avgMidY * count + rect.midY) / (count + 1)
                    lastRow.avgHeight = (lastRow.avgHeight * count + rect.height) / (count + 1)
                    rows[rows.count - 1] = lastRow
                    continue
                }
            }
            rows.append((items: [item], avgMidY: rect.midY, avgHeight: rect.height))
        }

        rows.sort { $0.avgMidY < $1.avgMidY }

        var result: [T] = []
        result.reserveCapacity(items.count)
        for row in rows {
            let rowSorted = row.items.sorted { bounds($0).rect.minX < bounds($1).rect.minX }
            result.append(contentsOf: rowSorted)
        }
        return result
    }
}
