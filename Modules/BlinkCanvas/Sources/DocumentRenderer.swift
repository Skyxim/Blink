import AppKit
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Metal
import BlinkCore

/// 文档渲染管线：使用 Core Image（优先 Metal 后端）合成打码层并缓存，再由 Core Graphics 绘制上层矢量标注。
@MainActor
public final class DocumentRenderer {
    private let ciContext: CIContext

    /// 当前是否使用 Metal GPU 后端执行 Core Image 打码合成。
    public let usesMetal: Bool

    /// 打码底图缓存键与缓存图像（仅在启用中的打码层变化时重算）。
    private var cachedRedactionKey: RedactionCacheKey?
    private var cachedRedactedImage: CGImage?

    /// 拖拽实时预览缓存键与缓存图像（按文档、当前打码底图身份与样式缓存整图滤波结果）。
    private var cachedDraftPreviewKey: DraftPreviewCacheKey?
    private var cachedDraftPreviewImage: CGImage?

    private struct RedactionCacheEntry: Hashable {
        let regions: [PixelRect]
        let style: RedactionStyle
    }

    private struct RedactionCacheKey: Hashable {
        let documentID: UUID
        let imageIdentity: ObjectIdentifier
        let entries: [RedactionCacheEntry]
    }

    private struct DraftPreviewCacheKey: Hashable {
        let documentID: UUID
        let baseImageIdentity: ObjectIdentifier
        let style: RedactionStyle
    }

    public init() {
        let options: [CIContextOption: Any] = [
            .cacheIntermediates: true,
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: device, options: options)
            self.usesMetal = true
        } else {
            self.ciContext = CIContext(options: options)
            self.usesMetal = false
            BlinkLog.canvas.info("metal device unavailable, falling back to cpu core image context")
        }
    }

    /// 清空已缓存的打码底图与草稿预览图。
    public func invalidateCache() {
        cachedRedactionKey = nil
        cachedRedactedImage = nil
        invalidateDraftPreviewCache()
    }

    /// 清空拖拽打码实时预览缓存，及时释放整图滤波内存。
    public func invalidateDraftPreviewCache() {
        cachedDraftPreviewKey = nil
        cachedDraftPreviewImage = nil
    }

    // MARK: - 公开渲染接口

    /// 渲染仅包含底图与启用打码层的图像（带缓存，供预览与导出复用）。
    public func renderRedactedBaseImage(document: CaptureDocument) -> CGImage {
        let baseImage = document.frame.image
        let activeEntries = document.redactions.compactMap { item -> RedactionCacheEntry? in
            guard item.isEnabled, !item.regions.isEmpty else { return nil }
            return RedactionCacheEntry(regions: item.regions, style: item.style)
        }

        // 无启用打码项时直接返回原底图，零额外拷贝。
        guard !activeEntries.isEmpty else {
            return baseImage
        }

        let key = RedactionCacheKey(
            documentID: document.id,
            imageIdentity: ObjectIdentifier(baseImage),
            entries: activeEntries
        )

        if key == cachedRedactionKey, let cached = cachedRedactedImage {
            return cached
        }

        let composited = compositeRedactions(entries: activeEntries, over: baseImage)
        cachedRedactionKey = key
        cachedRedactedImage = composited
        return composited
    }

    /// 基于当前打码底图一次性渲染并缓存整图滤波预览，供拖拽打码时裁切贴合显示。
    public func renderDraftRedactionPreview(
        document: CaptureDocument,
        style: RedactionStyle
    ) -> CGImage {
        let baseImage = renderRedactedBaseImage(document: document)

        // 纯色块由画布直接实色填充即可，无需整图滤波。
        if style == .solidBlock {
            return baseImage
        }

        let key = DraftPreviewCacheKey(
            documentID: document.id,
            baseImageIdentity: ObjectIdentifier(baseImage),
            style: style
        )

        if key == cachedDraftPreviewKey, let cached = cachedDraftPreviewImage {
            return cached
        }

        let previewImage = renderWholeImageFilter(baseImage: baseImage, style: style)
        cachedDraftPreviewKey = key
        cachedDraftPreviewImage = previewImage
        return previewImage
    }

    /// 渲染完整分辨率图像（底图 + 可选启用打码层 + 全部矢量标注），供画布预览与导出使用。
    public func renderFullImage(document: CaptureDocument, includeRedactions: Bool = true) -> CGImage {
        let baseImage = includeRedactions ? renderRedactedBaseImage(document: document) : document.frame.image
        guard !document.annotations.isEmpty else {
            return baseImage
        }

        let width = baseImage.width
        let height = baseImage.height
        let colorSpace = Self.outputColorSpace(for: baseImage)

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            BlinkLog.canvas.error("failed to create bitmap context for full image rendering")
            return baseImage
        }

        context.interpolationQuality = .high
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.draw(baseImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // 翻转到左上原点（PixelRect 规范坐标系）绘制矢量标注。
        context.saveGState()
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        draw(annotations: document.annotations, in: context)
        context.restoreGState()

        guard let rendered = context.makeImage() else {
            BlinkLog.canvas.error("failed to finalize rendered full image")
            return baseImage
        }
        return rendered
    }

    /// 离屏 1× 像素裁切并扁平化导出图像：严格按 `cropRect` 裁切且不保留任何打码前或选区外数据。
    public func renderExportImage(document: CaptureDocument) -> CGImage {
        let fullImage = renderFullImage(document: document)
        let imageBounds = CGRect(x: 0, y: 0, width: fullImage.width, height: fullImage.height)
        let cropBounds = document.cropRect.rect.integral.intersection(imageBounds)

        guard !cropBounds.isNull, cropBounds.width >= 1, cropBounds.height >= 1 else {
            return fullImage
        }

        let targetWidth = Int(cropBounds.width)
        let targetHeight = Int(cropBounds.height)

        guard let cropped = fullImage.cropping(to: cropBounds) else {
            BlinkLog.canvas.error("failed to crop rendered image to cropRect")
            return fullImage
        }

        // 重绘到全新独立位图缓冲区，彻底隔离底图 DataProvider，确保不残留选区外或打码前像素。
        let colorSpace = Self.outputColorSpace(for: fullImage)
        guard let flatContext = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return cropped
        }

        flatContext.interpolationQuality = .high
        flatContext.draw(cropped, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))

        return flatContext.makeImage() ?? cropped
    }

    /// 按指定缩放倍率渲染裁切后的导出图像（默认 1× 原生像素）。
    public func render(document: CaptureDocument, scale: CGFloat = 1.0) -> CGImage {
        let exported = renderExportImage(document: document)
        guard abs(scale - 1.0) > 0.001, scale > 0 else {
            return exported
        }

        let targetWidth = max(1, Int(round(CGFloat(exported.width) * scale)))
        let targetHeight = max(1, Int(round(CGFloat(exported.height) * scale)))
        let colorSpace = Self.outputColorSpace(for: exported)
        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return exported
        }

        context.interpolationQuality = .high
        context.draw(exported, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return context.makeImage() ?? exported
    }

    // MARK: - Core Image 打码合成

    private func compositeRedactions(entries: [RedactionCacheEntry], over baseImage: CGImage) -> CGImage {
        let baseCI = CIImage(cgImage: baseImage)
        let extent = baseCI.extent
        let imageHeight = extent.height
        var currentCI = baseCI

        for entry in entries {
            for region in entry.regions {
                let ciRect = Self.pixelRectToCIRect(region, imageHeight: imageHeight)
                    .integral
                    .intersection(extent)
                guard !ciRect.isNull, ciRect.width >= 1, ciRect.height >= 1 else { continue }

                let patch: CIImage?
                switch entry.style {
                case .solidBlock:
                    let color = CIColor(red: 0.07, green: 0.07, blue: 0.09, alpha: 1.0)
                    let filter = CIFilter(
                        name: "CIConstantColorGenerator",
                        parameters: [kCIInputColorKey: color]
                    )
                    patch = (filter?.outputImage ?? CIImage(color: color)).cropped(to: ciRect)

                case .pixelate:
                    let regionSource = currentCI.cropped(to: ciRect).clampedToExtent()
                    let filter = CIFilter.pixellate()
                    filter.inputImage = regionSource
                    filter.center = CGPoint(x: ciRect.midX, y: ciRect.midY)
                    filter.scale = Float(max(8.0, min(36.0, round(ciRect.height * 0.28))))
                    patch = filter.outputImage?.cropped(to: ciRect)

                case .gaussianBlur:
                    let regionSource = currentCI.cropped(to: ciRect).clampedToExtent()
                    let filter = CIFilter.gaussianBlur()
                    filter.inputImage = regionSource
                    let minSide = min(ciRect.width, ciRect.height)
                    filter.radius = Float(max(8.0, min(30.0, minSide * 0.22)))
                    patch = filter.outputImage?.cropped(to: ciRect)
                }

                if let patch {
                    currentCI = patch.composited(over: currentCI).cropped(to: extent)
                }
            }
        }

        let colorSpace = Self.outputColorSpace(for: baseImage)
        guard let output = ciContext.createCGImage(
            currentCI,
            from: extent,
            format: .RGBA8,
            colorSpace: colorSpace
        ) else {
            BlinkLog.canvas.error("failed to render core image redaction layer")
            return baseImage
        }
        return output
    }

    private func renderWholeImageFilter(baseImage: CGImage, style: RedactionStyle) -> CGImage {
        let baseCI = CIImage(cgImage: baseImage)
        let extent = baseCI.extent
        let clampedSource = baseCI.clampedToExtent()

        let filteredCI: CIImage?
        switch style {
        case .pixelate:
            let filter = CIFilter.pixellate()
            filter.inputImage = clampedSource
            filter.center = CGPoint(x: extent.midX, y: extent.midY)
            let minSide = min(baseImage.width, baseImage.height)
            let adaptiveScale = round(Double(minSide) / 60.0)
            filter.scale = Float(max(12.0, min(36.0, adaptiveScale)))
            filteredCI = filter.outputImage?.cropped(to: extent)

        case .gaussianBlur:
            let filter = CIFilter.gaussianBlur()
            filter.inputImage = clampedSource
            filter.radius = 22.0
            filteredCI = filter.outputImage?.cropped(to: extent)

        case .solidBlock:
            return baseImage
        }

        guard let filteredCI else {
            BlinkLog.canvas.error("failed to create core image filter output for draft redaction preview")
            return baseImage
        }

        let colorSpace = Self.outputColorSpace(for: baseImage)
        guard let output = ciContext.createCGImage(
            filteredCI,
            from: extent,
            format: .RGBA8,
            colorSpace: colorSpace
        ) else {
            BlinkLog.canvas.error("failed to render core image draft redaction preview")
            return baseImage
        }
        return output
    }

    /// 文档左上原点 `PixelRect` → Core Image 左下原点 `CGRect`。
    private static func pixelRectToCIRect(_ pixelRect: PixelRect, imageHeight: CGFloat) -> CGRect {
        let r = pixelRect.rect.standardized
        return CGRect(
            x: r.minX,
            y: imageHeight - r.maxY,
            width: r.width,
            height: r.height
        )
    }

    private static func outputColorSpace(for image: CGImage) -> CGColorSpace {
        if let cs = image.colorSpace, cs.model == .rgb {
            return cs
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    // MARK: - Core Graphics 矢量标注绘制（供导出与实时草稿共用）

    /// 在左上原点像素坐标系 `CGContext` 中绘制全部标注。
    public func draw(annotations: [Annotation], in context: CGContext) {
        for annotation in annotations {
            draw(annotation: annotation, in: context)
        }
    }

    /// 在左上原点像素坐标系 `CGContext` 中绘制单条标注。
    public func draw(annotation: Annotation, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }

        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)

        switch annotation {
        case let .rect(_, bounds, style):
            let r = bounds.rect.standardized
            if let fill = style.fillColor {
                context.setFillColor(fill.cgColor)
                context.fill(r)
            }
            context.setStrokeColor(style.strokeColor.cgColor)
            context.setLineWidth(style.lineWidth)
            context.setLineJoin(.miter)
            context.stroke(r)

        case let .ellipse(_, bounds, style):
            let r = bounds.rect.standardized
            if let fill = style.fillColor {
                context.setFillColor(fill.cgColor)
                context.fillEllipse(in: r)
            }
            context.setStrokeColor(style.strokeColor.cgColor)
            context.setLineWidth(style.lineWidth)
            context.strokeEllipse(in: r)

        case let .arrow(_, start, end, style):
            drawArrow(from: start, to: end, style: style, in: context)

        case let .pen(_, points, style):
            drawPen(points: points, style: style, in: context)

        case let .text(_, origin, content, style):
            drawText(content, at: origin, style: style, in: context)

        case let .counter(_, center, number, style):
            drawCounter(number, at: center, style: style, in: context)
        }
    }

    private func drawArrow(from start: CGPoint, to end: CGPoint, style: AnnotationStyle, in context: CGContext) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)

        context.setFillColor(style.strokeColor.cgColor)
        context.setStrokeColor(style.strokeColor.cgColor)

        guard length >= 0.5 else {
            let r = max(2, style.lineWidth * 0.5)
            context.fillEllipse(in: CGRect(x: start.x - r, y: start.y - r, width: r * 2, height: r * 2))
            return
        }

        let ux = dx / length
        let uy = dy / length
        let perpX = -uy
        let perpY = ux

        let headLength = min(length * 0.48, max(14.0, style.lineWidth * 4.2))
        let headHalfWidth = headLength * 0.42
        let shaftEnd = CGPoint(
            x: end.x - ux * (headLength * 0.72),
            y: end.y - uy * (headLength * 0.72)
        )

        context.setLineWidth(style.lineWidth)
        context.setLineCap(.round)
        context.beginPath()
        context.move(to: start)
        context.addLine(to: shaftEnd)
        context.strokePath()

        let baseCenter = CGPoint(x: end.x - ux * headLength, y: end.y - uy * headLength)
        let leftWing = CGPoint(
            x: baseCenter.x + perpX * headHalfWidth,
            y: baseCenter.y + perpY * headHalfWidth
        )
        let rightWing = CGPoint(
            x: baseCenter.x - perpX * headHalfWidth,
            y: baseCenter.y - perpY * headHalfWidth
        )

        context.beginPath()
        context.move(to: end)
        context.addLine(to: leftWing)
        context.addLine(to: rightWing)
        context.closePath()
        context.fillPath()
    }

    private func drawPen(points: [CGPoint], style: AnnotationStyle, in context: CGContext) {
        guard let first = points.first else { return }

        if points.count == 1 {
            let r = max(1, style.lineWidth * 0.5)
            context.setFillColor(style.strokeColor.cgColor)
            context.fillEllipse(in: CGRect(x: first.x - r, y: first.y - r, width: r * 2, height: r * 2))
            return
        }

        let path = CGMutablePath()
        path.move(to: first)
        if points.count == 2 {
            path.addLine(to: points[1])
        } else {
            for i in 1..<(points.count - 1) {
                let mid = CGPoint(
                    x: (points[i].x + points[i + 1].x) * 0.5,
                    y: (points[i].y + points[i + 1].y) * 0.5
                )
                path.addQuadCurve(to: mid, control: points[i])
            }
            path.addLine(to: points[points.count - 1])
        }

        context.addPath(path)
        context.setStrokeColor(style.strokeColor.cgColor)
        context.setLineWidth(style.lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()
    }

    private func drawText(_ content: String, at origin: CGPoint, style: AnnotationStyle, in context: CGContext) {
        guard !content.isEmpty else { return }

        let font = NSFont.systemFont(ofSize: max(8, style.fontSize), weight: .semibold)
        let textSize = Annotation.measureTextSize(content: content, fontSize: style.fontSize)

        if let fill = style.fillColor {
            let bgRect = CGRect(
                x: origin.x - 8,
                y: origin.y - 4,
                width: textSize.width + 16,
                height: textSize.height + 8
            )
            let bgPath = CGPath(roundedRect: bgRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            context.addPath(bgPath)
            context.setFillColor(fill.cgColor)
            context.fillPath()
        }

        let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext
        defer { NSGraphicsContext.restoreGraphicsState() }

        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: style.strokeColor.nsColor,
        ]

        // 无填充背景时添加轻微对比阴影，确保文字在亮暗截图上均清晰可读。
        if style.fillColor == nil {
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 3
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.shadowColor = style.strokeColor.relativeLuminance > 0.5
                ? NSColor.black.withAlphaComponent(0.75)
                : NSColor.white.withAlphaComponent(0.65)
            attributes[.shadow] = shadow
        }

        (content as NSString).draw(at: origin, withAttributes: attributes)
    }

    private func drawCounter(_ number: Int, at center: CGPoint, style: AnnotationStyle, in context: CGContext) {
        let diameter = Annotation.counterDiameter(fontSize: style.fontSize)
        let radius = diameter * 0.5
        let circleRect = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: diameter,
            height: diameter
        )

        let badgeColor = style.fillColor ?? style.strokeColor
        context.setFillColor(badgeColor.cgColor)
        context.fillEllipse(in: circleRect)

        // 外圈高对比白边增强徽章辨识度。
        let ringWidth = max(2.0, diameter * 0.08)
        context.setStrokeColor(RGBAColor.white.cgColor)
        context.setLineWidth(ringWidth)
        context.strokeEllipse(in: circleRect.insetBy(dx: ringWidth * 0.5, dy: ringWidth * 0.5))

        let text = "\(number)"
        let font = NSFont.monospacedDigitSystemFont(ofSize: diameter * 0.54, weight: .bold)
        let textColor: NSColor = badgeColor.relativeLuminance > 0.72 ? .black : .white
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
        ]
        let textSize = (text as NSString).size(withAttributes: attributes)
        let textOrigin = CGPoint(
            x: center.x - textSize.width * 0.5,
            y: center.y - textSize.height * 0.5
        )

        let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext
        defer { NSGraphicsContext.restoreGraphicsState() }

        (text as NSString).draw(at: textOrigin, withAttributes: attributes)
    }
}
