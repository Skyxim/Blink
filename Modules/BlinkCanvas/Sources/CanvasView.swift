import AppKit
import CoreGraphics
import Foundation
import BlinkCore

/// AppKit 矢量标注与打码交互画布，同时服务于全屏定格遮罩内快捷标注与辅助窗口缩放编辑。
@MainActor
public final class CanvasView: NSView, NSTextFieldDelegate {
    /// 共享文档模型（macOS 26 AppKit 在 `draw(_:)` 中自动追踪 `@Observable` 变更）。
    public var document: CaptureDocument {
        didSet {
            guard oldValue !== document else { return }
            cancelPendingTextEdit()
            dragState = nil
            ocrSelection = nil
            ocrDragAnchor = nil
            renderer.invalidateDraftPreviewCache()
            selectedAnnotationID = nil
            needsDisplay = true
        }
    }

    public let renderer: DocumentRenderer

    /// 当前激活的工具。
    public var activeTool: CanvasTool = .select {
        didSet {
            guard oldValue != activeTool else { return }
            if oldValue == .text {
                commitPendingTextEdit()
            }
            if activeTool != .select {
                selectedAnnotationID = nil
                ocrSelection = nil
                ocrDragAnchor = nil
            }
            dragState = nil
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }
    }

    /// 当前新建标注的默认样式。
    public var currentStyle: AnnotationStyle = .default

    /// 是否仅显示并自适应裁切区域（辅助窗口为 `true`，全屏遮罩为 `false`）。
    public var displayCropOnly: Bool = false {
        didSet {
            guard oldValue != displayCropOnly else { return }
            needsDisplay = true
        }
    }

    /// 是否显示可交互的打码建议虚线框与悬停高亮。
    public var showsRedactionOverlays: Bool = true {
        didSet {
            guard oldValue != showsRedactionOverlays else { return }
            needsDisplay = true
        }
    }

    /// 是否临时隐藏打码效果以对比原图（仅影响屏幕预览，不改动文档数据与导出结果）。
    public var previewsOriginalWithoutRedactions: Bool = false {
        didSet {
            guard oldValue != previewsOriginalWithoutRedactions else { return }
            needsDisplay = true
        }
    }

    /// 辅助窗口下的附加缩放倍率（`1.0` 表示完整适配当前视图）。
    public var zoomScale: CGFloat = 1.0 {
        didSet {
            let clamped = min(max(zoomScale, 0.25), 8.0)
            if clamped != zoomScale {
                zoomScale = clamped
                return
            }
            if oldValue != zoomScale {
                needsDisplay = true
            }
        }
    }

    /// 当前选中的标注标识（仅 `.select` 模式有效）。
    public private(set) var selectedAnnotationID: UUID? {
        didSet {
            guard oldValue != selectedAnnotationID else { return }
            onSelectionChanged?(selectedAnnotationID)
            needsDisplay = true
        }
    }

    /// 选中状态变化回调，供宿主工具栏同步。
    public var onSelectionChanged: ((UUID?) -> Void)?

    /// 文档发生交互编辑后的通知回调。
    public var onDocumentEdited: (() -> Void)?

    // MARK: - 内部交互状态

    private enum DragState {
        case shape(tool: CanvasTool, startPixel: CGPoint, currentPixel: CGPoint)
        case pen(points: [CGPoint])
        case redaction(style: RedactionStyle, startPixel: CGPoint, currentPixel: CGPoint)
        case movingAnnotation(original: Annotation, startPixel: CGPoint, currentPixel: CGPoint)
    }

    private var dragState: DragState? {
        didSet {
            // 结束或取消拖拽时立即释放整图草稿预览缓存，避免占用显存与内存。
            if dragState == nil, oldValue != nil {
                renderer.invalidateDraftPreviewCache()
            }
        }
    }
    private var activeTextField: NSTextField?
    private var activeTextOriginPixel: CGPoint?
    private var isCancellingTextEdit = false
    private var ocrSelection: (lineID: Int, lower: Int, upper: Int)?
    private var ocrDragAnchor: (lineID: Int, offset: Int)?

    /// 当前选中的 OCR 文本，供 Cmd+C 与上层按钮复制。
    public var selectedOCRText: String {
        guard let ocrSelection,
              let line = document.ocrTextLines.first(where: { $0.id == ocrSelection.lineID })
        else { return "" }
        let nsText = line.text as NSString
        let lower = min(max(ocrSelection.lower, 0), nsText.length)
        let upper = min(max(ocrSelection.upper, lower), nsText.length)
        return nsText.substring(with: NSRange(location: lower, length: upper - lower))
    }

    /// 截图 OCR 模式独立于标注工具；识别等待期间也保留文字选择光标。
    public var isOCRSelectionEnabled = false {
        didSet { refreshOCRSelection() }
    }

    /// 全屏截图边缘由宿主负责缩放，辅助窗口无需留边。
    public var cursorRectInset: CGFloat = 0 {
        didSet { window?.invalidateCursorRects(for: self) }
    }

    public var isSelectingOCRText: Bool {
        activeTool == .select && (isOCRSelectionEnabled || !document.ocrTextLines.isEmpty)
    }

    public func refreshOCRSelection() {
        ocrSelection = nil
        ocrDragAnchor = nil
        if isSelectingOCRText { selectedAnnotationID = nil }
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    /// 是否已有 OCR 文本层或正在显示的文本选区。
    public var hasOCRTextLines: Bool {
        !document.ocrTextLines.isEmpty || ocrSelection != nil
    }

    // MARK: - 初始化

    public init(
        document: CaptureDocument,
        renderer: DocumentRenderer = DocumentRenderer(),
        frame frameRect: NSRect = .zero
    ) {
        self.document = document
        self.renderer = renderer
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 与文档左上原点 `PixelRect` 坐标系保持一致。
    public override var isFlipped: Bool { true }

    public override var acceptsFirstResponder: Bool { true }

    public override var undoManager: UndoManager? {
        document.undoManager
    }

    // MARK: - 坐标映射

    /// 当前画布展示的源像素矩形（全图或 `cropRect`）。
    public var displayedPixelRect: CGRect {
        let fullRect = document.frame.fullPixelRect.rect
        guard displayCropOnly else { return fullRect }
        let cropped = document.cropRect.rect.intersection(fullRect)
        return (cropped.isNull || cropped.width < 1 || cropped.height < 1) ? fullRect : cropped
    }

    /// 源图像在当前视图坐标系中的展示区域（保持宽高比居中）。
    public var imageDisplayRect: CGRect {
        let sourceSize = displayedPixelRect.size
        guard sourceSize.width > 0, sourceSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return .zero
        }

        let fitScale = min(bounds.width / sourceSize.width, bounds.height / sourceSize.height)
        let effectiveScale = displayCropOnly ? fitScale * zoomScale : fitScale
        let width = sourceSize.width * effectiveScale
        let height = sourceSize.height * effectiveScale
        return CGRect(
            x: (bounds.width - width) * 0.5,
            y: (bounds.height - height) * 0.5,
            width: width,
            height: height
        )
    }

    /// 视图坐标点 → 文档规范像素坐标点。
    public func pixelPoint(from viewPoint: CGPoint) -> CGPoint {
        let displayRect = imageDisplayRect
        let sourceRect = displayedPixelRect
        guard displayRect.width > 0, displayRect.height > 0 else { return .zero }

        let nx = (viewPoint.x - displayRect.minX) / displayRect.width
        let ny = (viewPoint.y - displayRect.minY) / displayRect.height
        return CGPoint(
            x: sourceRect.minX + nx * sourceRect.width,
            y: sourceRect.minY + ny * sourceRect.height
        )
    }

    /// 文档规范像素坐标点 → 视图坐标点。
    public func viewPoint(from pixelPoint: CGPoint) -> CGPoint {
        let displayRect = imageDisplayRect
        let sourceRect = displayedPixelRect
        guard sourceRect.width > 0, sourceRect.height > 0 else { return .zero }

        let nx = (pixelPoint.x - sourceRect.minX) / sourceRect.width
        let ny = (pixelPoint.y - sourceRect.minY) / sourceRect.height
        return CGPoint(
            x: displayRect.minX + nx * displayRect.width,
            y: displayRect.minY + ny * displayRect.height
        )
    }

    /// 文档规范像素矩形 → 视图坐标系矩形。
    public func viewRect(from pixelRect: PixelRect) -> CGRect {
        let r = pixelRect.rect.standardized
        let topLeft = viewPoint(from: CGPoint(x: r.minX, y: r.minY))
        let bottomRight = viewPoint(from: CGPoint(x: r.maxX, y: r.maxY))
        return CGRect(
            x: topLeft.x,
            y: topLeft.y,
            width: bottomRight.x - topLeft.x,
            height: bottomRight.y - topLeft.y
        )
    }

    /// 视图坐标系矩形 → 文档规范像素矩形。
    public func pixelRect(from viewRect: CGRect) -> PixelRect {
        let r = viewRect.standardized
        let topLeft = pixelPoint(from: CGPoint(x: r.minX, y: r.minY))
        let bottomRight = pixelPoint(from: CGPoint(x: r.maxX, y: r.maxY))
        return PixelRect(
            x: topLeft.x,
            y: topLeft.y,
            width: bottomRight.x - topLeft.x,
            height: bottomRight.y - topLeft.y
        )
    }

    private var pixelsPerViewPoint: CGFloat {
        let displayRect = imageDisplayRect
        let sourceRect = displayedPixelRect
        guard displayRect.width > 0 else { return 1.0 }
        return sourceRect.width / displayRect.width
    }

    // MARK: - 公开编辑辅助

    /// 删除当前选中的标注（记入撤销栈）。
    public func deleteSelectedAnnotation() {
        guard let selectedID = selectedAnnotationID else { return }
        document.apply(.removeAnnotation(selectedID))
        selectedAnnotationID = nil
        onDocumentEdited?()
        needsDisplay = true
    }

    /// 提交正在编辑的内联文字标注。
    public func commitPendingTextEdit() {
        guard let textField = activeTextField, let origin = activeTextOriginPixel else { return }
        let content = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        tearDownTextField()
        if !content.isEmpty {
            let annotation = Annotation.text(
                id: UUID(),
                origin: origin,
                content: content,
                style: currentStyle
            )
            document.apply(.addAnnotation(annotation))
            onDocumentEdited?()
        }
        needsDisplay = true
    }

    /// 取消正在编辑的内联文字标注且不写入文档。
    public func cancelPendingTextEdit() {
        guard activeTextField != nil else { return }
        isCancellingTextEdit = true
        tearDownTextField()
        isCancellingTextEdit = false
        needsDisplay = true
    }

    // MARK: - 绘制

    public override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        // 读取文档关键可观察状态以注册 Observation 失效追踪。
        let _ = document.cropRect
        let annotations = document.annotations
        let redactions = document.redactions
        let ocrTextLines = document.ocrTextLines
        let highlightedID = document.highlightedSuggestionID

        if displayCropOnly {
            NSColor.windowBackgroundColor.setFill()
            dirtyRect.fill()
        }

        let displayRect = imageDisplayRect
        let sourceRect = displayedPixelRect
        guard !displayRect.isEmpty, !sourceRect.isEmpty else { return }

        // 1. 绘制经过打码（或原图对比模式）与矢量标注合成的文档图像。
        let fullImage = renderer.renderFullImage(
            document: document,
            includeRedactions: !previewsOriginalWithoutRedactions
        )
        let imageToDraw: CGImage
        if displayCropOnly, let cropped = fullImage.cropping(to: sourceRect.integral) {
            imageToDraw = cropped
        } else {
            imageToDraw = fullImage
        }

        context.saveGState()
        context.interpolationQuality = .high
        context.translateBy(x: 0, y: displayRect.minY + displayRect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(imageToDraw, in: displayRect)
        context.restoreGState()

        // 2. 绘制拖拽中的实时草稿预览。
        drawActiveDraft(in: context, displayRect: displayRect, sourceRect: sourceRect)

        // 3. 绘制打码建议叠加框与悬停高亮。
        if showsRedactionOverlays {
            drawRedactionOverlays(
                redactions: redactions,
                highlightedSuggestionID: highlightedID,
                in: context,
                clipRect: displayRect
            )
        }

        // OCR 文本直接覆盖在原始像素位置，保留截图的视觉上下文。
        if !ocrTextLines.isEmpty, activeTool == .select {
            drawOCRTextOverlay(ocrTextLines, in: context, clipRect: displayRect)
        }

        // 4. 绘制当前选中标注的选框。
        if let selectedID = selectedAnnotationID,
           let selected = annotations.first(where: { $0.id == selectedID }) {
            drawSelectionOverlay(for: selected, in: context)
        }
    }

    private func drawActiveDraft(in context: CGContext, displayRect: CGRect, sourceRect: CGRect) {
        guard let dragState else { return }

        let scaleX = displayRect.width / sourceRect.width
        let scaleY = displayRect.height / sourceRect.height

        switch dragState {
        case let .shape(tool, startPixel, currentPixel):
            guard let draft = makeDraftShapeAnnotation(tool: tool, start: startPixel, current: currentPixel) else {
                return
            }
            context.saveGState()
            context.clip(to: displayRect)
            context.translateBy(x: displayRect.minX, y: displayRect.minY)
            context.scaleBy(x: scaleX, y: scaleY)
            context.translateBy(x: -sourceRect.minX, y: -sourceRect.minY)
            renderer.draw(annotation: draft, in: context)
            context.restoreGState()

        case let .pen(points):
            let draft = Annotation.pen(id: UUID(), points: points, style: currentStyle)
            context.saveGState()
            context.clip(to: displayRect)
            context.translateBy(x: displayRect.minX, y: displayRect.minY)
            context.scaleBy(x: scaleX, y: scaleY)
            context.translateBy(x: -sourceRect.minX, y: -sourceRect.minY)
            renderer.draw(annotation: draft, in: context)
            context.restoreGState()

        case let .redaction(style, startPixel, currentPixel):
            let rawPixelRect = Self.normalizedPixelRect(from: startPixel, to: currentPixel).rect
            let clippedPixelRect = rawPixelRect.intersection(sourceRect)
            guard !clippedPixelRect.isNull, clippedPixelRect.width >= 1, clippedPixelRect.height >= 1 else {
                return
            }

            let previewRect = viewRect(from: PixelRect(clippedPixelRect))
            guard previewRect.width >= 1, previewRect.height >= 1 else {
                return
            }

            context.saveGState()
            context.clip(to: displayRect)

            switch style {
            case .solidBlock:
                context.setFillColor(NSColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 1.0).cgColor)
                context.fill(previewRect)

            case .pixelate, .gaussianBlur:
                let filteredFullImage = renderer.renderDraftRedactionPreview(document: document, style: style)
                let previewImageToDraw: CGImage
                if displayCropOnly, let cropped = filteredFullImage.cropping(to: sourceRect.integral) {
                    previewImageToDraw = cropped
                } else {
                    previewImageToDraw = filteredFullImage
                }

                context.saveGState()
                context.clip(to: previewRect)
                context.interpolationQuality = .high
                context.translateBy(x: 0, y: displayRect.minY + displayRect.maxY)
                context.scaleBy(x: 1, y: -1)
                context.draw(previewImageToDraw, in: displayRect)
                context.restoreGState()
            }

            // 绘制双层细对比虚线框（暗底 1.5pt + 亮面 1.0pt），确保在亮暗背景上清晰界定打码选区。
            let dashLengths: [CGFloat] = [5, 3]
            context.setStrokeColor(NSColor.black.withAlphaComponent(0.65).cgColor)
            context.setLineWidth(1.5)
            context.setLineDash(phase: 0, lengths: dashLengths)
            context.stroke(previewRect)

            context.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
            context.setLineWidth(1.0)
            context.setLineDash(phase: 0, lengths: dashLengths)
            context.stroke(previewRect)

            context.restoreGState()

        case let .movingAnnotation(original, startPixel, currentPixel):
            let delta = CGPoint(x: currentPixel.x - startPixel.x, y: currentPixel.y - startPixel.y)
            let moved = original.translated(by: delta)
            context.saveGState()
            context.clip(to: displayRect)
            context.translateBy(x: displayRect.minX, y: displayRect.minY)
            context.scaleBy(x: scaleX, y: scaleY)
            context.translateBy(x: -sourceRect.minX, y: -sourceRect.minY)
            context.setAlpha(0.75)
            renderer.draw(annotation: moved, in: context)
            context.restoreGState()
        }
    }

    private func drawRedactionOverlays(
        redactions: [RedactionItem],
        highlightedSuggestionID: SuggestionID?,
        in context: CGContext,
        clipRect: CGRect
    ) {
        context.saveGState()
        context.clip(to: clipRect)
        defer { context.restoreGState() }

        for item in redactions {
            let isHighlighted = item.suggestionID != nil && item.suggestionID == highlightedSuggestionID

            for region in item.regions {
                let rect = viewRect(from: region)
                guard rect.width >= 1, rect.height >= 1 else { continue }

                if isHighlighted {
                    context.saveGState()
                    context.setFillColor(NSColor.systemOrange.withAlphaComponent(0.22).cgColor)
                    context.fill(rect)
                    context.setStrokeColor(NSColor.systemOrange.cgColor)
                    context.setLineWidth(2.5)
                    context.setLineDash(phase: 0, lengths: [])
                    context.stroke(rect)
                    context.restoreGState()
                } else if item.isEnabled {
                    context.saveGState()
                    context.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor)
                    context.setLineWidth(1.2)
                    context.setLineDash(phase: 0, lengths: [4, 3])
                    context.stroke(rect)
                    context.restoreGState()
                } else {
                    context.saveGState()
                    context.setFillColor(NSColor.systemGray.withAlphaComponent(0.10).cgColor)
                    context.fill(rect)
                    context.setStrokeColor(NSColor.secondaryLabelColor.withAlphaComponent(0.6).cgColor)
                    context.setLineWidth(1.0)
                    context.setLineDash(phase: 0, lengths: [3, 3])
                    context.stroke(rect)
                    context.restoreGState()
                }
            }
        }
    }

    private func drawSelectionOverlay(for annotation: Annotation, in context: CGContext) {
        let rect = viewRect(from: annotation.boundingRect)
        context.saveGState()
        defer { context.restoreGState() }

        context.setStrokeColor(NSColor.controlAccentColor.cgColor)
        context.setLineWidth(1.5)
        context.setLineDash(phase: 0, lengths: [4, 2])
        context.stroke(rect)

        // 绘制四角选中控制点。
        context.setLineDash(phase: 0, lengths: [])
        let handleSize: CGFloat = 6
        let corners = [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.maxY),
        ]
        for corner in corners {
            let handleRect = CGRect(
                x: corner.x - handleSize * 0.5,
                y: corner.y - handleSize * 0.5,
                width: handleSize,
                height: handleSize
            )
            context.setFillColor(NSColor.white.cgColor)
            context.fill(handleRect)
            context.setStrokeColor(NSColor.controlAccentColor.cgColor)
            context.setLineWidth(1.2)
            context.stroke(handleRect)
        }
    }

    /// 绘制 OCR 文本层：文字按原识别行坐标定位，选中态使用半透明系统强调色。
    private func drawOCRTextOverlay(
        _ lines: [OCRTextOverlayLine],
        in context: CGContext,
        clipRect: CGRect
    ) {
        context.saveGState()
        context.clip(to: clipRect)
        defer { context.restoreGState() }

        let scale = imageDisplayRect.width / max(displayedPixelRect.width, 1)
        for line in lines {
            let rect = viewRect(from: line.pixelRect).insetBy(dx: 1, dy: 1)
            guard rect.width >= 2, rect.height >= 2, !line.text.isEmpty else { continue }

            let fontSize = max(9, min(rect.height * 0.76, 22))
            let font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byClipping
            let baseAttributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor(srgbRed: 0.08, green: 0.08, blue: 0.1, alpha: 0.92),
                .paragraphStyle: paragraph,
            ]

            // 选区内的深色半透明底仅增强可读性，不改变原图像素或导出结果。
            let backdrop = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
            NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.68).setFill()
            backdrop.fill()

            if let selection = ocrSelection, selection.lineID == line.id {
                let lower = min(max(selection.lower, 0), (line.text as NSString).length)
                let upper = min(max(selection.upper, lower), (line.text as NSString).length)
                let nsText = line.text as NSString
                let prefix = nsText.substring(to: lower) as NSString
                let selectedText = nsText.substring(with: NSRange(location: lower, length: upper - lower)) as NSString
                let prefixWidth = prefix.size(withAttributes: baseAttributes).width
                let selectedWidth = selectedText.size(withAttributes: baseAttributes).width
                let highlightRect = CGRect(
                    x: min(rect.maxX - 2, rect.minX + 2 + prefixWidth * scale),
                    y: rect.minY + 1,
                    width: min(max(selectedWidth * scale, 1), rect.width - 2),
                    height: max(rect.height - 2, 1)
                )
                NSColor.controlAccentColor.withAlphaComponent(0.28).setFill()
                highlightRect.fill()
            }

            let textRect = rect.insetBy(dx: 2, dy: max(0, (rect.height - fontSize * 1.15) * 0.5))
            (line.text as NSString).draw(in: textRect, withAttributes: baseAttributes)
        }
    }

    public var ocrTextOverlayLines: [OCRTextOverlayLine] {
        document.ocrTextLines
    }

    public func copySelectedOCRText() -> String? {
        guard !selectedOCRText.isEmpty else { return nil }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selectedOCRText, forType: .string)
        return selectedOCRText
    }

    private func beginOCRTextSelection(at pixelPoint: CGPoint) -> Bool {
        guard activeTool == .select, !document.ocrTextLines.isEmpty else { return false }
        var hitLine = document.ocrTextLines.reversed().first { line in
            line.pixelRect.rect.insetBy(dx: -4, dy: -4).contains(pixelPoint)
        }
        if hitLine == nil {
            // 行间距很小时也按最近行命中，交互手感接近系统图片文字选择。
            let nearest = document.ocrTextLines.min { lhs, rhs in
                let ld = hypot(
                    max(lhs.pixelRect.rect.minX - pixelPoint.x, 0, pixelPoint.x - lhs.pixelRect.rect.maxX),
                    max(lhs.pixelRect.rect.minY - pixelPoint.y, 0, pixelPoint.y - lhs.pixelRect.rect.maxY)
                )
                let rd = hypot(
                    max(rhs.pixelRect.rect.minX - pixelPoint.x, 0, pixelPoint.x - rhs.pixelRect.rect.maxX),
                    max(rhs.pixelRect.rect.minY - pixelPoint.y, 0, pixelPoint.y - rhs.pixelRect.rect.maxY)
                )
                return ld < rd
            }
            if let nearest, nearest.pixelRect.rect.insetBy(dx: -18, dy: -12).contains(pixelPoint) {
                hitLine = nearest
            }
        }
        guard let line = hitLine else { return false }
        let nsText = line.text as NSString
        let offset = Self.characterOffset(for: pixelPoint.x, in: nsText, line: line)
        ocrDragAnchor = (line.id, offset)
        ocrSelection = (line.id, offset, offset)
        selectedAnnotationID = nil
        return true
    }

    private func updateOCRTextSelection(to pixelPoint: CGPoint) {
        guard let anchor = ocrDragAnchor else { return }
        let allLines = document.ocrTextLines
        guard let line = allLines.first(where: { $0.id == anchor.lineID }) else {
            ocrDragAnchor = nil
            return
        }
        let nsText = line.text as NSString
        let offset = Self.characterOffset(for: pixelPoint.x, in: nsText, line: line)
        if pixelPoint.y < line.pixelRect.rect.minY - line.pixelRect.rect.height {
            ocrSelection = nil
        } else {
            ocrSelection = (
                lineID: anchor.lineID,
                lower: min(anchor.offset, offset),
                upper: max(anchor.offset, offset)
            )
        }
    }

    private static func characterOffset(for x: CGFloat, in text: NSString, line: OCRTextOverlayLine) -> Int {
        guard text.length > 0, line.pixelRect.rect.width > 0 else { return 0 }
        let rect = line.pixelRect.rect
        let left = rect.minX + 2
        let availableWidth = max(rect.width - 4, 1)
        let normalized = min(max((x - left) / availableWidth, 0), 1)
        return min(text.length, Int((normalized * CGFloat(text.length)).rounded()))
    }

    // MARK: - 鼠标与键盘事件

    public override func resetCursorRects() {
        let cursor: NSCursor = switch activeTool {
        case .select: isSelectingOCRText ? .iBeam : .arrow
        case .text: .iBeam
        default: .crosshair
        }
        let rect = bounds.insetBy(dx: cursorRectInset, dy: cursorRectInset)
        if rect.width > 0, rect.height > 0 { addCursorRect(rect, cursor: cursor) }
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        commitPendingTextEdit()

        let localPoint = convert(event.locationInWindow, from: nil)
        let displayRect = imageDisplayRect
        guard displayRect.contains(localPoint) else {
            if activeTool == .select {
                selectedAnnotationID = nil
            }
            return
        }
        if event.clickCount >= 2, isSelectingOCRText {
            if displayedPixelRect.contains(pixelPoint(from: localPoint)) {
                let target = document.ocrTextLines.first { line in
                    line.pixelRect.rect.contains(pixelPoint(from: localPoint))
                }
                if let target {
                    let length = (target.text as NSString).length
                    // 双击按行选中，交互对应 Apple 图片文字识别中的整行选择。
                    ocrSelection = (target.id, 0, length)
                    ocrDragAnchor = nil
                    selectedAnnotationID = nil
                    needsDisplay = true
                    return
                }
            }
        }

        let pixelPt = pixelPoint(from: localPoint)

        switch activeTool {
        case .select:
            if isSelectingOCRText {
                if !beginOCRTextSelection(at: pixelPt) { refreshOCRSelection() }
                needsDisplay = true
                return
            }
            let hitTolerance = max(8.0, 8.0 * pixelsPerViewPoint)
            if let hitAnnotation = document.annotations.reversed().first(where: {
                $0.hitTest(point: pixelPt, tolerance: hitTolerance)
            }) {
                selectedAnnotationID = hitAnnotation.id
                dragState = .movingAnnotation(
                    original: hitAnnotation,
                    startPixel: pixelPt,
                    currentPixel: pixelPt
                )
            } else if showsRedactionOverlays,
                      let hitRedaction = document.redactions.reversed().first(where: { item in
                          item.regions.contains { $0.rect.contains(pixelPt) }
                      }) {
                selectedAnnotationID = nil
                document.apply(.setRedactionEnabled(hitRedaction.id, !hitRedaction.isEnabled))
                onDocumentEdited?()
                needsDisplay = true
            } else {
                selectedAnnotationID = nil
            }

        case .counter:
            let annotation = Annotation.counter(
                id: UUID(),
                center: pixelPt,
                number: document.nextCounterNumber(),
                style: currentStyle
            )
            document.apply(.addAnnotation(annotation))
            onDocumentEdited?()
            needsDisplay = true

        case .text:
            beginInlineTextEdit(atViewPoint: localPoint, pixelOrigin: pixelPt)

        case .rect, .ellipse, .arrow:
            dragState = .shape(tool: activeTool, startPixel: pixelPt, currentPixel: pixelPt)
            needsDisplay = true

        case .pen:
            dragState = .pen(points: [pixelPt])
            needsDisplay = true

        case .mosaic, .blur, .solidRedact:
            if let style = activeTool.redactionStyle {
                dragState = .redaction(style: style, startPixel: pixelPt, currentPixel: pixelPt)
                needsDisplay = true
            }
        }
    }

    public override func mouseDragged(with event: NSEvent) {
        if ocrDragAnchor != nil {
            let localPoint = convert(event.locationInWindow, from: nil)
            updateOCRTextSelection(to: pixelPoint(from: localPoint))
            needsDisplay = true
            return
        }
        guard let currentState = dragState else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        let clampedPixel = clampPixelPoint(pixelPoint(from: localPoint))

        switch currentState {
        case let .shape(tool, startPixel, _):
            dragState = .shape(tool: tool, startPixel: startPixel, currentPixel: clampedPixel)

        case var .pen(points):
            if let last = points.last {
                if hypot(clampedPixel.x - last.x, clampedPixel.y - last.y) >= 1.5 {
                    points.append(clampedPixel)
                }
            } else {
                points.append(clampedPixel)
            }
            dragState = .pen(points: points)

        case let .redaction(style, startPixel, _):
            dragState = .redaction(style: style, startPixel: startPixel, currentPixel: clampedPixel)

        case let .movingAnnotation(original, startPixel, _):
            dragState = .movingAnnotation(
                original: original,
                startPixel: startPixel,
                currentPixel: clampedPixel
            )
        }

        needsDisplay = true
    }

    public override func mouseUp(with event: NSEvent) {
        if ocrDragAnchor != nil {
            ocrDragAnchor = nil
            return
        }
        guard let finishedState = dragState else { return }
        dragState = nil

        let localPoint = convert(event.locationInWindow, from: nil)
        let finalPixel = clampPixelPoint(pixelPoint(from: localPoint))

        switch finishedState {
        case let .shape(tool, startPixel, _):
            if let annotation = makeCommittedShapeAnnotation(tool: tool, start: startPixel, end: finalPixel) {
                document.apply(.addAnnotation(annotation))
                onDocumentEdited?()
            }

        case let .pen(points):
            var finalPoints = points
            if let last = finalPoints.last, hypot(finalPixel.x - last.x, finalPixel.y - last.y) >= 1.0 {
                finalPoints.append(finalPixel)
            }
            if !finalPoints.isEmpty {
                document.apply(.addAnnotation(.pen(id: UUID(), points: finalPoints, style: currentStyle)))
                onDocumentEdited?()
            }

        case let .redaction(style, startPixel, _):
            let rect = Self.normalizedPixelRect(from: startPixel, to: finalPixel)
                .clamped(to: document.frame.fullPixelRect.rect.size)
            if rect.rect.width >= 4, rect.rect.height >= 4 {
                let item = RedactionItem(regions: [rect], style: style)
                document.apply(.addRedaction(item))
                onDocumentEdited?()
            }

        case let .movingAnnotation(original, startPixel, _):
            let delta = CGPoint(x: finalPixel.x - startPixel.x, y: finalPixel.y - startPixel.y)
            if hypot(delta.x, delta.y) >= 1.0 {
                let updated = original.translated(by: delta)
                document.apply(.updateAnnotation(updated))
                onDocumentEdited?()
            }
        }

        needsDisplay = true
    }

    public override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "c",
           !selectedOCRText.isEmpty
        {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(selectedOCRText, forType: .string)
            return
        }
        switch event.keyCode {
        case 0x33, 0x75: // Delete / Forward Delete
            if selectedAnnotationID != nil {
                deleteSelectedAnnotation()
                return
            }

        case 0x35: // Escape
            if activeTextField != nil {
                cancelPendingTextEdit()
                return
            }
            if dragState != nil {
                dragState = nil
                needsDisplay = true
                return
            }
            if selectedAnnotationID != nil {
                selectedAnnotationID = nil
                return
            }

        default:
            break
        }

        super.keyDown(with: event)
    }

    // MARK: - 内联文字输入框

    private func beginInlineTextEdit(atViewPoint viewPoint: CGPoint, pixelOrigin: CGPoint) {
        cancelPendingTextEdit()

        let scale = pixelsPerViewPoint > 0 ? (1.0 / pixelsPerViewPoint) : 1.0
        let displayFontSize = max(12.0, currentStyle.fontSize * scale)
        let fieldHeight = max(28.0, displayFontSize * 1.55)
        let maxWidth = max(120.0, imageDisplayRect.maxX - viewPoint.x - 8.0)
        let fieldWidth = min(260.0, maxWidth)

        let textField = NSTextField(
            frame: NSRect(
                x: viewPoint.x,
                y: viewPoint.y - 4,
                width: fieldWidth,
                height: fieldHeight
            )
        )
        textField.font = NSFont.systemFont(ofSize: displayFontSize, weight: .semibold)
        textField.textColor = currentStyle.strokeColor.nsColor
        textField.backgroundColor = (currentStyle.fillColor?.nsColor ?? NSColor.black.withAlphaComponent(0.55))
        textField.drawsBackground = true
        textField.isBordered = true
        textField.isBezeled = false
        textField.focusRingType = .none
        textField.placeholderString = "Text"
        textField.delegate = self

        addSubview(textField)
        activeTextField = textField
        activeTextOriginPixel = pixelOrigin
        window?.makeFirstResponder(textField)
    }

    private func tearDownTextField() {
        activeTextField?.delegate = nil
        activeTextField?.removeFromSuperview()
        activeTextField = nil
        activeTextOriginPixel = nil
    }

    public func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitPendingTextEdit()
            window?.makeFirstResponder(self)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelPendingTextEdit()
            window?.makeFirstResponder(self)
            return true
        }
        return false
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        guard !isCancellingTextEdit, activeTextField != nil else { return }
        commitPendingTextEdit()
    }

    // MARK: - 几何辅助

    private func clampPixelPoint(_ point: CGPoint) -> CGPoint {
        let bounds = displayedPixelRect
        return CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }

    private static func normalizedPixelRect(from a: CGPoint, to b: CGPoint) -> PixelRect {
        PixelRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }

    private func makeDraftShapeAnnotation(
        tool: CanvasTool,
        start: CGPoint,
        current: CGPoint
    ) -> Annotation? {
        switch tool {
        case .rect:
            .rect(id: UUID(), bounds: Self.normalizedPixelRect(from: start, to: current), style: currentStyle)
        case .ellipse:
            .ellipse(id: UUID(), bounds: Self.normalizedPixelRect(from: start, to: current), style: currentStyle)
        case .arrow:
            .arrow(id: UUID(), start: start, end: current, style: currentStyle)
        default:
            nil
        }
    }

    private func makeCommittedShapeAnnotation(
        tool: CanvasTool,
        start: CGPoint,
        end: CGPoint
    ) -> Annotation? {
        switch tool {
        case .rect:
            let rect = Self.normalizedPixelRect(from: start, to: end)
            guard rect.rect.width >= 2, rect.rect.height >= 2 else { return nil }
            return .rect(id: UUID(), bounds: rect, style: currentStyle)

        case .ellipse:
            let rect = Self.normalizedPixelRect(from: start, to: end)
            guard rect.rect.width >= 2, rect.rect.height >= 2 else { return nil }
            return .ellipse(id: UUID(), bounds: rect, style: currentStyle)

        case .arrow:
            guard hypot(end.x - start.x, end.y - start.y) >= 3 else { return nil }
            return .arrow(id: UUID(), start: start, end: end, style: currentStyle)

        default:
            return nil
        }
    }
}
