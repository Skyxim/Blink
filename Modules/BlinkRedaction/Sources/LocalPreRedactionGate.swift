import CoreGraphics
import CoreText
import Foundation
import ImageIO
import BlinkCore
import OSLog
import UniformTypeIdentifiers

/// 本机高敏预脱敏安全闸门错误（任何错误都必须熔断远程图像上传）。
public enum PreRedactionGateError: LocalizedError, Sendable, Equatable {
    case invalidCropRect
    case bitmapCreationFailed
    case highSensitivityTextLeakDetected
    case pixelMaskVerificationFailed
    case jpegEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .invalidCropRect:
            return "pre-redaction gate rejected invalid crop rect"
        case .bitmapCreationFailed:
            return "pre-redaction gate failed to create isolated bitmap context"
        case .highSensitivityTextLeakDetected:
            return "pre-redaction gate blocked outbound text containing unmasked high-sensitivity secret"
        case .pixelMaskVerificationFailed:
            return "pre-redaction gate pixel verification failed; blocking image upload"
        case .jpegEncodingFailed:
            return "pre-redaction gate failed to encode sanitized jpeg payload"
        }
    }
}

/// 本机高敏预脱敏安全闸门与 Set-of-Mark（SoM）缩略图渲染器。
/// 强制约束：
/// 1. 在独立创建的降采样位图副本（长边 `≤ 1024px`）上剥离全部 EXIF/ICC 元数据；
/// 2. 对所有本机高敏 `⟦Rn⟧` 区域外扩 20% 后使用不透明纯黑 `RGB(0,0,0)` 实心填充（严禁可逆模糊）；
/// 3. 对每个涂黑区域执行像素级强断言校验，校验失败立即抛错熔断图像外发；
/// 4. 在视觉锚点（`F1`/`B1`）与表格（`@T1`）左上角绘制清晰 Set-of-Mark 角标。
public struct LocalPreRedactionGate: Sendable {
    public let maxEdge: CGFloat
    public let jpegQuality: CGFloat
    /// 高敏区域纯黑实心涂抹外扩比例（默认 20%）。
    public let maskExpansionRatio: CGFloat

    public init(
        maxEdge: CGFloat = 1024,
        jpegQuality: CGFloat = 0.75,
        maskExpansionRatio: CGFloat = 0.20
    ) {
        self.maxEdge = max(128, maxEdge)
        self.jpegQuality = min(max(jpegQuality, 0.3), 0.95)
        self.maskExpansionRatio = max(0.0, maskExpansionRatio)
    }

    /// 渲染经过高敏像素纯黑抹除与 SoM 角标标注的安全位图（便于单测执行像素级校验与远程发送）。
    public func renderPreRedactedSoMCGImage(
        from image: CGImage,
        cropRect: PixelRect,
        sceneGraph: ScreenSceneGraph,
        highSensitivityRects: [PixelRect],
        maskedSceneText: String,
        sensitiveOriginals: [String]
    ) throws -> (cgImage: CGImage, maskedBitmapRects: [CGRect], maskedCount: Int) {
        // 1. 文本通道防泄露断言：确保所有高敏原文均已从外发文本中抹除。
        for secret in sensitiveOriginals {
            let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 4, maskedSceneText.contains(trimmed) {
                BlinkLog.redaction.error("pre-redaction gate blocked outbound payload due to unmasked high-sensitivity text")
                throw PreRedactionGateError.highSensitivityTextLeakDetected
            }
        }

        // 2. 裁切并降采样至独立 sRGB 内存位图（天然剥离全部 EXIF / GPS / ICC 元数据）。
        guard let prepared = ImageCropUtility.prepareCrop(
            image: image,
            cropRect: cropRect,
            maxEdge: maxEdge
        ) else {
            throw PreRedactionGateError.invalidCropRect
        }

        let targetWidth = prepared.recognitionImage.width
        let targetHeight = prepared.recognitionImage.height
        guard targetWidth > 0, targetHeight > 0 else {
            throw PreRedactionGateError.invalidCropRect
        }

        let bytesPerPixel = 4
        let bytesPerRow = targetWidth * bytesPerPixel
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw PreRedactionGateError.bitmapCreationFailed
        }

        let canvasRect = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        context.interpolationQuality = .high
        context.draw(prepared.recognitionImage, in: canvasRect)

        // 3. 将每个高敏命中 PixelRect 外扩 20%，以不透明纯黑 RGB(0,0,0) 实心涂抹。
        let cropOrigin = prepared.effectiveCropRect.rect.origin
        let scaleX = CGFloat(targetWidth) / max(1, prepared.effectiveCropRect.rect.width)
        let scaleY = CGFloat(targetHeight) / max(1, prepared.effectiveCropRect.rect.height)

        var paintedTopDownRects: [CGRect] = []
        paintedTopDownRects.reserveCapacity(highSensitivityRects.count)

        context.saveGState()
        context.setAllowsAntialiasing(false)
        context.setShouldAntialias(false)
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))

        for rawRect in highSensitivityRects where !rawRect.isEmpty {
            let expandX = max(2, rawRect.rect.width * maskExpansionRatio)
            let expandY = max(2, rawRect.rect.height * maskExpansionRatio)
            let expandedFull = rawRect.rect.insetBy(dx: -expandX, dy: -expandY)
                .intersection(prepared.effectiveCropRect.rect)
            guard !expandedFull.isNull, !expandedFull.isEmpty else { continue }

            let dstMinX = floor((expandedFull.minX - cropOrigin.x) * scaleX)
            let dstMinY = floor((expandedFull.minY - cropOrigin.y) * scaleY)
            let dstMaxX = ceil((expandedFull.maxX - cropOrigin.x) * scaleX)
            let dstMaxY = ceil((expandedFull.maxY - cropOrigin.y) * scaleY)

            let clampedTopDown = CGRect(
                x: max(0, dstMinX),
                y: max(0, dstMinY),
                width: max(0, min(CGFloat(targetWidth), dstMaxX) - max(0, dstMinX)),
                height: max(0, min(CGFloat(targetHeight), dstMaxY) - max(0, dstMinY))
            )
            guard clampedTopDown.width >= 1, clampedTopDown.height >= 1 else { continue }

            // CoreGraphics 默认左下角原点：将 top-down 坐标翻转为 CGContext 绘图坐标。
            let cgRect = CGRect(
                x: clampedTopDown.minX,
                y: CGFloat(targetHeight) - clampedTopDown.maxY,
                width: clampedTopDown.width,
                height: clampedTopDown.height
            )
            context.fill(cgRect)
            paintedTopDownRects.append(clampedTopDown)
        }
        context.restoreGState()

        // 4. 强断言校验：直接逐像素验证所有涂黑矩形内每个像素均为纯黑 RGB(0,0,0) 且不透明。
        guard paintedTopDownRects.count == highSensitivityRects.filter({ !$0.isEmpty }).count,
              verifyPureBlackInContext(context, topDownRects: paintedTopDownRects)
        else {
            BlinkLog.redaction.error("pre-redaction gate pixel verification failed")
            throw PreRedactionGateError.pixelMaskVerificationFailed
        }

        // 5. 绘制清晰 Set-of-Mark 角标（F1 / B1 / @T1），且严格避开已涂黑的高敏区域。
        drawSoMMarkers(
            in: context,
            sceneGraph: sceneGraph,
            cropOrigin: cropOrigin,
            scaleX: scaleX,
            scaleY: scaleY,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            forbiddenTopDownRects: paintedTopDownRects
        )

        // 6. 二次像素校验，确保绘制 SoM 角标未意外覆盖任何高敏黑块。
        guard verifyPureBlackInContext(context, topDownRects: paintedTopDownRects) else {
            throw PreRedactionGateError.pixelMaskVerificationFailed
        }

        guard let sanitizedImage = context.makeImage() else {
            throw PreRedactionGateError.bitmapCreationFailed
        }

        return (sanitizedImage, paintedTopDownRects, paintedTopDownRects.count)
    }

    /// 执行完整预脱敏、强断言校验并编码为无元数据 JPEG 载荷。
    public func preparePreRedactedSoMImage(
        from image: CGImage,
        cropRect: PixelRect,
        sceneGraph: ScreenSceneGraph,
        highSensitivityRects: [PixelRect],
        maskedSceneText: String,
        sensitiveOriginals: [String]
    ) throws -> PreRedactedSoMImage {
        let rendered = try renderPreRedactedSoMCGImage(
            from: image,
            cropRect: cropRect,
            sceneGraph: sceneGraph,
            highSensitivityRects: highSensitivityRects,
            maskedSceneText: maskedSceneText,
            sensitiveOriginals: sensitiveOriginals
        )

        let jpegData = try encodeCleanJPEG(rendered.cgImage, quality: jpegQuality)
        return PreRedactedSoMImage(
            jpegData: jpegData,
            pixelSize: CGSize(width: rendered.cgImage.width, height: rendered.cgImage.height),
            maskedHighSensitivityRegionCount: rendered.maskedCount
        )
    }

    // MARK: - 像素级纯黑校验

    private func verifyPureBlackInContext(_ context: CGContext, topDownRects: [CGRect]) -> Bool {
        guard !topDownRects.isEmpty else { return true }
        guard let rawPtr = context.data else { return false }

        let width = context.width
        let height = context.height
        let bytesPerRow = context.bytesPerRow
        let buffer = rawPtr.assumingMemoryBound(to: UInt8.self)

        for rect in topDownRects {
            let minX = max(0, Int(rect.minX.rounded(.up)))
            let maxX = min(width, Int(rect.maxX.rounded(.down)))
            let minY = max(0, Int(rect.minY.rounded(.up)))
            let maxY = min(height, Int(rect.maxY.rounded(.down)))
            guard minX < maxX, minY < maxY else { continue }

            for y in minY ..< maxY {
                let rowStart = y * bytesPerRow
                for x in minX ..< maxX {
                    let offset = rowStart + x * 4
                    let r = buffer[offset]
                    let g = buffer[offset + 1]
                    let b = buffer[offset + 2]
                    let a = buffer[offset + 3]
                    if r != 0 || g != 0 || b != 0 || a != 255 {
                        return false
                    }
                }
            }
        }
        return true
    }

    // MARK: - Set-of-Mark 角标绘制

    private func drawSoMMarkers(
        in context: CGContext,
        sceneGraph: ScreenSceneGraph,
        cropOrigin: CGPoint,
        scaleX: CGFloat,
        scaleY: CGFloat,
        targetWidth: Int,
        targetHeight: Int,
        forbiddenTopDownRects: [CGRect]
    ) {
        var markers: [(label: String, fullRect: CGRect)] = []

        // 视觉锚点 F1..Fm / B1..Bj / G1..Gm
        let visualNodes = sceneGraph.candidatesByID.values
            .filter { $0.kind == .faceAnchor || $0.kind == .barcodeAnchor || $0.kind == .graphicAnchor }
            .sorted { $0.id.rawValue < $1.id.rawValue }
        for node in visualNodes {
            if let rect = node.resolvedRegions.first, !rect.isEmpty {
                markers.append((node.id.rawValue, rect.rect))
            }
        }

        // 表格锚点 @T1..@Tk
        for region in sceneGraph.regions {
            for block in region.blocks {
                if case let .table(table) = block, !table.bounds.isEmpty {
                    markers.append((table.tableID, table.bounds.rect))
                }
            }
        }

        guard !markers.isEmpty else { return }

        let font = CTFontCreateWithName("Menlo-Bold" as CFString, 11, nil)
        let whiteColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let badgeBG = CGColor(red: 0.08, green: 0.08, blue: 0.12, alpha: 0.88)
        let borderColor = CGColor(red: 1.0, green: 0.78, blue: 0.15, alpha: 0.95)

        context.saveGState()
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)

        for marker in markers {
            let localX = (marker.fullRect.minX - cropOrigin.x) * scaleX
            let localY = (marker.fullRect.minY - cropOrigin.y) * scaleY
            let localW = marker.fullRect.width * scaleX
            let localH = marker.fullRect.height * scaleY

            let badgeW = max(24, CGFloat(marker.label.count) * 7.5 + 8)
            let badgeH: CGFloat = 16
            let clampedX = min(max(0, localX), max(0, CGFloat(targetWidth) - badgeW))
            let clampedY = min(max(0, localY), max(0, CGFloat(targetHeight) - badgeH))
            let topDownBadge = CGRect(x: clampedX, y: clampedY, width: badgeW, height: badgeH)

            // 严禁任何角标与高敏纯黑涂抹区发生重叠，确保高敏纯黑断言恒成立。
            if forbiddenTopDownRects.contains(where: { $0.intersects(topDownBadge) }) {
                continue
            }

            // 绘制细外框（仅当框线也不穿过高敏黑块时）。
            let topDownBox = CGRect(x: localX, y: localY, width: localW, height: localH)
            if !forbiddenTopDownRects.contains(where: { $0.intersects(topDownBox) }) {
                let cgBox = CGRect(
                    x: topDownBox.minX,
                    y: CGFloat(targetHeight) - topDownBox.maxY,
                    width: topDownBox.width,
                    height: topDownBox.height
                )
                context.setStrokeColor(borderColor)
                context.setLineWidth(1.5)
                context.stroke(cgBox)
            }

            let cgBadge = CGRect(
                x: topDownBadge.minX,
                y: CGFloat(targetHeight) - topDownBadge.maxY,
                width: topDownBadge.width,
                height: topDownBadge.height
            )
            context.setFillColor(badgeBG)
            context.fill(cgBadge)

            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: whiteColor,
            ]
            let attrStr = CFAttributedStringCreate(nil, marker.label as CFString, attrs as CFDictionary)!
            let ctLine = CTLineCreateWithAttributedString(attrStr)
            context.textPosition = CGPoint(x: cgBadge.minX + 4, y: cgBadge.minY + 3.5)
            CTLineDraw(ctLine, context)
        }

        context.restoreGState()
    }

    // MARK: - 无元数据 JPEG 编码

    private func encodeCleanJPEG(_ image: CGImage, quality: CGFloat) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw PreRedactionGateError.jpegEncodingFailed
        }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw PreRedactionGateError.jpegEncodingFailed
        }
        return output as Data
    }
}
