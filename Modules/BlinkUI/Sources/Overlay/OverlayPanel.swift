import AppKit
import CoreGraphics
import BlinkCanvas
import BlinkCore
import QuartzCore

// MARK: - 选区缩放控点

/// 选区 8 方向调整控点。
public enum OverlayResizeHandle: CaseIterable, Sendable, Hashable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left

    /// 计算该控点在给定矩形（flipped 坐标）上的中心点。
    public func center(in rect: CGRect) -> CGPoint {
        switch self {
        case .topLeft: CGPoint(x: rect.minX, y: rect.minY)
        case .top: CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: CGPoint(x: rect.maxX, y: rect.minY)
        case .right: CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: CGPoint(x: rect.minX, y: rect.maxY)
        case .left: CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    /// 整条边缘均可调整选区，四角优先进入双轴缩放。
    public static func hitTest(at point: CGPoint, in rect: CGRect, tolerance: CGFloat = 8) -> Self? {
        guard rect.insetBy(dx: -tolerance, dy: -tolerance).contains(point) else { return nil }
        let dx = min(abs(point.x - rect.minX), abs(point.x - rect.maxX))
        let dy = min(abs(point.y - rect.minY), abs(point.y - rect.maxY))
        let horizontal: Self? = dx <= tolerance ? (point.x <= rect.midX ? .left : .right) : nil
        let vertical: Self? = dy <= tolerance ? (point.y <= rect.midY ? .top : .bottom) : nil
        switch (horizontal, vertical) {
        case (.left, .top): return .topLeft
        case (.right, .top): return .topRight
        case (.left, .bottom): return .bottomLeft
        case (.right, .bottom): return .bottomRight
        default: return horizontal ?? vertical
        }
    }

    public func resizedRect(
        initialRect: CGRect,
        startViewPoint: CGPoint,
        cursorPoint: CGPoint,
        bounds: CGRect
    ) -> CGRect {
        let minSide: CGFloat = 12
        // 从实际按下点计算位移，点击边缘热区时不会跳动到光标位置。
        let center = center(in: initialRect)
        let cursorPoint = CGPoint(x: center.x + cursorPoint.x - startViewPoint.x,
                                  y: center.y + cursorPoint.y - startViewPoint.y)
        var minX = initialRect.minX
        var maxX = initialRect.maxX
        var minY = initialRect.minY
        var maxY = initialRect.maxY

        switch self {
        case .topLeft:
            minX = min(cursorPoint.x, maxX - minSide)
            minY = min(cursorPoint.y, maxY - minSide)
        case .top:
            minY = min(cursorPoint.y, maxY - minSide)
        case .topRight:
            maxX = max(cursorPoint.x, minX + minSide)
            minY = min(cursorPoint.y, maxY - minSide)
        case .right:
            maxX = max(cursorPoint.x, minX + minSide)
        case .bottomRight:
            maxX = max(cursorPoint.x, minX + minSide)
            maxY = max(cursorPoint.y, minY + minSide)
        case .bottom:
            maxY = max(cursorPoint.y, minY + minSide)
        case .bottomLeft:
            minX = min(cursorPoint.x, maxX - minSide)
            maxY = max(cursorPoint.y, minY + minSide)
        case .left:
            minX = min(cursorPoint.x, maxX - minSide)
        }

        minX = max(bounds.minX, minX)
        minY = max(bounds.minY, minY)
        maxX = min(bounds.maxX, maxX)
        maxY = min(bounds.maxY, maxY)
        return CGRect(x: minX, y: minY, width: max(minSide, maxX - minX), height: max(minSide, maxY - minY))
    }

    /// 控点对应的系统调整指针。
    @MainActor
    public var cursor: NSCursor {
        switch self {
        case .left, .right:
            .resizeLeftRight
        case .top, .bottom:
            .resizeUpDown
        case .topLeft, .bottomRight, .topRight, .bottomLeft:
            .crosshair
        }
    }
}

// MARK: - 可穿透画布容器

/// 选区内的 `CanvasView` 容器：支持按自定义命中谓词智能决定将事件交由 `CanvasView` 还是透传给底层 `OverlayView`。
@MainActor
public final class PassThroughCanvasHostView: NSView {
    public let canvasView: CanvasView

    /// 未设置 `shouldInterceptPoint` 时，为 `true` 接收鼠标事件，为 `false` 透传给底层 `OverlayView`。
    public var isInteractive: Bool = false

    /// 可选精准命中谓词（入参为父视图 `OverlayView` 坐标系下的点），用于在默认无工具态下按需透传选区拖动或拦截已有标注/打码框。
    public var shouldInterceptPoint: ((NSPoint) -> Bool)?

    public init(canvasView: CanvasView, frame: NSRect) {
        self.canvasView = canvasView
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        canvasView.frame = bounds
        canvasView.autoresizingMask = [.width, .height]
        addSubview(canvasView)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var isFlipped: Bool { true }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point) else { return nil }
        if let shouldInterceptPoint {
            guard shouldInterceptPoint(point) else { return nil }
            return super.hitTest(point)
        }
        guard isInteractive else { return nil }
        return super.hitTest(point)
    }
}

// MARK: - 无边框全屏定格遮罩面板

/// 单块显示器的全屏无边框定格遮罩面板（纯 AppKit）。
@MainActor
public final class OverlayPanel: NSPanel {
    public let overlayView: OverlayView

    /// 键盘拦截回调：返回 `true` 表示已由 `OverlayController` 消费，不再传递给默认响应链。
    public var onKeyDownEvent: ((NSEvent) -> Bool)?
    /// 修饰键变化回调（用于 Shift 逐级扩大 AX 吸附或切换放大镜颜色格式）。
    public var onFlagsChangedEvent: ((NSEvent) -> Void)?

    public init(frameData: CapturedFrame) {
        let appKitRect = frameData.geometry.appKitFrame.rect
        self.overlayView = OverlayView(frameData: frameData, frame: NSRect(origin: .zero, size: appKitRect.size))

        super.init(
            contentRect: appKitRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        isMovable = false
        isReleasedWhenClosed = false
        contentView = overlayView
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { true }

    public override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            // 正在内联编辑文本标注时，让 NSTextField 正常输入字符，仅在 Esc 时交由视图处理。
            let isEditingText = firstResponder is NSTextView
            if !isEditingText, onKeyDownEvent?(event) == true {
                return
            }
        } else if event.type == .flagsChanged {
            onFlagsChangedEvent?(event)
        }
        super.sendEvent(event)
    }
}

// MARK: - CALayer 分层定格遮罩视图

/// 使用 `CALayer` 分层渲染定格底图、聚光暗化层、全屏十字辅助线、Snipaste 风格青蓝识别/选区锐利边框、精密圆锚点与紧凑尺寸标签。
@MainActor
public final class OverlayView: NSView {
    public let frameData: CapturedFrame
    public let sampler: PixelBufferSampler
    public let magnifierView: PixelMagnifierView

    // 分层 CALayer
    private let backgroundLayer = CALayer()
    private let dimMaskLayer = CAShapeLayer()
    /// 悬停瞄准与拖拽拉范围时的全屏精密十字对齐参考线。
    private let crosshairGuideLayer = CAShapeLayer()
    /// 窗口/AX 识别框底层暗衬（外贴边，无模糊投影）。
    private let snapContrastLayer = CAShapeLayer()
    /// 窗口/AX 识别框主描边（Snipaste 清透青蓝 2pt 锐线，内部零蒙层）。
    private let snapHighlightLayer = CAShapeLayer()
    /// 选区边框底层暗衬（外贴边，避免浅蓝/纯白背景下边线发虚）。
    private let selectionOuterStrokeLayer = CAShapeLayer()
    /// 选区主边框（Snipaste 清透青蓝 1.5pt 锐线，严禁遮挡选区内像素）。
    private let selectionInnerStrokeLayer = CAShapeLayer()
    private var handleLayers: [OverlayResizeHandle: CALayer] = [:]
    private let dimensionPill = OverlayDimensionPill()

    /// 选区确认后挂载于选区内的共享画布宿主。
    public private(set) var canvasHostView: PassThroughCanvasHostView?

    private var trackingArea: NSTrackingArea?

    // 交互事件回调（统一转发至 OverlayController）
    public var onMouseEntered: (() -> Void)?
    public var onMouseMoved: ((CGPoint) -> Void)?
    public var onMouseDown: ((CGPoint, NSEvent) -> Void)?
    public var onMouseDragged: ((CGPoint, NSEvent) -> Void)?
    public var onMouseUp: ((CGPoint, NSEvent) -> Void)?
    public var onRightMouseDown: ((CGPoint, NSEvent) -> Void)?

    /// 当前可视选区矩形（视图 flipped 坐标）。
    public private(set) var currentSelectionViewRect: CGRect?
    /// 当前是否处于显示 8 控点的调整态。
    public private(set) var showsResizeHandles: Bool = false

    public init(frameData: CapturedFrame, frame: NSRect) {
        self.frameData = frameData
        self.sampler = PixelBufferSampler(image: frameData.image)
        self.magnifierView = PixelMagnifierView(sampler: sampler)
        super.init(frame: frame)
        wantsLayer = true
        setupLayers()
        setupSubviews()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backgroundLayer.frame = bounds
        dimMaskLayer.frame = bounds
        crosshairGuideLayer.frame = bounds
        snapContrastLayer.frame = bounds
        snapHighlightLayer.frame = bounds
        selectionOuterStrokeLayer.frame = bounds
        selectionInnerStrokeLayer.frame = bounds
        CATransaction.commit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDynamicLayerColors()
    }

    // MARK: - 坐标系换算

    /// 像素密度倍率（视图点 → 规范像素）。
    public var scaleFactor: CGFloat {
        guard bounds.width > 0 else { return max(1.0, frameData.geometry.backingScaleFactor) }
        return CGFloat(frameData.image.width) / bounds.width
    }

    /// 视图 flipped 点 → 全局屏幕点（左上原点，点）。
    public func globalPoint(from viewPoint: CGPoint) -> GlobalScreenRect.Point {
        let origin = frameData.geometry.globalFrame.rect.origin
        return GlobalScreenRect.Point(x: origin.x + viewPoint.x, y: origin.y + viewPoint.y)
    }

    /// 视图 flipped 点 → 文档规范像素点（左上原点，像素）。
    public func pixelPoint(from viewPoint: CGPoint) -> CGPoint {
        let scale = scaleFactor
        return CGPoint(
            x: min(max(viewPoint.x * scale, 0), CGFloat(frameData.image.width)),
            y: min(max(viewPoint.y * scale, 0), CGFloat(frameData.image.height))
        )
    }

    /// 全局屏幕矩形 → 视图 flipped 矩形（裁剪至当前屏幕边界）。
    public func viewRect(from globalRect: GlobalScreenRect) -> CGRect {
        let origin = frameData.geometry.globalFrame.rect.origin
        let local = CGRect(
            x: globalRect.rect.minX - origin.x,
            y: globalRect.rect.minY - origin.y,
            width: globalRect.rect.width,
            height: globalRect.rect.height
        )
        let clipped = local.intersection(bounds)
        return clipped.isNull ? .zero : clipped
    }

    /// 视图 flipped 矩形 → 文档规范像素矩形（像素边界取整并裁剪到图像尺寸）。
    public func pixelRect(from viewRect: CGRect) -> PixelRect {
        let scale = scaleFactor
        let r = viewRect.standardized
        let raw = CGRect(
            x: (r.minX * scale).rounded(),
            y: (r.minY * scale).rounded(),
            width: (r.width * scale).rounded(),
            height: (r.height * scale).rounded()
        )
        return PixelRect(raw).clamped(to: frameData.fullPixelRect.rect.size)
    }

    /// 文档规范像素矩形 → 视图 flipped 矩形。
    public func viewRect(from pixelRect: PixelRect) -> CGRect {
        let scale = max(1.0, scaleFactor)
        let r = pixelRect.rect.standardized
        return CGRect(
            x: r.minX / scale,
            y: r.minY / scale,
            width: r.width / scale,
            height: r.height / scale
        )
    }

    /// 视图 flipped 矩形 → AppKit 屏幕坐标矩形（供悬浮工具栏定位）。
    public func appKitScreenRect(from viewRect: CGRect) -> NSRect {
        let origin = frameData.geometry.globalFrame.rect.origin
        let global = GlobalScreenRect(
            x: origin.x + viewRect.minX,
            y: origin.y + viewRect.minY,
            width: viewRect.width,
            height: viewRect.height
        )
        return frameData.geometry.toAppKit(global).rect
    }

    // MARK: - 视觉状态更新（零隐式动画，单帧完成）

    /// 更新悬停吸附高亮与镂空遮罩（`.selecting` 态）。
    public func renderSelectingState(
        snapViewRect: CGRect?,
        cursorViewPoint: CGPoint?,
        axDepthHint: String?,
        customShortcutHint: String? = nil
    ) {
        currentSelectionViewRect = nil
        showsResizeHandles = false

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        updateDimMask(cutout: snapViewRect)
        updateCrosshairGuide(at: cursorViewPoint)
        selectionOuterStrokeLayer.path = nil
        selectionInnerStrokeLayer.path = nil
        for handleLayer in handleLayers.values {
            handleLayer.isHidden = true
        }

        if let snapViewRect, snapViewRect.width >= 2, snapViewRect.height >= 2 {
            // 外贴边绘制，确保识别框线条紧贴目标外缘，绝不遮挡内容像素。
            let strokeRect = snapViewRect.insetBy(dx: -1.0, dy: -1.0).intersection(bounds)
            let snapPath = CGPath(rect: strokeRect, transform: nil)
            snapContrastLayer.path = snapPath
            snapContrastLayer.isHidden = false
            snapHighlightLayer.path = snapPath
            snapHighlightLayer.isHidden = false

            let pxRect = pixelRect(from: snapViewRect)
            updateDimensionPill(
                for: snapViewRect,
                pixelWidth: Int(pxRect.rect.width.rounded()),
                pixelHeight: Int(pxRect.rect.height.rounded()),
                extra: axDepthHint
            )
        } else {
            snapContrastLayer.path = nil
            snapContrastLayer.isHidden = true
            snapHighlightLayer.path = nil
            snapHighlightLayer.isHidden = true
            dimensionPill.isHidden = true
        }

        CATransaction.commit()

        if let cursorViewPoint {
            let pxPoint = pixelPoint(from: cursorViewPoint)
            magnifierView.pixelPoint = pxPoint
            if let snapViewRect, snapViewRect.width >= 2, snapViewRect.height >= 2 {
                let pxRect = pixelRect(from: snapViewRect)
                magnifierView.selectionPixelSize = pxRect.rect.size
            } else {
                magnifierView.selectionPixelSize = nil
            }
            if let customShortcutHint {
                magnifierView.shortcutHint = customShortcutHint
            } else if axDepthHint != nil {
                magnifierView.shortcutHint = "⏎ 截图 · ⇧ 扩大父级"
            } else if snapViewRect != nil {
                magnifierView.shortcutHint = "⏎ 截图 · C 取色"
            } else {
                magnifierView.shortcutHint = "C 取色 · ⇧ 切换格式"
            }
            magnifierView.frame = PixelMagnifierView.preferredFrame(
                forCursor: cursorViewPoint,
                in: bounds
            )
            magnifierView.isHidden = false
        } else {
            magnifierView.isHidden = true
        }
    }

    /// 更新选区双层锐利边框、8 控点与尺寸玻璃胶囊（拖拽框选、调整态或标注态）。
    public func renderSelectionState(
        selectionViewRect: CGRect,
        showsHandles: Bool,
        magnifierCursorPoint: CGPoint?
    ) {
        currentSelectionViewRect = selectionViewRect
        showsResizeHandles = showsHandles

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        snapContrastLayer.path = nil
        snapContrastLayer.isHidden = true
        snapHighlightLayer.path = nil
        snapHighlightLayer.isHidden = true
        updateDimMask(cutout: selectionViewRect)
        updateCrosshairGuide(at: magnifierCursorPoint)

        // 外贴边 1.5pt 锐利选区边框，完整保留选区内每一像素。
        let strokeRect = selectionViewRect.insetBy(dx: -0.75, dy: -0.75).intersection(bounds)
        let borderPath = CGPath(rect: strokeRect, transform: nil)
        selectionOuterStrokeLayer.path = borderPath
        selectionInnerStrokeLayer.path = borderPath

        let handleSize: CGFloat = 9
        for (handle, handleLayer) in handleLayers {
            handleLayer.isHidden = !showsHandles
            if showsHandles {
                let c = handle.center(in: selectionViewRect)
                handleLayer.frame = CGRect(
                    x: c.x - handleSize * 0.5,
                    y: c.y - handleSize * 0.5,
                    width: handleSize,
                    height: handleSize
                )
            }
        }

        CATransaction.commit()

        let pxRect = pixelRect(from: selectionViewRect)
        updateDimensionPill(
            for: selectionViewRect,
            pixelWidth: Int(pxRect.rect.width.rounded()),
            pixelHeight: Int(pxRect.rect.height.rounded()),
            extra: nil
        )

        if let magnifierCursorPoint {
            magnifierView.pixelPoint = pixelPoint(from: magnifierCursorPoint)
            magnifierView.selectionPixelSize = pxRect.rect.size
            magnifierView.shortcutHint = "C 复制 · ⇧ 切换格式"
            magnifierView.frame = PixelMagnifierView.preferredFrame(
                forCursor: magnifierCursorPoint,
                in: bounds
            )
            magnifierView.isHidden = false
        } else {
            magnifierView.isHidden = true
        }
    }

    /// 将其他非活跃屏幕保持纯暗化状态。
    public func renderInactiveDimState() {
        currentSelectionViewRect = nil
        showsResizeHandles = false
        magnifierView.isHidden = true
        dimensionPill.isHidden = true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateDimMask(cutout: nil)
        updateCrosshairGuide(at: nil)
        snapContrastLayer.path = nil
        snapContrastLayer.isHidden = true
        snapHighlightLayer.path = nil
        snapHighlightLayer.isHidden = true
        selectionOuterStrokeLayer.path = nil
        selectionInnerStrokeLayer.path = nil
        for handleLayer in handleLayers.values {
            handleLayer.isHidden = true
        }
        CATransaction.commit()
    }

    // MARK: - 选区内挂载共享 CanvasView

    /// 在选区矩形内挂载共享 `CanvasView`。
    public func mountCanvas(
        _ canvasView: CanvasView,
        in selectionViewRect: CGRect,
        interactive: Bool,
        shouldInterceptPoint: ((NSPoint) -> Bool)? = nil
    ) {
        unmountCanvas()
        canvasView.cursorRectInset = 8
        let host = PassThroughCanvasHostView(canvasView: canvasView, frame: selectionViewRect)
        host.isInteractive = interactive
        host.shouldInterceptPoint = shouldInterceptPoint
        // 插入到放大镜与尺寸标签之下，确保边框与 8 控点绘制在上方。
        addSubview(host, positioned: .below, relativeTo: dimensionPill)
        canvasHostView = host
        ensureOverlayLayersOnTop()
    }

    /// 更新已挂载画布的选区位置与交互穿透开关。
    public func updateMountedCanvas(frame selectionViewRect: CGRect, interactive: Bool, hidden: Bool = false) {
        guard let host = canvasHostView else { return }
        host.frame = selectionViewRect
        host.isInteractive = interactive
        host.isHidden = hidden
        host.canvasView.needsDisplay = true
    }

    /// 移除已挂载画布。
    public func unmountCanvas() {
        canvasHostView?.removeFromSuperview()
        canvasHostView = nil
    }

    // MARK: - 控点命中测试

    /// 整条边缘的隐形热区共用同一命中逻辑，光标与实际拖拽保持一致。
    public func hitTestHandle(at viewPoint: CGPoint, tolerance: CGFloat = 8) -> OverlayResizeHandle? {
        guard showsResizeHandles, let rect = currentSelectionViewRect else { return nil }
        return OverlayResizeHandle.hitTest(at: viewPoint, in: rect, tolerance: tolerance)
    }

    // MARK: - 鼠标事件转发

    public override func mouseEntered(with event: NSEvent) {
        onMouseEntered?()
    }

    public override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        updateCursorForHover(at: pt)
        onMouseMoved?(pt)
    }

    public override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        onMouseDown?(pt, event)
    }

    public override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        onMouseDragged?(pt, event)
    }

    public override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        onMouseUp?(pt, event)
    }

    public override func rightMouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        onRightMouseDown?(pt, event)
    }

    // MARK: - 图层初始化与辅助

    private func setupLayers() {
        guard let rootLayer = layer else { return }
        rootLayer.masksToBounds = true

        let disabledActions: [String: any CAAction] = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "path": NSNull(),
            "contents": NSNull(),
            "hidden": NSNull(),
            "opacity": NSNull(),
        ]

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        backgroundLayer.actions = disabledActions
        backgroundLayer.frame = bounds
        backgroundLayer.contents = frameData.image
        backgroundLayer.contentsGravity = .resize
        backgroundLayer.magnificationFilter = .nearest
        backgroundLayer.zPosition = 0
        rootLayer.addSublayer(backgroundLayer)

        dimMaskLayer.actions = disabledActions
        dimMaskLayer.frame = bounds
        dimMaskLayer.fillRule = .evenOdd
        dimMaskLayer.fillColor = BlinkColor.dimMask.cgColor
        dimMaskLayer.zPosition = 10
        rootLayer.addSublayer(dimMaskLayer)

        // 全屏精密十字定位参考线（Snipaste 风格 1pt 细虚线，悬停与拉框/微调边缘时显示）
        crosshairGuideLayer.actions = disabledActions
        crosshairGuideLayer.frame = bounds
        crosshairGuideLayer.fillColor = nil
        crosshairGuideLayer.lineWidth = 1.0
        crosshairGuideLayer.lineDashPattern = [4, 3]
        crosshairGuideLayer.isHidden = true
        crosshairGuideLayer.zPosition = 15
        rootLayer.addSublayer(crosshairGuideLayer)

        // 窗口/AX 识别框（外贴边 2pt 清透青蓝 + 极细暗衬，零模糊阴影与内部填色）
        snapContrastLayer.actions = disabledActions
        snapContrastLayer.frame = bounds
        snapContrastLayer.fillColor = nil
        snapContrastLayer.lineWidth = 3.0
        snapContrastLayer.isHidden = true
        snapContrastLayer.zPosition = 20
        rootLayer.addSublayer(snapContrastLayer)

        snapHighlightLayer.actions = disabledActions
        snapHighlightLayer.frame = bounds
        snapHighlightLayer.fillColor = nil
        snapHighlightLayer.lineWidth = 2.0
        snapHighlightLayer.isHidden = true
        snapHighlightLayer.zPosition = 21
        rootLayer.addSublayer(snapHighlightLayer)

        // 选区外贴边双层锐利边线（底层 2.5pt 极轻暗衬 + 顶层 1.5pt Snipaste 清透青蓝锐线）
        selectionOuterStrokeLayer.actions = disabledActions
        selectionOuterStrokeLayer.frame = bounds
        selectionOuterStrokeLayer.fillColor = nil
        selectionOuterStrokeLayer.lineWidth = 2.5
        selectionOuterStrokeLayer.zPosition = 29
        rootLayer.addSublayer(selectionOuterStrokeLayer)

        selectionInnerStrokeLayer.actions = disabledActions
        selectionInnerStrokeLayer.frame = bounds
        selectionInnerStrokeLayer.fillColor = nil
        selectionInnerStrokeLayer.lineWidth = 1.5
        selectionInnerStrokeLayer.zPosition = 30
        rootLayer.addSublayer(selectionInnerStrokeLayer)

        // 8 个 7×7pt 精密锚点（主题青蓝实心 + 1.5pt 纯白锐利外环）
        for handle in OverlayResizeHandle.allCases {
            let handleLayer = CALayer()
            handleLayer.actions = disabledActions
            handleLayer.borderColor = NSColor.white.cgColor
            handleLayer.borderWidth = 1.5
            handleLayer.cornerRadius = 3.5
            handleLayer.shadowColor = NSColor.black.cgColor
            handleLayer.shadowOpacity = 0.28
            handleLayer.shadowRadius = 1.5
            handleLayer.shadowOffset = CGSize(width: 0, height: 0.5)
            handleLayer.isHidden = true
            handleLayer.zPosition = 40
            rootLayer.addSublayer(handleLayer)
            handleLayers[handle] = handleLayer
        }

        applyDynamicLayerColors()
        updateDimMask(cutout: nil)
        CATransaction.commit()
    }

    private func applyDynamicLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = BlinkColor.captureAccent.cgColor
            let contrast = BlinkColor.snapOuterContrast.cgColor
            crosshairGuideLayer.strokeColor = BlinkColor.crosshairGuide.cgColor
            snapContrastLayer.strokeColor = contrast
            snapHighlightLayer.strokeColor = accent
            snapHighlightLayer.fillColor = nil
            selectionOuterStrokeLayer.strokeColor = contrast
            selectionInnerStrokeLayer.strokeColor = accent
            for handleLayer in handleLayers.values {
                handleLayer.backgroundColor = accent
            }
        }
    }

    private func setupSubviews() {
        dimensionPill.isHidden = true
        dimensionPill.layer?.zPosition = 50
        addSubview(dimensionPill)

        magnifierView.isHidden = true
        magnifierView.layer?.zPosition = 60
        addSubview(magnifierView)
    }

    private func ensureOverlayLayersOnTop() {
        canvasHostView?.layer?.zPosition = 5
        dimMaskLayer.zPosition = 10
        crosshairGuideLayer.zPosition = 15
        snapContrastLayer.zPosition = 20
        snapHighlightLayer.zPosition = 21
        selectionOuterStrokeLayer.zPosition = 29
        selectionInnerStrokeLayer.zPosition = 30
        for handleLayer in handleLayers.values {
            handleLayer.zPosition = 40
        }
        dimensionPill.layer?.zPosition = 50
        magnifierView.layer?.zPosition = 60
    }

    private func updateDimMask(cutout: CGRect?) {
        let path = CGMutablePath()
        path.addRect(bounds)
        if let cutout, cutout.width >= 1, cutout.height >= 1 {
            path.addRect(cutout)
        }
        dimMaskLayer.path = path
    }

    /// 沿光标位置绘制贯穿全屏的 1pt 像素对齐十字参考线；传入 `nil` 时隐藏。
    private func updateCrosshairGuide(at viewPoint: CGPoint?) {
        guard let pt = viewPoint else {
            crosshairGuideLayer.path = nil
            crosshairGuideLayer.isHidden = true
            return
        }
        let x = floor(pt.x) + 0.5
        let y = floor(pt.y) + 0.5
        let path = CGMutablePath()
        path.move(to: CGPoint(x: bounds.minX, y: y))
        path.addLine(to: CGPoint(x: bounds.maxX, y: y))
        path.move(to: CGPoint(x: x, y: bounds.minY))
        path.addLine(to: CGPoint(x: x, y: bounds.maxY))
        crosshairGuideLayer.path = path
        crosshairGuideLayer.isHidden = false
    }

    private func updateDimensionPill(for rect: CGRect, pixelWidth: Int, pixelHeight: Int, extra: String?) {
        dimensionPill.update(pixelWidth: pixelWidth, pixelHeight: pixelHeight, axHint: extra)
        let pillSize = dimensionPill.fittingSize
        var x = rect.minX
        var y = rect.minY - pillSize.height - 6
        if y < bounds.minY + 6 {
            y = rect.minY + 6
            x = rect.minX + 6
        }
        x = min(max(x, bounds.minX + 6), bounds.maxX - pillSize.width - 6)
        dimensionPill.frame = CGRect(origin: CGPoint(x: floor(x), y: floor(y)), size: pillSize)
        dimensionPill.isHidden = false
    }

    private func updateCursorForHover(at viewPoint: CGPoint) {
        if let handle = hitTestHandle(at: viewPoint) {
            handle.cursor.set()
        } else if showsResizeHandles, let rect = currentSelectionViewRect, rect.contains(viewPoint) {
            if let host = canvasHostView {
                if host.canvasView.isSelectingOCRText {
                    NSCursor.iBeam.set()
                    return
                }
                if host.isInteractive {
                    // 绘制工具激活时交由 CanvasView 的 cursorRect 控制。
                    return
                }
                if host.shouldInterceptPoint?(viewPoint) == true {
                    NSCursor.arrow.set()
                    return
                }
            }
            NSCursor.openHand.set()
        } else {
            NSCursor.crosshair.set()
        }
    }
}

// MARK: - 选区尺寸紧凑高对比读数条（Snipaste 风格 22pt, R6, 等宽数字）

@MainActor
private final class OverlayDimensionPill: NSView {
    private static let pillHeight: CGFloat = 22
    private static let cornerRadius: CGFloat = BlinkRadius.badge

    private let label = NSTextField(labelWithString: "")

    private var lastPixelWidth: Int = 0
    private var lastPixelHeight: Int = 0
    private var lastAXHint: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = BlinkColor.dimensionBadgeBg.cgColor
        layer?.borderColor = BlinkColor.dimensionBadgeBorder.cgColor
        layer?.borderWidth = 0.5
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.24
        layer?.shadowRadius = 4
        layer?.shadowOffset = CGSize(width: 0, height: 1)

        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: Self.pillHeight),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(pixelWidth: Int, pixelHeight: Int, axHint: String?) {
        guard pixelWidth != lastPixelWidth || pixelHeight != lastPixelHeight || axHint != lastAXHint else {
            return
        }
        lastPixelWidth = pixelWidth
        lastPixelHeight = pixelHeight
        lastAXHint = axHint
        refreshAttributedText()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override var fittingSize: NSSize {
        let textSize = label.intrinsicContentSize
        return NSSize(width: ceil(textSize.width) + 16, height: Self.pillHeight)
    }

    private func refreshAttributedText() {
        let primaryColor = NSColor.white.withAlphaComponent(0.96)
        let secondaryColor = NSColor.white.withAlphaComponent(0.68)

        let attributed = NSMutableAttributedString(
            string: "\(lastPixelWidth) × \(lastPixelHeight)",
            attributes: [
                .font: BlinkTypography.numericReadoutSemibold,
                .foregroundColor: primaryColor,
            ]
        )

        if let hint = lastAXHint, !hint.isEmpty {
            attributed.append(NSAttributedString(
                string: " · \(hint)",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
                    .foregroundColor: secondaryColor,
                ]
            ))
        }

        label.attributedStringValue = attributed
    }
}
