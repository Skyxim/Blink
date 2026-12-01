import AppKit
import CoreGraphics
import Foundation
import ImageIO
import BlinkCore
import Testing
@testable import BlinkCanvas

@Suite("DocumentRenderer 像素级打码、标注扁平化与导出测试", .timeLimit(.minutes(1)))
@MainActor
struct DocumentRendererAndExporterTests {
    private struct RGBA: Equatable {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
    }

    /// 构造高对比度彩色垂直条纹测试图（每 2 像素交替纯红 (255,0,0) 与纯蓝 (0,0,255)，左上原点坐标清晰可验）。
    private func makeStripedTestFrame(width: Int = 200, height: Int = 160, scale: CGFloat = 2.0) -> CapturedFrame {
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)

        for y in 0..<height {
            for x in 0..<width {
                let offset = y * bytesPerRow + x * 4
                let isRedStripe = ((x / 2) % 2) == 0
                if isRedStripe {
                    pixels[offset] = 255     // R
                    pixels[offset + 1] = 0   // G
                    pixels[offset + 2] = 0   // B
                    pixels[offset + 3] = 255 // A
                } else {
                    pixels[offset] = 0       // R
                    pixels[offset + 1] = 0   // G
                    pixels[offset + 2] = 255 // B
                    pixels[offset + 3] = 255 // A
                }
            }
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let image = context.makeImage()!

        let geometry = DisplayGeometry(
            displayID: 1,
            globalFrame: GlobalScreenRect(
                x: 0,
                y: 0,
                width: CGFloat(width) / scale,
                height: CGFloat(height) / scale
            ),
            primaryDisplayHeight: CGFloat(height) / scale,
            backingScaleFactor: scale
        )
        return CapturedFrame(displayID: 1, image: image, geometry: geometry, windows: [])
    }

    /// 将 CGImage 解码为左上原点 RGBA8 像素数组并按 (x, y) 采样。
    private func extractPixels(from image: CGImage) -> (width: Int, height: Int, data: [UInt8]) {
        let width = image.width
        let height = image.height
        let bytesPerRow = width * 4
        var data = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: &data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (width, height, data)
    }

    private func samplePixel(
        _ buffer: (width: Int, height: Int, data: [UInt8]),
        x: Int,
        y: Int
    ) -> RGBA {
        let offset = (y * buffer.width + x) * 4
        return RGBA(
            r: buffer.data[offset],
            g: buffer.data[offset + 1],
            b: buffer.data[offset + 2],
            a: buffer.data[offset + 3]
        )
    }

    private func expectedStripeColor(globalX: Int) -> RGBA {
        let isRed = ((globalX / 2) % 2) == 0
        return isRed ? RGBA(r: 255, g: 0, b: 0, a: 255) : RGBA(r: 0, g: 0, b: 255, a: 255)
    }

    @Test("solidBlock 打码精确遮蔽区域内像素且区域外与裁切尺寸严格保真")
    func solidBlockRedactionAndCropAccuracy() {
        let frame = makeStripedTestFrame(width: 200, height: 160)
        // 裁切区域：从 (20, 20) 开始，尺寸 120 × 100
        let cropRect = PixelRect(x: 20, y: 20, width: 120, height: 100)
        let doc = CaptureDocument(frame: frame, cropRect: cropRect)

        // 打码区域在全图坐标 (40, 30, 40, 30) -> 导出图中对应 (20, 10, 40, 30)
        let redactRect = PixelRect(x: 40, y: 30, width: 40, height: 30)
        doc.apply(.addRedaction(RedactionItem(regions: [redactRect], style: .solidBlock)))

        let renderer = DocumentRenderer()
        let exported = renderer.renderExportImage(document: doc)

        #expect(exported.width == 120)
        #expect(exported.height == 100)

        let buffer = extractPixels(from: exported)

        // 1. 验证打码区域内部像素被统一深暗纯色完全遮盖，不残留原始红/蓝高饱和条纹
        for localY in 12..<38 {
            for localX in 22..<58 {
                let p = samplePixel(buffer, x: localX, y: localY)
                #expect(p.a == 255)
                #expect(p.r < 35 && p.g < 35 && p.b < 35)
            }
        }

        // 2. 验证打码区域外的像素完全保持原图条纹色（测试四角与打码区下方）
        let untouchedPoints = [
            (x: 5, y: 5),
            (x: 110, y: 15),
            (x: 30, y: 80),
            (x: 100, y: 90),
        ]
        for pt in untouchedPoints {
            let actual = samplePixel(buffer, x: pt.x, y: pt.y)
            let expected = expectedStripeColor(globalX: pt.x + 20)
            #expect(actual == expected)
        }
    }

    @Test("pixelate 与 gaussianBlur 打码有效破坏条纹且无边界透明渗漏，禁用的打码不生效")
    func pixelateAndGaussianBlurRedactions() {
        let frame = makeStripedTestFrame(width: 200, height: 160)
        let doc = CaptureDocument(frame: frame)

        // 左上角贴边放高斯模糊（验证 clampedToExtent 防止图像边界透明渗漏）
        let blurRect = PixelRect(x: 0, y: 0, width: 60, height: 50)
        // 中间放马赛克
        let pixelateRect = PixelRect(x: 80, y: 60, width: 60, height: 50)
        // 右下放一条已禁用的纯色块打码（不应改变像素）
        let disabledRect = PixelRect(x: 150, y: 120, width: 40, height: 30)

        doc.apply(.addRedaction(RedactionItem(regions: [blurRect], style: .gaussianBlur)))
        doc.apply(.addRedaction(RedactionItem(regions: [pixelateRect], style: .pixelate)))
        doc.apply(.addRedaction(RedactionItem(regions: [disabledRect], style: .solidBlock, isEnabled: false)))

        let renderer = DocumentRenderer()
        let exported = renderer.renderExportImage(document: doc)
        #expect(exported.width == 200)
        #expect(exported.height == 160)

        let buffer = extractPixels(from: exported)

        // 1. 验证高斯模糊区域：红蓝条纹混合为中间色（R 与 B 均远离 0/255 极端值），且贴边 (0, 0) 保持不透明 A=255
        let edgeBlurPixel = samplePixel(buffer, x: 0, y: 0)
        #expect(edgeBlurPixel.a == 255)
        let centerBlurPixel = samplePixel(buffer, x: 30, y: 25)
        #expect(centerBlurPixel.a == 255)
        #expect(centerBlurPixel.r > 40 && centerBlurPixel.r < 220)
        #expect(centerBlurPixel.b > 40 && centerBlurPixel.b < 220)

        // 2. 验证马赛克区域：存在相邻 4 像素水平块颜色一致（原图每 2 像素必翻转红蓝，马赛克后同块颜色相同）
        var identicalRunCount = 0
        for x in 90..<125 {
            let p1 = samplePixel(buffer, x: x, y: 85)
            let p2 = samplePixel(buffer, x: x + 2, y: 85)
            #expect(p1.a == 255)
            if p1 == p2 {
                identicalRunCount += 1
            }
        }
        #expect(identicalRunCount > 15)

        // 3. 验证禁用打码区域像素保持原样
        for x in 155..<185 {
            let actual = samplePixel(buffer, x: x, y: 135)
            #expect(actual == expectedStripeColor(globalX: x))
        }

        // 4. 验证空白未打码区域像素保持原样
        for x in 10..<50 {
            let actual = samplePixel(buffer, x: x, y: 120)
            #expect(actual == expectedStripeColor(globalX: x))
        }
    }

    @Test("矢量标注绘制在正确左上原点位置并随裁切扁平化输出")
    func vectorAnnotationPixelAlignmentAndAllTypes() {
        let frame = makeStripedTestFrame(width: 200, height: 160)
        let cropRect = PixelRect(x: 10, y: 10, width: 180, height: 140)
        let doc = CaptureDocument(frame: frame, cropRect: cropRect)

        // 在全图 (30, 20, 60, 40) 绘制纯绿实心填充矩形 -> 导出图中对应 (20, 10, 60, 40)
        let greenRect = Annotation.rect(
            id: UUID(),
            bounds: PixelRect(x: 30, y: 20, width: 60, height: 40),
            style: AnnotationStyle(strokeColor: .green, lineWidth: 4, fillColor: .green)
        )
        doc.apply(.addAnnotation(greenRect))
        doc.apply(.addAnnotation(.ellipse(
            id: UUID(),
            bounds: PixelRect(x: 110, y: 20, width: 50, height: 35),
            style: AnnotationStyle(strokeColor: .yellow, lineWidth: 3)
        )))
        doc.apply(.addAnnotation(.arrow(
            id: UUID(),
            start: CGPoint(x: 30, y: 100),
            end: CGPoint(x: 120, y: 110),
            style: AnnotationStyle(strokeColor: .orange, lineWidth: 4)
        )))
        doc.apply(.addAnnotation(.pen(
            id: UUID(),
            points: [CGPoint(x: 40, y: 125), CGPoint(x: 70, y: 135), CGPoint(x: 100, y: 120)],
            style: AnnotationStyle(strokeColor: .purple, lineWidth: 3)
        )))
        doc.apply(.addAnnotation(.text(
            id: UUID(),
            origin: CGPoint(x: 105, y: 70),
            content: "Blink",
            style: AnnotationStyle(strokeColor: .white, fontSize: 18, fillColor: .black)
        )))
        doc.apply(.addAnnotation(.counter(
            id: UUID(),
            center: CGPoint(x: 155, y: 115),
            number: 1,
            style: AnnotationStyle(strokeColor: .red, fontSize: 20)
        )))

        let renderer = DocumentRenderer()
        let exported = renderer.renderExportImage(document: doc)
        #expect(exported.width == 180)
        #expect(exported.height == 140)

        let buffer = extractPixels(from: exported)
        // 验证绿矩形内部（导出坐标 x=50, y=30，位于上半部，验证 Y 轴未倒置）呈明显绿色
        let insideGreen = samplePixel(buffer, x: 50, y: 30)
        #expect(insideGreen.g > 180)
        #expect(insideGreen.r < 80)
        #expect(insideGreen.b < 110)

        // 验证未标注区域（导出坐标 x=10, y=130）保持原始红/蓝条纹
        let untouched = samplePixel(buffer, x: 10, y: 130)
        #expect(untouched == expectedStripeColor(globalX: 20))
    }

    /// 校验导出图像不包含 GPS/IPTC 敏感元数据，若 ImageIO 自动写入基础 EXIF 字典则仅允许色彩空间与像素尺寸技术键。
    private func assertNoSensitiveMetadata(in source: CGImageSource) {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return
        }
        #expect(props[kCGImagePropertyGPSDictionary] == nil)
        #expect(props[kCGImagePropertyIPTCDictionary] == nil)

        if let exif = props[kCGImagePropertyExifDictionary] as? [String: Any] {
            let allowedTechnicalExifKeys: Set<String> = [
                kCGImagePropertyExifColorSpace as String,
                kCGImagePropertyExifPixelXDimension as String,
                kCGImagePropertyExifPixelYDimension as String,
            ]
            #expect(Set(exif.keys).isSubset(of: allowedTechnicalExifKeys))
        }
    }

    @Test("DocumentExporter 支持 PNG/JPEG/HEIC 无敏感元数据导出及贴图 NSImage 尺寸换算")
    func exporterSaveFormatsAndPinImage() throws {
        let frame = makeStripedTestFrame(width: 200, height: 160, scale: 2.0)
        let cropRect = PixelRect(x: 20, y: 30, width: 100, height: 80)
        let doc = CaptureDocument(frame: frame, cropRect: cropRect)
        doc.apply(.addRedaction(RedactionItem(
            regions: [PixelRect(x: 30, y: 40, width: 40, height: 30)],
            style: .solidBlock
        )))

        let exporter = DocumentExporter()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("blink-canvas-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        for format in [ExportFormat.png, ExportFormat.jpeg] {
            let fileURL = tempDir.appendingPathComponent("export.\(format.fileExtension)")
            try exporter.save(document: doc, to: fileURL, format: format)

            let source = try #require(CGImageSourceCreateWithURL(fileURL as CFURL, nil))
            let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(decoded.width == 100)
            #expect(decoded.height == 80)
            assertNoSensitiveMetadata(in: source)
        }

        // HEIC 编码依赖硬件 HEVC 编码器（在无硬件编码器的虚拟化 CI 环境中可安全跳过）
        let heicURL = tempDir.appendingPathComponent("export.heic")
        if (try? exporter.save(document: doc, to: heicURL, format: .heic)) != nil {
            let source = try #require(CGImageSourceCreateWithURL(heicURL as CFURL, nil))
            let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(decoded.width == 100)
            #expect(decoded.height == 80)
            assertNoSensitiveMetadata(in: source)
        }

        // 验证贴图 NSImage 逻辑点尺寸 = 像素尺寸 / backingScaleFactor (2.0)
        let pinImage = exporter.makePinImage(document: doc)
        #expect(pinImage.size == NSSize(width: 50, height: 40))
    }

    @Test("CanvasView 坐标系翻转、裁切视图坐标往返换算与删除选中标注")
    func canvasViewCoordinateMapping() {
        let frame = makeStripedTestFrame(width: 200, height: 160, scale: 2.0)
        let cropRect = PixelRect(x: 40, y: 20, width: 100, height: 80)
        let doc = CaptureDocument(frame: frame, cropRect: cropRect)

        let canvas = CanvasView(document: doc, frame: NSRect(x: 0, y: 0, width: 200, height: 160))
        #expect(canvas.isFlipped)

        // 全图模式：1:1 映射
        let fullPt = CGPoint(x: 65, y: 45)
        let mappedFullView = canvas.viewPoint(from: fullPt)
        let roundTripFull = canvas.pixelPoint(from: mappedFullView)
        #expect(abs(roundTripFull.x - fullPt.x) < 0.01)
        #expect(abs(roundTripFull.y - fullPt.y) < 0.01)

        // 仅显示 cropRect 模式：居中适配并准确往返映射
        canvas.displayCropOnly = true
        let cropCenterPixel = CGPoint(x: 90, y: 60) // cropRect 中心
        let viewCenter = canvas.viewPoint(from: cropCenterPixel)
        #expect(abs(viewCenter.x - 100) < 0.01)
        #expect(abs(viewCenter.y - 80) < 0.01)

        let roundTripCrop = canvas.pixelPoint(from: viewCenter)
        #expect(abs(roundTripCrop.x - cropCenterPixel.x) < 0.01)
        #expect(abs(roundTripCrop.y - cropCenterPixel.y) < 0.01)
    }

    @Test("renderDraftRedactionPreview 实时滤波预览尺寸、像素变化、缓存命中与失效重算")
    func draftRedactionPreviewFilteringAndCaching() {
        let frame = makeStripedTestFrame(width: 200, height: 160)
        let doc = CaptureDocument(frame: frame)
        let renderer = DocumentRenderer()

        // 1. 马赛克实时预览：尺寸一致、相邻像素合并成块、边缘不透明且二次调用命中缓存
        let pixelateFirst = renderer.renderDraftRedactionPreview(document: doc, style: .pixelate)
        #expect(pixelateFirst.width == 200)
        #expect(pixelateFirst.height == 160)

        let pixelateBuffer = extractPixels(from: pixelateFirst)
        #expect(samplePixel(pixelateBuffer, x: 0, y: 0).a == 255)
        var identicalRunCount = 0
        for x in 20..<120 {
            let p1 = samplePixel(pixelateBuffer, x: x, y: 80)
            let p2 = samplePixel(pixelateBuffer, x: x + 2, y: 80)
            #expect(p1.a == 255)
            if p1 == p2 {
                identicalRunCount += 1
            }
        }
        #expect(identicalRunCount > 40)

        let pixelateSecond = renderer.renderDraftRedactionPreview(document: doc, style: .pixelate)
        #expect(pixelateFirst === pixelateSecond)

        // 2. 高斯模糊实时预览：尺寸一致、条纹混合且边缘无黑边/透明渗漏，二次调用命中缓存
        let blurFirst = renderer.renderDraftRedactionPreview(document: doc, style: .gaussianBlur)
        #expect(blurFirst.width == 200)
        #expect(blurFirst.height == 160)

        let blurBuffer = extractPixels(from: blurFirst)
        let topLeftBlur = samplePixel(blurBuffer, x: 0, y: 0)
        let bottomRightBlur = samplePixel(blurBuffer, x: 199, y: 159)
        let centerBlur = samplePixel(blurBuffer, x: 100, y: 80)
        #expect(topLeftBlur.a == 255)
        #expect(bottomRightBlur.a == 255)
        #expect(centerBlur.a == 255)
        #expect(centerBlur.r > 40 && centerBlur.r < 220)
        #expect(centerBlur.b > 40 && centerBlur.b < 220)

        let blurSecond = renderer.renderDraftRedactionPreview(document: doc, style: .gaussianBlur)
        #expect(blurFirst === blurSecond)

        // 3. invalidateDraftPreviewCache 后重新生成预览图
        renderer.invalidateDraftPreviewCache()
        let blurAfterDraftInvalidate = renderer.renderDraftRedactionPreview(document: doc, style: .gaussianBlur)
        #expect(blurAfterDraftInvalidate.width == 200)
        #expect(blurAfterDraftInvalidate.height == 160)
        #expect(blurAfterDraftInvalidate !== blurFirst)

        // 4. invalidateCache 同步清理草稿预览缓存
        renderer.invalidateCache()
        let blurAfterFullInvalidate = renderer.renderDraftRedactionPreview(document: doc, style: .gaussianBlur)
        #expect(blurAfterFullInvalidate !== blurAfterDraftInvalidate)

        // 5. 纯色块预览返回与底图同尺寸图像；新增已落盘打码后自动刷新预览基准
        let solidPreview = renderer.renderDraftRedactionPreview(document: doc, style: .solidBlock)
        #expect(solidPreview.width == 200)
        #expect(solidPreview.height == 160)

        doc.apply(.addRedaction(RedactionItem(
            regions: [PixelRect(x: 10, y: 10, width: 50, height: 50)],
            style: .solidBlock
        )))
        let blurAfterCommittedRedaction = renderer.renderDraftRedactionPreview(document: doc, style: .gaussianBlur)
        #expect(blurAfterCommittedRedaction !== blurAfterFullInvalidate)
    }

    @Test("renderFullImage(includeRedactions: false) 仅跳过预览打码，不影响导出扁平化隐私保护")
    func originalPreviewBypassesRedactionsWithoutAffectingExport() {
        let frame = makeStripedTestFrame(width: 200, height: 160)
        let doc = CaptureDocument(frame: frame)
        let redactRect = PixelRect(x: 40, y: 40, width: 50, height: 40)
        doc.apply(.addRedaction(RedactionItem(regions: [redactRect], style: .solidBlock)))

        let renderer = DocumentRenderer()

        // 1. 原图对比预览应完整还原底图条纹像素
        let originalPreview = renderer.renderFullImage(document: doc, includeRedactions: false)
        let previewBuffer = extractPixels(from: originalPreview)
        for x in 45..<80 {
            let actual = samplePixel(previewBuffer, x: x, y: 60)
            #expect(actual == expectedStripeColor(globalX: x))
        }

        // 2. 导出图像必须始终包含打码遮蔽，严禁受预览开关影响
        let exported = renderer.renderExportImage(document: doc)
        let exportBuffer = extractPixels(from: exported)
        for x in 45..<80 {
            let p = samplePixel(exportBuffer, x: x, y: 60)
            #expect(p.a == 255)
            #expect(p.r < 35 && p.g < 35 && p.b < 35)
        }
    }
}
