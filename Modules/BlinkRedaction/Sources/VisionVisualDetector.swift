import CoreGraphics
import Foundation
import BlinkCore
import OSLog
import Vision

// MARK: - 视觉检测契约

/// 单条视觉检测命中（人脸、二维码/条码），坐标已统一为整张定格图的规范 `PixelRect`。
public struct VisualDetection: Sendable, Hashable {
    public let category: SensitiveCategory
    public let source: DetectionSource
    public let style: RedactionStyle
    public let region: PixelRect
    public let reason: String

    public init(
        category: SensitiveCategory,
        source: DetectionSource,
        style: RedactionStyle,
        region: PixelRect,
        reason: String
    ) {
        self.category = category
        self.source = source
        self.style = style
        self.region = region
        self.reason = reason
    }
}

public protocol VisualDetector: Sendable {
    func detect(
        in image: CGImage,
        cropRect: PixelRect,
        config: RedactionConfig
    ) async throws -> [VisualDetection]
}

// MARK: - Apple Vision 视觉检测器

/// 使用 `DetectFaceRectanglesRequest` 与 `DetectBarcodesRequest` 执行快速通道视觉检测。
public struct VisionVisualDetector: VisualDetector, Sendable {
    /// 人脸区域外扩比例（按自身宽高的 15% 外扩）。
    public static let faceExpansionRatio: CGFloat = 0.15

    public init() {}

    public func detect(
        in image: CGImage,
        cropRect: PixelRect,
        config: RedactionConfig
    ) async throws -> [VisualDetection] {
        try Task.checkCancellation()

        guard config.detectFaces || config.detectBarcodes else {
            return []
        }

        guard let prepared = ImageCropUtility.prepareCrop(image: image, cropRect: cropRect) else {
            return []
        }

        let recognitionImage = prepared.recognitionImage
        let recognitionSize = CGSize(
            width: CGFloat(recognitionImage.width),
            height: CGFloat(recognitionImage.height)
        )
        let scaleToOriginal = prepared.scaleToOriginal
        let effectiveCropRect = prepared.effectiveCropRect

        async let faceDetections: [VisualDetection] = config.detectFaces
            ? detectFaces(
                in: recognitionImage,
                recognitionSize: recognitionSize,
                scaleToOriginal: scaleToOriginal,
                effectiveCropRect: effectiveCropRect,
                style: config.resolvedStyle(for: .face)
            )
            : []

        async let barcodeDetections: [VisualDetection] = config.detectBarcodes
            ? detectBarcodes(
                in: recognitionImage,
                recognitionSize: recognitionSize,
                scaleToOriginal: scaleToOriginal,
                effectiveCropRect: effectiveCropRect,
                style: config.resolvedStyle(for: .barcode)
            )
            : []

        let faces = await faceDetections
        let barcodes = await barcodeDetections
        try Task.checkCancellation()

        return faces + barcodes
    }

    private func detectFaces(
        in image: CGImage,
        recognitionSize: CGSize,
        scaleToOriginal: CGFloat,
        effectiveCropRect: PixelRect,
        style: RedactionStyle
    ) async -> [VisualDetection] {
        do {
            let request = DetectFaceRectanglesRequest()
            let observations = try await request.perform(on: image)
            return observations.compactMap { face in
                let rawRect = ImageCropUtility.toFullFramePixelRect(
                    face.boundingBox,
                    recognitionSize: recognitionSize,
                    scaleToOriginal: scaleToOriginal,
                    effectiveCropRect: effectiveCropRect
                )
                guard !rawRect.isEmpty else { return nil }

                let expanded = rawRect.rect
                    .insetBy(
                        dx: -rawRect.rect.width * Self.faceExpansionRatio,
                        dy: -rawRect.rect.height * Self.faceExpansionRatio
                    )
                    .intersection(effectiveCropRect.rect)
                guard !expanded.isNull, !expanded.isEmpty else { return nil }

                return VisualDetection(
                    category: .face,
                    source: .face,
                    style: style,
                    region: PixelRect(expanded),
                    reason: "检测到人脸"
                )
            }
        } catch is CancellationError {
            return []
        } catch {
            BlinkLog.redaction.error("face detection failed: \(error.localizedDescription)")
            return []
        }
    }

    private func detectBarcodes(
        in image: CGImage,
        recognitionSize: CGSize,
        scaleToOriginal: CGFloat,
        effectiveCropRect: PixelRect,
        style: RedactionStyle
    ) async -> [VisualDetection] {
        do {
            let request = DetectBarcodesRequest()
            let observations = try await request.perform(on: image)
            return observations.compactMap { barcode in
                let mapped = ImageCropUtility.toFullFramePixelRect(
                    barcode.boundingBox,
                    recognitionSize: recognitionSize,
                    scaleToOriginal: scaleToOriginal,
                    effectiveCropRect: effectiveCropRect
                )
                guard !mapped.isEmpty else { return nil }

                return VisualDetection(
                    category: .barcode,
                    source: .barcode,
                    style: style,
                    region: mapped,
                    reason: "检测到二维码或条码"
                )
            }
        } catch is CancellationError {
            return []
        } catch {
            BlinkLog.redaction.error("barcode detection failed: \(error.localizedDescription)")
            return []
        }
    }
}
