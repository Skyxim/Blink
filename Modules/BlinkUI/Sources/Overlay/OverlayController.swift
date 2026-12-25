import AppKit
import CoreGraphics
import Foundation
import BlinkCanvas
import BlinkCapture
import BlinkCore
import BlinkRedaction
import QuartzCore

/// 从全屏快捷截屏移交至辅助窗口时附带的上下文快照。
public struct AssistantHandoffPayload {
    public let document: CaptureDocument
    public let ocrResult: OCRResult?
    public let suggestions: [RedactionSuggestion]
    public let selectedPresetID: UUID?
    public let customDirective: String?

    public init(
        document: CaptureDocument,
        ocrResult: OCRResult? = nil,
        suggestions: [RedactionSuggestion] = [],
        selectedPresetID: UUID? = nil,
        customDirective: String? = nil
    ) {
        self.document = document
        self.ocrResult = ocrResult
        self.suggestions = suggestions
        self.selectedPresetID = selectedPresetID
        self.customDirective = customDirective
    }
}

/// 多屏全屏定格遮罩总控（纯 AppKit）：管理每屏 `OverlayPanel`、窗口/AX 吸附、选区调整、智能选择/快捷画布与原生玻璃悬浮工具栏。
@MainActor
public final class OverlayController {
    // MARK: - 交互阶段

    public enum Phase: Equatable {
        case selecting
        case adjusting
        case annotating
    }

    private enum DragOperation {
        case creatingSelection(startViewPoint: CGPoint)
        case movingSelection(startViewPoint: CGPoint, initialRect: CGRect)
        case resizingSelection(handle: OverlayResizeHandle, startViewPoint: CGPoint, initialRect: CGRect)
    }

    private struct SemanticRunSignature: Equatable {
        let presetID: UUID?
        let customDirective: String?
    }

    // MARK: - 依赖与回调

    private let frames: [CapturedFrame]
    private let mode: CaptureMode
    private let axHitTester: any ElementHitTesting
    private let redactionPipeline: any RedactionPipeline
    private let renderer: DocumentRenderer
    private let exporter: DocumentExporter
    private let settingsStore: UserDefaultsSettingsStore
    private let presetStore: PromptPresetStore

    public var onPhaseChanged: ((Phase) -> Void)?
    public var onCopyCompleted: ((CaptureDocument) -> Void)?
    public var onSaveCompleted: ((CaptureDocument, URL?) -> Void)?
    public var onPinRequested: ((CaptureDocument) -> Void)?
    public var onOpenAssistantRequested: ((AssistantHandoffPayload) -> Void)?
    public var onDirectOCRCompleted: ((String, NSRect) -> Void)?
    public var onDirectQuickSaveCompleted: ((CaptureDocument, BlinkSaveOutcome, NSRect) -> Void)?
    public var onCancelled: (() -> Void)?

    // MARK: - 运行时状态

    private var panelsByDisplayID: [CGDirectDisplayID: OverlayPanel] = [:]
    private var orderedPanels: [OverlayPanel] = []
    private let toolbarPanel = FloatingToolbarPanel()

    private var phase: Phase = .selecting {
        didSet {
            guard oldValue != phase else { return }
            onPhaseChanged?(phase)
        }
    }

    /// 当前鼠标或选区所在屏幕的面板。
    private var activeDisplayID: CGDirectDisplayID?
    /// 悬停吸附缓存（当前窗口与 AX 元素层级，按 Shift 逐级扩大到父级）。
    private var hoveredWindow: WindowSnapshot?
    private var axHierarchy: [GlobalScreenRect] = []
    private var axHierarchyIndex: Int = 0
    private var lastHoveredGlobalPoint: GlobalScreenRect.Point?
    private var lastCursorViewPoint: CGPoint?

    /// 当前拖拽状态（新建选区 / 整体移动 / 8 控点缩放）。
    private var dragOperation: DragOperation?

    /// 选区确认后的共享文档与画布实例。
    private var document: CaptureDocument?
    private var canvasView: CanvasView?
    private var activeTool: CanvasTool?

    /// 快捷流内最近一次打码与 OCR 缓存，便于无缝移交辅助窗口及 0ms 复用快速通道结果。
    private var lastOCRResult: OCRResult?
    private var isShowingOCROverlay = false {
        didSet { toolbarPanel.setOCRModeEnabled(isShowingOCROverlay) }
    }
    private var isAutoRedactionSuppressed = false
    private var cachedFastSuggestions: [RedactionSuggestion] = []
    private var fastChannelCropRect: PixelRect?
    private var hasCompletedSemanticForCurrentCrop: Bool = false
    private var lastSemanticSignature: SemanticRunSignature?
    private var accumulatedSuggestions: [RedactionSuggestion] = []
    private var selectedPresetID: UUID?
    private var lastCustomDirective: String?

    /// 异步任务句柄（会话关闭或重跑时统一取消）。
    private var axQueryTask: Task<Void, Never>?
    private var redactionTask: Task<Void, Never>?
    private var redactionGeneration: UInt = 0
    private var ocrCopyTask: Task<Void, Never>?
    /// 处于直达模式异步执行期（如直接 OCR 识别中）时锁定界面防止误拖。
    private var isRunningDirectAction = false
    private var isDismissed = false

    // MARK: - 初始化与展示

    public init(
        frames: [CapturedFrame],
        mode: CaptureMode = .standard,
        axHitTester: any ElementHitTesting,
        redactionPipeline: any RedactionPipeline,
        renderer: DocumentRenderer,
        exporter: DocumentExporter,
        settingsStore: UserDefaultsSettingsStore,
        presetStore: PromptPresetStore
    ) {
        self.frames = frames
        self.mode = mode
        self.axHitTester = axHitTester
        self.redactionPipeline = redactionPipeline
        self.renderer = renderer
        self.exporter = exporter
        self.settingsStore = settingsStore
        self.presetStore = presetStore
        self.selectedPresetID = settingsStore.settings.selectedPresetID ?? presetStore.presets.first?.id
    }

    /// 同步创建并显示全部屏幕的定格遮罩面板。
    public func present() {
        guard !frames.isEmpty else {
            onCancelled?()
            return
        }

        isDismissed = false
        configureToolbarCallbacks()
        toolbarPanel.setDefaultRedactionStyle(settingsStore.settings.defaultRedactionStyle)
        toolbarPanel.updatePresets(presetStore.presets, selectedPresetID: selectedPresetID)

        let mouseLocationAppKit = NSEvent.mouseLocation
        var initialActivePanel: OverlayPanel?

        for frame in frames {
            let panel = OverlayPanel(frameData: frame)
            wireOverlayPanel(panel)
            panelsByDisplayID[frame.displayID] = panel
            orderedPanels.append(panel)

            if panel.frame.contains(mouseLocationAppKit) {
                initialActivePanel = panel
            }
        }

        let targetPanel = initialActivePanel ?? orderedPanels.first
        if let targetPanel {
            activeDisplayID = targetPanel.overlayView.frameData.displayID

            // 在面板显示之前先渲染好活跃屏的初始吸附与放大镜状态，杜绝弹出瞬间缩放或闪屏。
            let windowPoint = targetPanel.convertPoint(fromScreen: mouseLocationAppKit)
            let localPoint = targetPanel.overlayView.convert(windowPoint, from: nil)
            handleMouseMoved(in: targetPanel, viewPoint: localPoint)
            targetPanel.overlayView.layoutSubtreeIfNeeded()
        }

        for panel in orderedPanels where panel.overlayView.frameData.displayID != activeDisplayID {
            panel.overlayView.renderInactiveDimState()
            panel.overlayView.layoutSubtreeIfNeeded()
        }

        CATransaction.flush()
        NSApp.activate()

        for panel in orderedPanels where panel !== targetPanel {
            panel.orderFrontRegardless()
        }
        if let targetPanel {
            targetPanel.orderFrontRegardless()
            targetPanel.makeKeyAndOrderFront(nil)
            targetPanel.makeFirstResponder(targetPanel.overlayView)
            showModeBannerIfNeeded(on: targetPanel)
        }
    }

    /// 关闭全部遮罩面板与工具栏并取消一切后台任务。
    public func dismiss() {
        guard !isDismissed else { return }
        isDismissed = true
        isRunningDirectAction = false

        axQueryTask?.cancel()
        axQueryTask = nil
        redactionTask?.cancel()
        redactionTask = nil
        redactionGeneration &+= 1
        ocrCopyTask?.cancel()
        ocrCopyTask = nil

        if let hitTester = axHitTester as? AXHitTester {
            Task { await hitTester.resetThrottleCache() }
        }

        toolbarPanel.dismissPopovers()
        toolbarPanel.orderOut(nil)

        for panel in orderedPanels {
            panel.overlayView.unmountCanvas()
            panel.orderOut(nil)
            panel.close()
        }
        orderedPanels.removeAll()
        panelsByDisplayID.removeAll()
        canvasView = nil
        document = nil
        NSCursor.arrow.set()
    }

    // MARK: - 面板事件绑定

    private func wireOverlayPanel(_ panel: OverlayPanel) {
        let displayID = panel.overlayView.frameData.displayID

        panel.onKeyDownEvent = { [weak self, weak panel] event in
            guard let self, let panel else { return false }
            return self.handleKeyDown(event, in: panel)
        }

        panel.onFlagsChangedEvent = { [weak self, weak panel] event in
            guard let self, let panel else { return }
            self.handleFlagsChanged(event, in: panel)
        }

        panel.overlayView.onMouseEntered = { [weak self, weak panel] in
            guard let self, let panel else { return }
            self.handleMouseEntered(panel: panel)
        }

        panel.overlayView.onMouseMoved = { [weak self, weak panel] viewPoint in
            guard let self, let panel else { return }
            if self.phase == .selecting, self.activeDisplayID != displayID {
                self.switchActivePanel(to: panel)
            }
            self.handleMouseMoved(in: panel, viewPoint: viewPoint)
        }

        panel.overlayView.onMouseDown = { [weak self, weak panel] viewPoint, event in
            guard let self, let panel else { return }
            self.handleMouseDown(in: panel, viewPoint: viewPoint, event: event)
        }

        panel.overlayView.onMouseDragged = { [weak self, weak panel] viewPoint, event in
            guard let self, let panel else { return }
            self.handleMouseDragged(in: panel, viewPoint: viewPoint, event: event)
        }

        panel.overlayView.onMouseUp = { [weak self, weak panel] viewPoint, event in
            guard let self, let panel else { return }
            self.handleMouseUp(in: panel, viewPoint: viewPoint, event: event)
        }

        panel.overlayView.onRightMouseDown = { [weak self, weak panel] _, _ in
            guard let self, let panel else { return }
            self.handleSecondaryCancel(in: panel)
        }
    }

    private func handleMouseEntered(panel: OverlayPanel) {
        guard phase == .selecting, dragOperation == nil, !isRunningDirectAction else { return }
        switchActivePanel(to: panel)
    }

    private func switchActivePanel(to targetPanel: OverlayPanel) {
        let nextID = targetPanel.overlayView.frameData.displayID
        guard activeDisplayID != nextID else { return }

        if let prevID = activeDisplayID, let prevPanel = panelsByDisplayID[prevID] {
            prevPanel.overlayView.renderInactiveDimState()
        }

        activeDisplayID = nextID
        hoveredWindow = nil
        axHierarchy = []
        axHierarchyIndex = 0
        axQueryTask?.cancel()
        targetPanel.makeKeyAndOrderFront(nil)
        targetPanel.makeFirstResponder(targetPanel.overlayView)
        showModeBannerIfNeeded(on: targetPanel)
    }

    // MARK: - 悬停窗口与 AX 吸附

    private func handleMouseMoved(in panel: OverlayPanel, viewPoint: CGPoint) {
        guard phase == .selecting, dragOperation == nil, !isRunningDirectAction else { return }
        guard panel.overlayView.frameData.displayID == activeDisplayID else { return }

        lastCursorViewPoint = viewPoint
        let globalPt = panel.overlayView.globalPoint(from: viewPoint)
        lastHoveredGlobalPoint = globalPt

        // 1. 同步窗口级 Z 序命中测试（单帧内完成）。
        let hitWindow = panel.overlayView.frameData.windows.first { $0.frame.contains(globalPt) }
        if hitWindow?.windowID != hoveredWindow?.windowID {
            hoveredWindow = hitWindow
            axHierarchy = []
            axHierarchyIndex = 0
        }

        refreshSelectingVisuals(in: panel, cursorViewPoint: viewPoint)

        // 2. 异步触发 AX 元素层级查询（内部带 50ms 超时与 30Hz 节流，不阻塞主线程）。
        axQueryTask?.cancel()
        guard let hitWindow else { return }
        let expectedDisplayID = panel.overlayView.frameData.displayID

        axQueryTask = Task { [weak self] in
            guard let self else { return }
            let hierarchy = await self.axHitTester.elementHierarchy(at: globalPt, in: hitWindow)
            guard !Task.isCancelled,
                  !self.isDismissed,
                  self.phase == .selecting,
                  self.dragOperation == nil,
                  self.activeDisplayID == expectedDisplayID,
                  self.hoveredWindow?.windowID == hitWindow.windowID,
                  let activePanel = self.panelsByDisplayID[expectedDisplayID]
            else {
                return
            }

            if hierarchy != self.axHierarchy {
                self.axHierarchy = hierarchy
                self.axHierarchyIndex = 0
                if let cursor = self.lastCursorViewPoint {
                    self.refreshSelectingVisuals(in: activePanel, cursorViewPoint: cursor)
                }
            }
        }
    }

    private func currentSnapGlobalRect(for panel: OverlayPanel) -> GlobalScreenRect? {
        if !axHierarchy.isEmpty {
            let safeIndex = min(max(axHierarchyIndex, 0), axHierarchy.count - 1)
            return axHierarchy[safeIndex]
        }
        return hoveredWindow?.frame
    }

    /// 解析当前吸附的窗口 / AX 元素在视图坐标系中的矩形；未吸附任何目标时回退为整屏边界。
    private func resolvedSnapViewRect(in panel: OverlayPanel) -> CGRect {
        let bounds = panel.overlayView.bounds
        if let globalSnap = currentSnapGlobalRect(for: panel) {
            let converted = panel.overlayView.viewRect(from: globalSnap)
            if converted.width >= 4 && converted.height >= 4 {
                return converted
            }
        }
        return bounds
    }

    private func refreshSelectingVisuals(in panel: OverlayPanel, cursorViewPoint: CGPoint?) {
        let snapViewRect: CGRect?
        if let globalSnap = currentSnapGlobalRect(for: panel) {
            let converted = panel.overlayView.viewRect(from: globalSnap)
            snapViewRect = (converted.width >= 2 && converted.height >= 2) ? converted : nil
        } else {
            snapViewRect = nil
        }

        let axHint: String? = axHierarchy.count > 1
            ? "元素 \(axHierarchyIndex + 1)/\(axHierarchy.count) ⇧"
            : nil

        panel.overlayView.renderSelectingState(
            snapViewRect: snapViewRect,
            cursorViewPoint: cursorViewPoint,
            axDepthHint: axHint,
            customShortcutHint: modeMagnifierHint(hasAXHierarchy: axHint != nil, hasSnapRect: snapViewRect != nil)
        )
    }

    private func modeBannerMessage() -> String? {
        switch mode {
        case .standard:
            nil
        case .ocr:
            "OCR 识别模式 · 框选区域或按 ⏎ / ⌘A 提取文字（Esc 退出）"
        case .pin:
            "直接贴图模式 · 框选区域或按 ⏎ / ⌘A 置顶贴图（Esc 退出）"
        case .aiRedact:
            "AI 打码模式 · 框选区域或按 ⏎ / ⌘A 立即隐私打码（Esc 退出）"
        case .quickSave:
            "快速保存模式 · 框选区域或按 ⏎ / ⌘A 保存到默认目录（Esc 退出）"
        case .assistant:
            "辅助工作台模式 · 框选区域或按 ⏎ / ⌘A 进入精细编辑（Esc 退出）"
        }
    }

    private func showModeBannerIfNeeded(on panel: OverlayPanel) {
        guard phase == .selecting, !isRunningDirectAction, let message = modeBannerMessage() else { return }
        let screenFrame = panel.overlayView.frameData.geometry.appKitFrame.rect
        toolbarPanel.showStatus(
            message,
            isProgress: false,
            tone: .neutral,
            autoDismissAfter: nil,
            in: screenFrame
        )
    }

    private func modeMagnifierHint(hasAXHierarchy: Bool, hasSnapRect: Bool) -> String? {
        let actionLabel: String
        switch mode {
        case .standard:
            return nil
        case .ocr:
            actionLabel = "⏎ 识别文字"
        case .pin:
            actionLabel = "⏎ 直接贴图"
        case .aiRedact:
            actionLabel = "⏎ AI 打码"
        case .quickSave:
            actionLabel = "⏎ 快速保存"
        case .assistant:
            actionLabel = "⏎ 辅助编辑"
        }
        if hasAXHierarchy {
            return "\(actionLabel) · ⇧ 扩大父级"
        }
        if hasSnapRect {
            return "\(actionLabel) · C 取色"
        }
        return "C 取色 · ⇧ 切换格式"
    }

    // MARK: - 选区拖拽、移动与 8 控点缩放

    private func handleMouseDown(in panel: OverlayPanel, viewPoint: CGPoint, event: NSEvent) {
        guard !isRunningDirectAction else { return }
        let displayID = panel.overlayView.frameData.displayID

        switch phase {
        case .selecting:
            if isShowingOCROverlay, let canvasView, canvasView.hasOCRTextLines,
               activeDisplayID == displayID,
               let currentRect = panel.overlayView.currentSelectionViewRect,
               currentRect.contains(viewPoint)
            {
                // OCR 文本层消耗内部点击，避免误拖整个选区。
                return
            }
            if activeDisplayID != displayID {
                switchActivePanel(to: panel)
            }
            axQueryTask?.cancel()
            dragOperation = .creatingSelection(startViewPoint: viewPoint)

        case .adjusting:
            guard displayID == activeDisplayID,
                  let currentRect = panel.overlayView.currentSelectionViewRect
            else {
                return
            }

            if let handle = panel.overlayView.hitTestHandle(at: viewPoint) {
                cancelActiveRedaction()
                dragOperation = .resizingSelection(handle: handle, startViewPoint: viewPoint, initialRect: currentRect)
                toolbarPanel.orderOut(nil)
            } else if currentRect.contains(viewPoint) {
                cancelActiveRedaction()
                dragOperation = .movingSelection(startViewPoint: viewPoint, initialRect: currentRect)
                toolbarPanel.orderOut(nil)
                NSCursor.closedHand.set()
            }

        case .annotating:
            guard displayID == activeDisplayID,
                  let currentRect = panel.overlayView.currentSelectionViewRect
            else {
                return
            }
            // 在标注态若直接拖到 8 控点，依然允许微调选区。
            if let handle = panel.overlayView.hitTestHandle(at: viewPoint) {
                cancelActiveRedaction()
                dragOperation = .resizingSelection(handle: handle, startViewPoint: viewPoint, initialRect: currentRect)
                toolbarPanel.orderOut(nil)
            } else if isShowingOCROverlay, currentRect.contains(viewPoint),
                      panel.overlayView.canvasHostView?.shouldInterceptPoint?(viewPoint) == true {
                // OCR 文本选择由 CanvasView 处理，但选区边缘仍保留八向缩放。
            }
        }
    }

    private func handleMouseDragged(in panel: OverlayPanel, viewPoint: CGPoint, event: NSEvent) {
        guard let dragOperation else { return }
        let bounds = panel.overlayView.bounds
        let clampedPoint = CGPoint(
            x: min(max(viewPoint.x, bounds.minX), bounds.maxX),
            y: min(max(viewPoint.y, bounds.minY), bounds.maxY)
        )

        switch dragOperation {
        case let .creatingSelection(startViewPoint):
            let dragRect = CGRect(
                x: min(startViewPoint.x, clampedPoint.x),
                y: min(startViewPoint.y, clampedPoint.y),
                width: abs(clampedPoint.x - startViewPoint.x),
                height: abs(clampedPoint.y - startViewPoint.y)
            )
            if dragRect.width >= 4 || dragRect.height >= 4 {
                panel.overlayView.renderSelectionState(
                    selectionViewRect: dragRect,
                    showsHandles: false,
                    magnifierCursorPoint: clampedPoint
                )
            }

        case let .movingSelection(startViewPoint, initialRect):
            let dx = clampedPoint.x - startViewPoint.x
            let dy = clampedPoint.y - startViewPoint.y
            let movedX = min(max(initialRect.minX + dx, bounds.minX), bounds.maxX - initialRect.width)
            let movedY = min(max(initialRect.minY + dy, bounds.minY), bounds.maxY - initialRect.height)
            let updatedRect = CGRect(x: movedX, y: movedY, width: initialRect.width, height: initialRect.height)
            panel.overlayView.renderSelectionState(
                selectionViewRect: updatedRect,
                showsHandles: true,
                magnifierCursorPoint: nil
            )
            panel.overlayView.updateMountedCanvas(frame: updatedRect, interactive: false, hidden: true)

        case let .resizingSelection(handle, startViewPoint, initialRect):
            let resized = handle.resizedRect(
                initialRect: initialRect,
                startViewPoint: startViewPoint,
                cursorPoint: clampedPoint,
                bounds: bounds
            )
            panel.overlayView.renderSelectionState(
                selectionViewRect: resized,
                showsHandles: true,
                magnifierCursorPoint: clampedPoint
            )
            panel.overlayView.updateMountedCanvas(frame: resized, interactive: false, hidden: true)
        }
    }

    private func handleMouseUp(in panel: OverlayPanel, viewPoint: CGPoint, event: NSEvent) {
        guard let finishedOp = dragOperation else { return }
        dragOperation = nil
        let bounds = panel.overlayView.bounds
        let clampedPoint = CGPoint(
            x: min(max(viewPoint.x, bounds.minX), bounds.maxX),
            y: min(max(viewPoint.y, bounds.minY), bounds.maxY)
        )

        switch finishedOp {
        case let .creatingSelection(startViewPoint):
            let dist = hypot(clampedPoint.x - startViewPoint.x, clampedPoint.y - startViewPoint.y)
            let confirmedViewRect: CGRect
            if dist < 4 {
                // 单击确认当前吸附的窗口/AX 元素；若未吸附任何窗口则全屏定格选区。
                confirmedViewRect = resolvedSnapViewRect(in: panel)
            } else {
                confirmedViewRect = CGRect(
                    x: min(startViewPoint.x, clampedPoint.x),
                    y: min(startViewPoint.y, clampedPoint.y),
                    width: max(4, abs(clampedPoint.x - startViewPoint.x)),
                    height: max(4, abs(clampedPoint.y - startViewPoint.y))
                )
            }
            handleConfirmedSelection(confirmedViewRect, in: panel)

        case let .movingSelection(startViewPoint, initialRect):
            let dx = clampedPoint.x - startViewPoint.x
            let dy = clampedPoint.y - startViewPoint.y
            let movedX = min(max(initialRect.minX + dx, bounds.minX), bounds.maxX - initialRect.width)
            let movedY = min(max(initialRect.minY + dy, bounds.minY), bounds.maxY - initialRect.height)
            let finalRect = CGRect(x: movedX, y: movedY, width: initialRect.width, height: initialRect.height)
            commitSelectionGeometryChange(finalRect, in: panel, preserveOCRTextOverlay: true)
            NSCursor.openHand.set()

        case let .resizingSelection(handle, startViewPoint, initialRect):
            let finalRect = handle.resizedRect(
                initialRect: initialRect,
                startViewPoint: startViewPoint,
                cursorPoint: clampedPoint,
                bounds: bounds
            )
            commitSelectionGeometryChange(finalRect, in: panel, preserveOCRTextOverlay: true)
        }
    }

    // MARK: - 选区确认与共享画布挂载

    private func handleConfirmedSelection(_ rawViewRect: CGRect, in panel: OverlayPanel) {
        switch mode {
        case .standard:
            confirmInitialSelection(rawViewRect, in: panel, allowAutoFastRedaction: true)

        case .aiRedact:
            confirmInitialSelection(rawViewRect, in: panel, allowAutoFastRedaction: false)
            let activePreset = presetStore.presets.first { $0.id == selectedPresetID }
            performAIRedaction(preset: activePreset, customDirective: nil)

        case .ocr:
            confirmInitialSelection(rawViewRect, in: panel, allowAutoFastRedaction: false)
            performOCRCopy()

        case .pin:
            performDirectPin(forViewRect: rawViewRect, in: panel)

        case .quickSave:
            performDirectQuickSave(forViewRect: rawViewRect, in: panel)

        case .assistant:
            performDirectOpenAssistant(forViewRect: rawViewRect, in: panel)
        }
    }

    private func confirmInitialSelection(
        _ rawViewRect: CGRect,
        in panel: OverlayPanel,
        allowAutoFastRedaction: Bool = true
    ) {
        let pixelRect = panel.overlayView.pixelRect(from: rawViewRect)
        guard pixelRect.rect.width >= 2, pixelRect.rect.height >= 2 else { return }

        cancelActiveRedaction()
        let alignedViewRect = panel.overlayView.viewRect(from: pixelRect)
        let newDocument = CaptureDocument(frame: panel.overlayView.frameData, cropRect: pixelRect)
        document = newDocument
        lastOCRResult = nil
        isShowingOCROverlay = false
        isAutoRedactionSuppressed = false
        cachedFastSuggestions = []
        fastChannelCropRect = nil
        hasCompletedSemanticForCurrentCrop = false
        lastSemanticSignature = nil
        accumulatedSuggestions = []
        lastCustomDirective = nil

        let canvas = CanvasView(document: newDocument, renderer: renderer, frame: alignedViewRect)
        canvas.displayCropOnly = true
        canvas.showsRedactionOverlays = true
        canvas.activeTool = .select
        canvas.onDocumentEdited = { [weak self] in
            self?.syncUndoRedoState()
        }
        canvasView = canvas
        activeTool = nil
        phase = .adjusting

        panel.overlayView.renderSelectionState(
            selectionViewRect: alignedViewRect,
            showsHandles: true,
            magnifierCursorPoint: nil
        )
        panel.overlayView.mountCanvas(
            canvas,
            in: alignedViewRect,
            interactive: false,
            shouldInterceptPoint: { [weak self, weak panel] overlayViewPoint in
                guard let self, let panel else { return false }
                return self.shouldCanvasIntercept(overlayViewPoint: overlayViewPoint, in: panel)
            }
        )

        for other in orderedPanels where other !== panel {
            other.overlayView.renderInactiveDimState()
        }

        // 同步手动打码笔初始风格，展示悬浮工具栏并预热本地语义大模型会话。
        toolbarPanel.setDefaultRedactionStyle(settingsStore.settings.defaultRedactionStyle)
        toolbarPanel.setSelectedTool(nil)
        toolbarPanel.hideStatus()
        syncUndoRedoState()
        positionAndShowToolbar(for: alignedViewRect, in: panel)

        if let defaultPipeline = redactionPipeline as? DefaultRedactionPipeline {
            Task { await defaultPipeline.prewarmSemanticEngine() }
        }

        // 开启「选区后自动快速打码」时立即后台静默运行快速通道。
        if allowAutoFastRedaction, settingsStore.settings.autoFastRedactOnSelection {
            performAutoFastRedaction(for: newDocument)
        }
    }

    /// 决定选区内点击是否应交由 `CanvasView` 处理：
    /// - 命中 8 缩放控点时始终透传给 `OverlayView` 调整选区边界；
    /// - 绘制工具激活时全部交由 `CanvasView`；
    /// - 默认无激活工具（智能选择与调整态）时，命中已有矢量标注或打码建议框交由 `CanvasView(.select)` 选中/拖动/切换，点击空白处透传拖动整个选区。
    private func shouldCanvasIntercept(overlayViewPoint: NSPoint, in panel: OverlayPanel) -> Bool {
        if panel.overlayView.hitTestHandle(at: overlayViewPoint) != nil {
            return false
        }
        if isShowingOCROverlay {
            return true
        }
        if activeTool != nil {
            return true
        }
        guard let canvasView, let document else { return false }
        let canvasLocalPoint = canvasView.convert(overlayViewPoint, from: panel.overlayView)
        guard canvasView.imageDisplayRect.contains(canvasLocalPoint) else { return false }

        let pixelPt = canvasView.pixelPoint(from: canvasLocalPoint)
        let hitTolerance = max(8.0, 8.0 * panel.overlayView.scaleFactor)
        if document.annotations.reversed().contains(where: { $0.hitTest(point: pixelPt, tolerance: hitTolerance) }) {
            return true
        }
        if canvasView.showsRedactionOverlays,
           document.redactions.reversed().contains(where: { item in
               item.regions.contains { $0.rect.contains(pixelPt) }
           })
        {
            return true
        }
        return false
    }

    private func commitSelectionGeometryChange(
        _ rawViewRect: CGRect,
        in panel: OverlayPanel,
        preserveOCRTextOverlay: Bool = false
    ) {
        guard let document else { return }
        let pixelRect = panel.overlayView.pixelRect(from: rawViewRect)
        guard pixelRect.rect.width >= 2, pixelRect.rect.height >= 2 else { return }

        cancelActiveRedaction()
        let geometryChanged = (pixelRect != document.cropRect)
        let alignedViewRect = panel.overlayView.viewRect(from: pixelRect)

        if geometryChanged {
            document.performGroupedEdits {
                document.apply(.setCropRect(pixelRect))
                // 选区变化后清理过期自动建议，完整保留用户手动标注与手动打码。
                document.apply(.replaceSuggestions([]))
            }
            lastOCRResult = nil
            if isShowingOCROverlay, !preserveOCRTextOverlay { stopOCRSelection() }
            isAutoRedactionSuppressed = false
            cachedFastSuggestions = []
            fastChannelCropRect = nil
            hasCompletedSemanticForCurrentCrop = false
            lastSemanticSignature = nil
            accumulatedSuggestions = []
            toolbarPanel.hideStatus()
        }
        syncUndoRedoState()

        let isCanvasInteractive = (phase == .annotating) || isShowingOCROverlay
        panel.overlayView.renderSelectionState(
            selectionViewRect: alignedViewRect,
            showsHandles: true,
            magnifierCursorPoint: nil
        )
        panel.overlayView.updateMountedCanvas(frame: alignedViewRect, interactive: isCanvasInteractive, hidden: false)
        positionAndShowToolbar(for: alignedViewRect, in: panel)
        if geometryChanged, isShowingOCROverlay { performOCRCopy() }

        if settingsStore.settings.autoFastRedactOnSelection,
           geometryChanged || fastChannelCropRect != document.cropRect
        {
            performAutoFastRedaction(for: document)
        } else if geometryChanged {
            toolbarPanel.setAutoRedactToggleState(hasAutoRedaction: false, isSuppressed: false)
        }
    }

    private func positionAndShowToolbar(for selectionViewRect: CGRect, in panel: OverlayPanel) {
        let selectionAppKit = panel.overlayView.appKitScreenRect(from: selectionViewRect)
        let screenAppKit = panel.overlayView.frameData.geometry.appKitFrame.rect
        toolbarPanel.reposition(relativeTo: selectionAppKit, in: screenAppKit)
        toolbarPanel.orderFrontRegardless()
    }


    private func resetToSelecting(in panel: OverlayPanel) {
        cancelActiveRedaction()
        ocrCopyTask?.cancel()
        ocrCopyTask = nil

        toolbarPanel.dismissPopovers()
        toolbarPanel.orderOut(nil)
        toolbarPanel.setSelectedTool(nil)
        toolbarPanel.setAutoRedactToggleState(hasAutoRedaction: false, isSuppressed: false)

        panel.overlayView.unmountCanvas()
        canvasView = nil
        document = nil
        activeTool = nil
        lastOCRResult = nil
        isShowingOCROverlay = false
        isAutoRedactionSuppressed = false
        cachedFastSuggestions = []
        fastChannelCropRect = nil
        hasCompletedSemanticForCurrentCrop = false
        lastSemanticSignature = nil
        accumulatedSuggestions = []
        lastCustomDirective = nil
        phase = .selecting

        let mouseAppKit = NSEvent.mouseLocation
        let windowPt = panel.convertPoint(fromScreen: mouseAppKit)
        let localPt = panel.overlayView.convert(windowPt, from: nil)
        handleMouseMoved(in: panel, viewPoint: localPt)
        showModeBannerIfNeeded(on: panel)
    }

    private func cancelActiveRedaction() {
        redactionTask?.cancel()
        redactionTask = nil
        redactionGeneration &+= 1
        toolbarPanel.setRedacting(false)
    }

    // MARK: - 键盘与分级取消

    private func handleFlagsChanged(_ event: NSEvent, in panel: OverlayPanel) {
        guard phase == .selecting, dragOperation == nil, !isRunningDirectAction else { return }
        guard panel.overlayView.frameData.displayID == activeDisplayID else { return }
        // 仅在 Shift 按下瞬间触发，避免松开重复触发。
        guard event.keyCode == 0x38 || event.keyCode == 0x3C,
              event.modifierFlags.contains(.shift)
        else {
            return
        }

        if axHierarchy.count > 1 {
            axHierarchyIndex = (axHierarchyIndex + 1) % axHierarchy.count
            refreshSelectingVisuals(in: panel, cursorViewPoint: lastCursorViewPoint)
        } else {
            panel.overlayView.magnifierView.toggleColorFormat()
        }
    }

    private func handleKeyDown(_ event: NSEvent, in panel: OverlayPanel) -> Bool {
        if isRunningDirectAction {
            if UInt32(event.keyCode) == HotKeyDescriptor.KeyCode.escape {
                handleSecondaryCancel(in: panel)
                return true
            }
            return true
        }

        let modifiers = Self.shortcutModifiers(from: event.modifierFlags)
        let shortcutPhase: OverlayShortcutPhase = switch phase {
        case .selecting: .selecting
        case .adjusting: .adjusting
        case .annotating: .annotating
        }
        if isShowingOCROverlay,
           event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "c"
        {
            if !copySelectedOCRIfAvailable() {
                toolbarPanel.showStatus("请先选择要复制的文字", isProgress: false, tone: .neutral, autoDismissAfter: 1.8)
            }
            return true
        }
        let context = OverlayShortcutContext(
            phase: shortcutPhase,
            mode: mode,
            isDragging: dragOperation != nil,
            hasSelectedAnnotation: canvasView?.selectedAnnotationID != nil,
            activeToolIsStyleAdjustable: activeTool != nil && activeTool?.isRedactionTool == false
        )

        guard let command = OverlayShortcutResolver.resolve(
            keyCode: UInt32(event.keyCode),
            modifiers: modifiers,
            context: context
        ) else {
            return false
        }

        executeShortcutCommand(command, in: panel)
        return true
    }

    private func executeShortcutCommand(_ command: OverlayShortcutCommand, in panel: OverlayPanel) {
        switch command {
        case .cancel:
            handleSecondaryCancel(in: panel)

        case .confirmCopy:
            if phase == .selecting {
                let targetPanel = activePanel() ?? panel
                axQueryTask?.cancel()
                let snapRect = resolvedSnapViewRect(in: targetPanel)
                if mode == .standard {
                    performDirectSnapCopyAndFinish(in: targetPanel)
                } else {
                    handleConfirmedSelection(snapRect, in: targetPanel)
                }
            } else {
                performCopyAndFinish()
            }

        case let .save(quickSave):
            if phase == .selecting {
                let targetPanel = activePanel() ?? panel
                axQueryTask?.cancel()
                confirmInitialSelection(
                    resolvedSnapViewRect(in: targetPanel),
                    in: targetPanel,
                    allowAutoFastRedaction: false
                )
            }
            performSave(quickSave: quickSave)

        case .selectFullScreen:
            let targetPanel = activePanel() ?? panel
            axQueryTask?.cancel()
            handleConfirmedSelection(targetPanel.overlayView.bounds, in: targetPanel)

        case .undo:
            performUndo()

        case .redo:
            performRedo()

        case .copyPixelColor:
            let copied = panel.overlayView.magnifierView.copyCurrentColorToPasteboard()
            panel.overlayView.magnifierView.shortcutHint = "已复制 \(copied)"
            BlinkLog.ui.info("copied pixel color \(copied) to pasteboard")

        case .deleteSelectedAnnotation:
            canvasView?.deleteSelectedAnnotation()
            syncUndoRedoState()

        case let .nudgeSelection(dx, dy):
            guard let document, let activePanel = activePanel() else { return }
            nudgeSelection(
                byPixelDelta: CGPoint(x: CGFloat(dx), y: CGFloat(dy)),
                document: document,
                in: activePanel
            )

        case let .toggleTool(shortcutTool):
            ensureSelectionLocked(in: panel, allowAutoFastRedaction: true)
            let nextTool: CanvasTool?
            if shortcutTool == .redactionBrush {
                nextTool = (activeTool?.isRedactionTool == true) ? nil : toolbarPanel.activeRedactionTool
            } else {
                let target = Self.canvasTool(for: shortcutTool, fallbackRedaction: toolbarPanel.activeRedactionTool)
                nextTool = (activeTool == target) ? nil : target
            }
            setActiveTool(nextTool)

        case .activateOrCycleRedactionBrush:
            ensureSelectionLocked(in: panel, allowAutoFastRedaction: true)
            if activeTool?.isRedactionTool == true {
                let nextTool = toolbarPanel.cycleRedactionStyle()
                setActiveTool(nextTool)
                let styleName = nextTool.redactionStyle?.localizedDisplayName ?? "马赛克"
                toolbarPanel.showStatus(
                    "打码笔：\(styleName)",
                    isProgress: false,
                    tone: .neutral,
                    autoDismissAfter: 1.4
                )
            } else {
                setActiveTool(toolbarPanel.activeRedactionTool)
            }

        case .exitToolToSelect:
            setActiveTool(nil)

        case let .adjustStyleSize(increase):
            guard let updated = toolbarPanel.adjustCurrentStyleSize(increase: increase) else { return }
            canvasView?.currentStyle = updated
            let isFontTool = (activeTool == .text || activeTool == .counter)
            let message = isFontTool
                ? "字号：\(Int(updated.fontSize.rounded())) px"
                : "线宽：\(Int(updated.lineWidth.rounded())) px"
            toolbarPanel.showStatus(message, isProgress: false, tone: .neutral, autoDismissAfter: 1.2)

        case .runOCRCopy:
            ensureSelectionLocked(in: panel, allowAutoFastRedaction: false)
            performOCRButtonAction()

        case .runAIRedaction:
            ensureSelectionLocked(in: panel, allowAutoFastRedaction: false)
            let activePreset = presetStore.presets.first { $0.id == selectedPresetID }
            performAIRedaction(preset: activePreset, customDirective: nil)

        case .openCustomDirective:
            ensureSelectionLocked(in: panel, allowAutoFastRedaction: false)
            toolbarPanel.presentCustomDirectivePopover()

        case .toggleOriginalPreview:
            toggleOriginalPreview()

        case .pinSelection:
            if phase == .selecting {
                let targetPanel = activePanel() ?? panel
                axQueryTask?.cancel()
                performDirectPin(forViewRect: resolvedSnapViewRect(in: targetPanel), in: targetPanel)
            } else {
                performPin()
            }

        case .openAssistant:
            if phase == .selecting {
                let targetPanel = activePanel() ?? panel
                axQueryTask?.cancel()
                performDirectOpenAssistant(forViewRect: resolvedSnapViewRect(in: targetPanel), in: targetPanel)
            } else {
                performOpenAssistant()
            }
        }
    }

    private func ensureSelectionLocked(in panel: OverlayPanel, allowAutoFastRedaction: Bool) {
        guard phase == .selecting else { return }
        let targetPanel = activePanel() ?? panel
        axQueryTask?.cancel()
        confirmInitialSelection(
            resolvedSnapViewRect(in: targetPanel),
            in: targetPanel,
            allowAutoFastRedaction: allowAutoFastRedaction
        )
    }

    private func toggleOriginalPreview() {
        guard let canvasView, let document else { return }
        if !canvasView.previewsOriginalWithoutRedactions,
           !document.redactions.contains(where: \.isEnabled)
        {
            toolbarPanel.showStatus("当前无已启用打码", isProgress: false, tone: .neutral, autoDismissAfter: 1.8)
            return
        }
        canvasView.previewsOriginalWithoutRedactions.toggle()
        if canvasView.previewsOriginalWithoutRedactions != isAutoRedactionSuppressed {
            isAutoRedactionSuppressed = canvasView.previewsOriginalWithoutRedactions
            toolbarPanel.setAutoRedactToggleState(
                hasAutoRedaction: document.redactions.contains(where: { !$0.isManual }),
                isSuppressed: isAutoRedactionSuppressed
            )
        }
        if canvasView.previewsOriginalWithoutRedactions {
            toolbarPanel.showStatus(
                "原图对比中（按 H 恢复，导出仍保留打码）",
                isProgress: false,
                tone: .neutral,
                autoDismissAfter: nil
            )
        } else {
            toolbarPanel.showStatus("已恢复打码预览", isProgress: false, tone: .neutral, autoDismissAfter: 1.6)
        }
    }

    private func copySelectedOCRIfAvailable() -> Bool {
        guard isShowingOCROverlay, let canvasView, let copied = canvasView.copySelectedOCRText() else {
            return false
        }
        toolbarPanel.showStatus(
            "已复制选中文字（\(copied.count) 字）",
            isProgress: false,
            tone: .success,
            autoDismissAfter: 2.4
        )
        return true
    }

    private static func shortcutModifiers(from flags: NSEvent.ModifierFlags) -> OverlayShortcutModifiers {
        var result: OverlayShortcutModifiers = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.control) { result.insert(.control) }
        return result
    }

    private static func canvasTool(
        for shortcutTool: OverlayShortcutTool,
        fallbackRedaction: CanvasTool
    ) -> CanvasTool {
        switch shortcutTool {
        case .rect: .rect
        case .ellipse: .ellipse
        case .arrow: .arrow
        case .pen: .pen
        case .redactionBrush: fallbackRedaction
        case .text: .text
        case .counter: .counter
        }
    }

    private func nudgeSelection(byPixelDelta delta: CGPoint, document: CaptureDocument, in panel: OverlayPanel) {
        let fullSize = document.frame.fullPixelRect.rect.size
        var rect = document.cropRect.rect
        rect.origin.x = min(max(rect.origin.x + delta.x, 0), fullSize.width - rect.width)
        rect.origin.y = min(max(rect.origin.y + delta.y, 0), fullSize.height - rect.height)
        let nudgedPixelRect = PixelRect(rect)
        guard nudgedPixelRect != document.cropRect else { return }

        document.apply(.setCropRect(nudgedPixelRect))
        syncUndoRedoState()

        let viewRect = panel.overlayView.viewRect(from: nudgedPixelRect)
        panel.overlayView.renderSelectionState(
            selectionViewRect: viewRect,
            showsHandles: true,
            magnifierCursorPoint: nil
        )
        panel.overlayView.updateMountedCanvas(frame: viewRect, interactive: isShowingOCROverlay, hidden: false)
        positionAndShowToolbar(for: viewRect, in: panel)
        if isShowingOCROverlay { performOCRCopy() }
    }

    private func handleSecondaryCancel(in panel: OverlayPanel) {
        if isShowingOCROverlay {
            stopOCRSelection()
            return
        }
        if isRunningDirectAction {
            ocrCopyTask?.cancel()
            ocrCopyTask = nil
            isRunningDirectAction = false
            dismiss()
            onCancelled?()
            return
        }

        switch phase {
        case .annotating:
            // 先提交或取消内联文字，再退出当前绘制工具返回默认智能选择/选区调整态。
            canvasView?.cancelPendingTextEdit()
            setActiveTool(nil)

        case .adjusting:
            if canvasView?.selectedAnnotationID != nil {
                // 若智能选择态下正选中某条矢量标注，先取消选中而不立即清空选区。
                canvasView?.activeTool = .rect
                canvasView?.activeTool = .select
                return
            }
            resetToSelecting(in: panel)

        case .selecting:
            dismiss()
            onCancelled?()
        }
    }

    // MARK: - 工具栏动作处理

    private func configureToolbarCallbacks() {
        toolbarPanel.onSelectTool = { [weak self] tool in
            self?.setActiveTool(tool)
        }

        toolbarPanel.onStyleChanged = { [weak self] style in
            self?.canvasView?.currentStyle = style
        }

        toolbarPanel.onUndo = { [weak self] in
            self?.performUndo()
        }

        toolbarPanel.onRedo = { [weak self] in
            self?.performRedo()
        }

        toolbarPanel.onOCR = { [weak self] in
            self?.performOCRButtonAction()
        }

        toolbarPanel.onSelectPreset = { [weak self] presetID in
            self?.selectedPresetID = presetID
        }

        toolbarPanel.onAIRedact = { [weak self] preset, directive in
            self?.performAIRedaction(preset: preset, customDirective: directive)
        }

        toolbarPanel.onToggleAutoRedaction = { [weak self] in
            self?.toggleAutoRedaction()
        }

        toolbarPanel.onDirectivePopoverClosed = { [weak self] in
            guard let self, !self.isDismissed, let activePanel = self.activePanel() else { return }
            activePanel.makeKeyAndOrderFront(nil)
            if self.phase == .annotating, let canvasView = self.canvasView {
                activePanel.makeFirstResponder(canvasView)
            } else {
                activePanel.makeFirstResponder(activePanel.overlayView)
            }
        }

        toolbarPanel.onPin = { [weak self] in
            self?.performPin()
        }

        toolbarPanel.onOpenAssistant = { [weak self] in
            self?.performOpenAssistant()
        }

        toolbarPanel.onSave = { [weak self] quickSave in
            self?.performSave(quickSave: quickSave)
        }

        toolbarPanel.onCopy = { [weak self] in
            self?.performCopyAndFinish()
        }

        toolbarPanel.onCancel = { [weak self] in
            self?.dismiss()
            self?.onCancelled?()
        }
    }

    private func setActiveTool(_ tool: CanvasTool?) {
        let normalized: CanvasTool? = (tool == .select) ? nil : tool
        if normalized != nil, isShowingOCROverlay { stopOCRSelection() }
        activeTool = normalized
        toolbarPanel.setSelectedTool(normalized)

        guard let activePanel = activePanel() else { return }

        if let normalized {
            phase = .annotating
            canvasView?.activeTool = normalized
            if let rect = activePanel.overlayView.currentSelectionViewRect {
                activePanel.overlayView.updateMountedCanvas(frame: rect, interactive: true, hidden: false)
            }
            if let canvasView {
                activePanel.makeFirstResponder(canvasView)
            }
        } else {
            phase = .adjusting
            canvasView?.commitPendingTextEdit()
            // 无激活绘制工具时画布保持 `.select` 智能选择态，配合命中谓词按需响应标注与打码框。
            canvasView?.activeTool = .select
            if let rect = activePanel.overlayView.currentSelectionViewRect {
                activePanel.overlayView.updateMountedCanvas(frame: rect, interactive: false, hidden: false)
            }
            activePanel.makeFirstResponder(activePanel.overlayView)
        }
    }

    private func performUndo() {
        guard let document, document.undoManager.canUndo else { return }
        document.undoManager.undo()
        syncAfterUndoRedo()
    }

    /// 自动打码结果存在时，允许用户暂时取消效果并再次恢复；沙盒效果由 CanvasView 统一渲染。
    private func toggleAutoRedaction() {
        guard let document,
              let canvasView,
              document.redactions.contains(where: { !$0.isManual })
        else { return }

        isAutoRedactionSuppressed.toggle()
        canvasView.previewsOriginalWithoutRedactions = isAutoRedactionSuppressed
        canvasView.needsDisplay = true
        toolbarPanel.setAutoRedactToggleState(
            hasAutoRedaction: true,
            isSuppressed: isAutoRedactionSuppressed
        )
        toolbarPanel.showStatus(
            isAutoRedactionSuppressed
                ? "已取消自动打码（可再次点击恢复）"
                : "已恢复自动打码",
            isProgress: false,
            tone: isAutoRedactionSuppressed ? .neutral : .success,
            autoDismissAfter: 2.2
        )
    }

    private func performRedo() {
        guard let document, document.undoManager.canRedo else { return }
        document.undoManager.redo()
        syncAfterUndoRedo()
    }

    private func syncAfterUndoRedo() {
        syncUndoRedoState()
        guard let document, let activePanel = activePanel() else { return }
        let aligned = activePanel.overlayView.viewRect(from: document.cropRect)
        activePanel.overlayView.renderSelectionState(
            selectionViewRect: aligned,
            showsHandles: true,
            magnifierCursorPoint: nil
        )
        activePanel.overlayView.updateMountedCanvas(
            frame: aligned,
            interactive: phase == .annotating || isShowingOCROverlay,
            hidden: false
        )
        positionAndShowToolbar(for: aligned, in: activePanel)
        if isShowingOCROverlay { performOCRCopy() }
        canvasView?.needsDisplay = true
    }

    private func syncUndoRedoState() {
        let canUndo = document?.undoManager.canUndo ?? false
        let canRedo = document?.undoManager.canRedo ?? false
        toolbarPanel.updateUndoRedoState(canUndo: canUndo, canRedo: canRedo)
    }

    // MARK: - 一键 OCR 复制与一键 AI 打码

    private func performOCRButtonAction() {
        if isShowingOCROverlay {
            stopOCRSelection()
        } else {
            performOCRCopy()
        }
    }

    private func stopOCRSelection() {
        ocrCopyTask?.cancel()
        ocrCopyTask = nil
        isShowingOCROverlay = false
        document?.setOCRTextLines([])
        canvasView?.isOCRSelectionEnabled = false
        toolbarPanel.hideStatus()
        if let panel = activePanel(), let rect = panel.overlayView.currentSelectionViewRect {
            panel.overlayView.updateMountedCanvas(frame: rect, interactive: phase == .annotating)
            if phase == .adjusting { panel.makeFirstResponder(panel.overlayView) }
        }
    }

    private func performOCRCopy() {
        guard let document else { return }
        ocrCopyTask?.cancel()
        if activeTool != nil { setActiveTool(nil) }
        isShowingOCROverlay = true
        document.setOCRTextLines([])
        canvasView?.isOCRSelectionEnabled = true
        if let panel = activePanel(), let rect = panel.overlayView.currentSelectionViewRect {
            panel.overlayView.updateMountedCanvas(frame: rect, interactive: true)
            panel.makeFirstResponder(canvasView)
        }
        toolbarPanel.showStatus("正在识别文字…", isProgress: true, tone: .neutral, autoDismissAfter: nil)

        let image = document.frame.image
        let cropRect = document.cropRect
        let pipeline = redactionPipeline

        ocrCopyTask = Task { [weak self] in
            guard let self else { return }
            do {
                let ocrResult = try await self.recognizeOCR(
                    in: image,
                    cropRect: cropRect,
                    pipeline: pipeline
                )
                guard !Task.isCancelled, !self.isDismissed, self.isShowingOCROverlay,
                      self.document === document, document.cropRect == cropRect else { return }

                guard !ocrResult.lines.isEmpty else {
                    self.stopOCRSelection()
                    self.toolbarPanel.showStatus("未识别到文字", isProgress: false, tone: .neutral, autoDismissAfter: 2.5)
                    return
                }

                self.lastOCRResult = ocrResult
                self.isShowingOCROverlay = true
                let overlayLines = ocrResult.lines.map {
                    OCRTextOverlayLine(id: $0.index, text: $0.text, pixelRect: $0.bounds)
                }
                document.setOCRTextLines(overlayLines)
                self.canvasView?.refreshOCRSelection()
                if let panel = self.activePanel(),
                   let rect = panel.overlayView.currentSelectionViewRect {
                    panel.overlayView.updateMountedCanvas(
                        frame: rect,
                        interactive: true,
                        hidden: false
                    )
                    panel.makeFirstResponder(self.canvasView)
                }
                self.toolbarPanel.showStatus(
                    "已渲染识别文字 · 拖动选择，⌘C 复制",
                    isProgress: false,
                    tone: .success,
                    autoDismissAfter: 3.2
                )
                BlinkLog.ui.info("rendered ocr text (\(ocrResult.lines.count) lines)")
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, !self.isDismissed, self.isShowingOCROverlay else { return }
                self.stopOCRSelection()
                BlinkLog.ui.error("ocr copy failed: \(error.localizedDescription)")
                self.toolbarPanel.showStatus("文字识别失败", isProgress: false, tone: .warning, autoDismissAfter: 3.0)
            }
        }
    }

    /// 使用与打码管线一致的识别结果坐标；没有语义管线时回退到 Apple Vision。
    private func recognizeOCR(
        in image: CGImage,
        cropRect: PixelRect,
        pipeline: any RedactionPipeline
    ) async throws -> OCRResult {
        if let defaultPipeline = pipeline as? DefaultRedactionPipeline {
            return try await defaultPipeline.recognize(in: image, cropRect: cropRect)
        }
        let service = VisionOCRService()
        return try await service.recognize(
            in: image,
            cropRect: cropRect,
            languages: ["zh-Hans", "zh-Hant", "en-US"],
            usesLanguageCorrection: true
        )
    }

    /// 选区确认或调整后在后台静默运行快速通道打码：不弹进度条、0 命中完全静默，同时预热 OCR 与快速检测缓存。
    private func performAutoFastRedaction(for document: CaptureDocument) {
        cancelActiveRedaction()
        redactionGeneration &+= 1
        let generation = redactionGeneration
        isAutoRedactionSuppressed = false
        toolbarPanel.setAutoRedactToggleState(hasAutoRedaction: false, isSuppressed: false)

        var config = RedactionConfig(settings: settingsStore.settings)
        config.enableSemanticAI = false

        let targetCropRect = document.cropRect
        let request = RedactionRequest(
            documentID: document.id,
            image: document.frame.image,
            cropRect: targetCropRect,
            config: config,
            preset: nil,
            customDirective: nil,
            skipFastChannel: false
        )

        var fastSuggestions: [RedactionSuggestion] = []

        redactionTask = Task { [weak self] in
            guard let self else { return }

            do {
                for try await event in self.redactionPipeline.run(request) {
                    guard !Task.isCancelled, !self.isDismissed, self.redactionGeneration == generation else { return }
                    guard self.document?.id == document.id, self.document?.cropRect == targetCropRect else {
                        return
                    }

                    switch event {
                    case let .ocrCompleted(ocr):
                        self.lastOCRResult = ocr

                    case let .suggestions(batch, stage):
                        guard stage == .fast else { continue }
                        let deduplicated = Self.deduplicateSuggestions(batch)
                        fastSuggestions = deduplicated
                        self.cachedFastSuggestions = deduplicated
                        self.accumulatedSuggestions = deduplicated
                        document.apply(.replaceSuggestions(deduplicated))
                        self.isAutoRedactionSuppressed = false
                        self.toolbarPanel.setAutoRedactToggleState(
                            hasAutoRedaction: !deduplicated.isEmpty,
                            isSuppressed: false
                        )
                        self.canvasView?.needsDisplay = true
                        self.syncUndoRedoState()

                    case let .skippedLines(indices, _):
                        BlinkLog.ui.debug("auto fast redaction skipped \(indices.count) lines")

                    case let .degraded(reason):
                        BlinkLog.ui.debug("auto fast redaction degraded: \(reason.shortMessage)")

                    case .finished:
                        if self.lastOCRResult != nil {
                            self.fastChannelCropRect = targetCropRect
                        }
                        if !fastSuggestions.isEmpty {
                            let summary = Self.formatCategorySummary(from: fastSuggestions)
                            let message = summary.isEmpty
                                ? "已自动打码 \(fastSuggestions.count) 处 · 点击可取消"
                                : "已自动打码 \(fastSuggestions.count) 处（\(summary)）· 点击可取消"
                            self.toolbarPanel.setAutoRedactToggleState(
                                hasAutoRedaction: true,
                                isSuppressed: self.isAutoRedactionSuppressed
                            )
                            self.toolbarPanel.showStatus(
                                message,
                                isProgress: false,
                                tone: .success,
                                autoDismissAfter: 2.4
                            )
                        }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                BlinkLog.ui.debug("auto fast redaction failed silently: \(error.localizedDescription)")
            }
        }
    }

    private func performAIRedaction(preset: PromptPreset?, customDirective: String?) {
        guard let document else { return }
        redactionTask?.cancel()
        redactionGeneration &+= 1
        let generation = redactionGeneration
        isAutoRedactionSuppressed = false
        toolbarPanel.setAutoRedactToggleState(hasAutoRedaction: false, isSuppressed: false)
        if canvasView?.previewsOriginalWithoutRedactions == true {
            canvasView?.previewsOriginalWithoutRedactions = false
        }
        let trimmedDirective = customDirective?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedDirective = (trimmedDirective?.isEmpty == false) ? trimmedDirective : nil
        lastCustomDirective = normalizedDirective
        if let preset {
            selectedPresetID = preset.id
        }

        let effectivePreset = preset ?? presetStore.presets.first { $0.id == selectedPresetID }
        let targetCropRect = document.cropRect
        let config = RedactionConfig(settings: settingsStore.settings)
        let semanticSignature = SemanticRunSignature(
            presetID: effectivePreset?.id,
            customDirective: normalizedDirective
        )

        // 当前选区已完成自动/历史快速打码且存在 OCR 缓存时，首次或变更预设/指令直接跳过快速通道 0ms 直奔语义推理。
        let canReuseFastChannel = config.enableSemanticAI
            && lastOCRResult != nil
            && fastChannelCropRect == targetCropRect
            && (!hasCompletedSemanticForCurrentCrop || lastSemanticSignature != semanticSignature)

        let request = RedactionRequest(
            documentID: document.id,
            image: document.frame.image,
            cropRect: targetCropRect,
            config: config,
            preset: effectivePreset,
            customDirective: normalizedDirective,
            skipFastChannel: canReuseFastChannel
        )

        toolbarPanel.setRedacting(true)
        toolbarPanel.showStatus(
            config.enableSemanticAI ? "AI 语义分析中…" : "快速检测中…",
            isProgress: true,
            tone: .neutral,
            autoDismissAfter: nil
        )

        var fastSuggestions: [RedactionSuggestion] = canReuseFastChannel ? cachedFastSuggestions : []
        var semanticSuggestions: [RedactionSuggestion] = []
        var latestDegradeReason: DegradeReason?
        var skippedLinesCount = 0

        redactionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !self.isDismissed, self.redactionGeneration == generation {
                    self.toolbarPanel.setRedacting(false)
                }
            }

            do {
                for try await event in self.redactionPipeline.run(request) {
                    guard !Task.isCancelled, !self.isDismissed, self.redactionGeneration == generation else { return }
                    guard self.document?.id == document.id, self.document?.cropRect == targetCropRect else {
                        return
                    }

                    switch event {
                    case let .ocrCompleted(ocr):
                        self.lastOCRResult = ocr

                    case let .suggestions(batch, stage):
                        switch stage {
                        case .fast:
                            fastSuggestions = Self.deduplicateSuggestions(batch)
                            self.cachedFastSuggestions = fastSuggestions
                        case .semantic:
                            semanticSuggestions.append(contentsOf: batch)
                        }
                        let merged = Self.deduplicateSuggestions(fastSuggestions + semanticSuggestions)
                        self.accumulatedSuggestions = merged
                        document.apply(.replaceSuggestions(merged))
                        self.canvasView?.needsDisplay = true
                        self.syncUndoRedoState()

                    case let .skippedLines(indices, _):
                        skippedLinesCount += indices.count

                    case let .degraded(reason):
                        latestDegradeReason = reason

                    case .finished:
                        if !canReuseFastChannel, self.lastOCRResult != nil {
                            self.cachedFastSuggestions = fastSuggestions
                            self.fastChannelCropRect = targetCropRect
                        }
                        if config.enableSemanticAI, latestDegradeReason == nil {
                            self.hasCompletedSemanticForCurrentCrop = true
                            self.lastSemanticSignature = semanticSignature
                        }

                        let merged = Self.deduplicateSuggestions(fastSuggestions + semanticSuggestions)
                        if canReuseFastChannel, semanticSuggestions.isEmpty {
                            self.accumulatedSuggestions = merged
                            document.apply(.replaceSuggestions(merged))
                            self.canvasView?.needsDisplay = true
                            self.syncUndoRedoState()
                        }

                        self.showRedactionCompletionStatus(
                            suggestions: merged,
                            fastSuggestions: fastSuggestions,
                            hasSemanticFindings: !semanticSuggestions.isEmpty,
                            degradeReason: latestDegradeReason,
                            skippedLinesCount: skippedLinesCount
                        )
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !self.isDismissed, self.redactionGeneration == generation else { return }
                BlinkLog.ui.error("overlay redaction failed: \(error.localizedDescription)")
                self.toolbarPanel.showStatus(
                    "打码分析失败：\(error.localizedDescription)",
                    isProgress: false,
                    tone: .warning,
                    autoDismissAfter: 3.2
                )
            }
        }
    }

    private func showRedactionCompletionStatus(
        suggestions: [RedactionSuggestion],
        fastSuggestions: [RedactionSuggestion],
        hasSemanticFindings: Bool,
        degradeReason: DegradeReason?,
        skippedLinesCount: Int
    ) {
        let total = suggestions.count
        let fastCount = fastSuggestions.count
        let summary = Self.formatCategorySummary(from: suggestions)
        let summarySuffix = summary.isEmpty ? "" : "（\(summary)）"

        if let degradeReason {
            if hasSemanticFindings, total > 0 {
                toolbarPanel.showStatus(
                    "AI 打码完成 · 共 \(total) 处\(summarySuffix)",
                    isProgress: false,
                    tone: .neutral,
                    autoDismissAfter: 2.8
                )
            } else if fastCount > 0 {
                if case .deviceNotEligible = degradeReason {
                    let fastSummary = Self.formatCategorySummary(from: fastSuggestions)
                    let fastDetail = fastSummary.isEmpty ? "快速通道" : "\(fastSummary) · 快速通道"
                    toolbarPanel.showStatus(
                        "已打码 \(fastCount) 处（\(fastDetail)）",
                        isProgress: false,
                        tone: .neutral,
                        autoDismissAfter: 2.8
                    )
                } else {
                    // AI 通道发生真实降级/报错时绝不静默吞错，明确提示用户原因并保留快速通道结果。
                    toolbarPanel.showStatus(
                        "\(degradeReason.shortMessage)（已保留 \(fastCount) 处快速打码）",
                        isProgress: false,
                        tone: .warning,
                        autoDismissAfter: 4.0
                    )
                }
            } else {
                let tone: FloatingToolbarPanel.StatusTone = (degradeReason == .deviceNotEligible) ? .neutral : .warning
                toolbarPanel.showStatus(
                    degradeReason.shortMessage,
                    isProgress: false,
                    tone: tone,
                    autoDismissAfter: 3.6
                )
            }
        } else if skippedLinesCount > 0 {
            if total > 0 {
                let message = summary.isEmpty
                    ? "已打码 \(total) 处 · \(skippedLinesCount) 行需人工检查"
                    : "已打码 \(total) 处（\(summary)）· \(skippedLinesCount) 行需人工检查"
                toolbarPanel.showStatus(
                    message,
                    isProgress: false,
                    tone: .neutral,
                    autoDismissAfter: 3.2
                )
            } else {
                toolbarPanel.showStatus(
                    "\(skippedLinesCount) 行被安全策略跳过，请人工检查",
                    isProgress: false,
                    tone: .warning,
                    autoDismissAfter: 3.2
                )
            }
        } else if total == 0 {
            toolbarPanel.showStatus("未发现敏感内容", isProgress: false, tone: .neutral, autoDismissAfter: 2.4)
        } else if hasSemanticFindings {
            toolbarPanel.showStatus(
                "AI 打码完成 · 共 \(total) 处\(summarySuffix)",
                isProgress: false,
                tone: .success,
                autoDismissAfter: 2.6
            )
        } else {
            toolbarPanel.showStatus(
                "已打码 \(total) 处\(summarySuffix)",
                isProgress: false,
                tone: .success,
                autoDismissAfter: 2.6
            )
        }
    }

    // MARK: - 导出与转场动作

    /// 直达 OCR 模式：锁定选区后静默执行 Vision OCR，识别成功后复制文本并立即关闭遮罩；未识别到文字则允许重新框选。
    private func performDirectOCR(forViewRect rawViewRect: CGRect, in panel: OverlayPanel) {
        let pixelRect = panel.overlayView.pixelRect(from: rawViewRect)
        guard pixelRect.rect.width >= 2, pixelRect.rect.height >= 2 else { return }

        axQueryTask?.cancel()
        ocrCopyTask?.cancel()
        isRunningDirectAction = true

        let alignedViewRect = panel.overlayView.viewRect(from: pixelRect)
        panel.overlayView.renderSelectionState(
            selectionViewRect: alignedViewRect,
            showsHandles: false,
            magnifierCursorPoint: nil
        )
        for other in orderedPanels where other !== panel {
            other.overlayView.renderInactiveDimState()
        }

        let screenFrame = panel.overlayView.frameData.geometry.appKitFrame.rect
        toolbarPanel.showStatus(
            "正在识别文字…",
            isProgress: true,
            tone: .neutral,
            autoDismissAfter: nil,
            in: screenFrame
        )

        let image = panel.overlayView.frameData.image
        let pipeline = redactionPipeline

        ocrCopyTask = Task { [weak self, weak panel] in
            guard let self else { return }
            do {
                let plainText: String
                if let defaultPipeline = pipeline as? DefaultRedactionPipeline {
                    plainText = try await defaultPipeline.recognizePlainText(in: image, cropRect: pixelRect)
                } else {
                    plainText = try await VisionOCRService().recognizePlainText(
                        in: image,
                        cropRect: pixelRect,
                        languages: ["zh-Hans", "zh-Hant", "en-US"]
                    )
                }
                guard !Task.isCancelled, !self.isDismissed else { return }

                self.isRunningDirectAction = false
                let trimmed = plainText.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    if let panel {
                        let mouseAppKit = NSEvent.mouseLocation
                        let windowPt = panel.convertPoint(fromScreen: mouseAppKit)
                        let localPt = panel.overlayView.convert(windowPt, from: nil)
                        self.handleMouseMoved(in: panel, viewPoint: localPt)
                    }
                    self.toolbarPanel.showStatus(
                        "未识别到文字，请重新框选（Esc 退出）",
                        isProgress: false,
                        tone: .neutral,
                        autoDismissAfter: 2.6,
                        in: screenFrame
                    )
                } else {
                    BlinkExportHelper.copyTextToPasteboard(plainText)
                    BlinkLog.ui.info("direct ocr copied plain text (\(trimmed.count) chars)")
                    self.dismiss()
                    self.onDirectOCRCompleted?(plainText, screenFrame)
                }
            } catch is CancellationError {
                self.isRunningDirectAction = false
                return
            } catch {
                guard !self.isDismissed else { return }
                self.isRunningDirectAction = false
                BlinkLog.ui.error("direct ocr failed: \(error.localizedDescription)")
                if let panel {
                    let mouseAppKit = NSEvent.mouseLocation
                    let windowPt = panel.convertPoint(fromScreen: mouseAppKit)
                    let localPt = panel.overlayView.convert(windowPt, from: nil)
                    self.handleMouseMoved(in: panel, viewPoint: localPt)
                }
                self.toolbarPanel.showStatus(
                    "文字识别失败，请重试",
                    isProgress: false,
                    tone: .warning,
                    autoDismissAfter: 3.0,
                    in: screenFrame
                )
            }
        }
    }

    /// 选区前直接贴图：免弹窗与工具栏闪烁，直接创建文档并打开置顶贴图窗口。
    private func performDirectPin(forViewRect rawViewRect: CGRect, in panel: OverlayPanel) {
        let pixelRect = panel.overlayView.pixelRect(from: rawViewRect)
        guard pixelRect.rect.width >= 2, pixelRect.rect.height >= 2 else { return }
        let doc = CaptureDocument(frame: panel.overlayView.frameData, cropRect: pixelRect)
        dismiss()
        onPinRequested?(doc)
    }

    /// 选区前直接快速保存：保存到默认目录并退出，结果交由外层弹出轻量确认 HUD。
    private func performDirectQuickSave(forViewRect rawViewRect: CGRect, in panel: OverlayPanel) {
        let pixelRect = panel.overlayView.pixelRect(from: rawViewRect)
        guard pixelRect.rect.width >= 2, pixelRect.rect.height >= 2 else { return }
        let doc = CaptureDocument(frame: panel.overlayView.frameData, cropRect: pixelRect)
        let screenFrame = panel.overlayView.frameData.geometry.appKitFrame.rect
        let outcome = BlinkExportHelper.quickSave(
            document: doc,
            exporter: exporter,
            settings: settingsStore.settings
        )
        switch outcome {
        case .saved, .fallbackToPasteboard:
            dismiss()
            onDirectQuickSaveCompleted?(doc, outcome, screenFrame)
        case let .failed(reason):
            toolbarPanel.showStatus(reason, isProgress: false, tone: .warning, autoDismissAfter: 3.2, in: screenFrame)
        case .cancelled:
            break
        }
    }

    /// 选区前直接进入辅助编辑工作台。
    private func performDirectOpenAssistant(forViewRect rawViewRect: CGRect, in panel: OverlayPanel) {
        let pixelRect = panel.overlayView.pixelRect(from: rawViewRect)
        guard pixelRect.rect.width >= 2, pixelRect.rect.height >= 2 else { return }
        let doc = CaptureDocument(frame: panel.overlayView.frameData, cropRect: pixelRect)
        let payload = AssistantHandoffPayload(document: doc)
        dismiss()
        onOpenAssistantRequested?(payload)
    }

    /// 选区前按下回车或 ⌘C 时，直接对当前自动吸附的窗口/AX 元素（或当前屏幕）执行截图复制并退出。
    private func performDirectSnapCopyAndFinish(in panel: OverlayPanel) {
        let targetPanel = activePanel() ?? panel
        axQueryTask?.cancel()
        let viewRect = resolvedSnapViewRect(in: targetPanel)
        let pixelRect = targetPanel.overlayView.pixelRect(from: viewRect)
        guard pixelRect.rect.width >= 2, pixelRect.rect.height >= 2 else { return }

        let snapDocument = CaptureDocument(frame: targetPanel.overlayView.frameData, cropRect: pixelRect)
        copyAndFinish(document: snapDocument)
    }

    private func performCopyAndFinish() {
        if copySelectedOCRIfAvailable() {
            return
        }
        guard let document else { return }
        canvasView?.commitPendingTextEdit()
        copyAndFinish(document: document)
    }

    private func copyAndFinish(document targetDocument: CaptureDocument) {
        do {
            try exporter.copyToPasteboard(document: targetDocument)
            dismiss()
            onCopyCompleted?(targetDocument)
        } catch {
            BlinkLog.ui.error("failed to copy screenshot to pasteboard: \(error.localizedDescription)")
            toolbarPanel.showStatus(
                "复制失败：\(error.localizedDescription)",
                isProgress: false,
                tone: .warning,
                autoDismissAfter: 3.0
            )
        }
    }

    private func performSave(quickSave: Bool) {
        guard let document else { return }
        canvasView?.commitPendingTextEdit()

        let outcome: BlinkSaveOutcome
        if quickSave {
            outcome = BlinkExportHelper.quickSave(
                document: document,
                exporter: exporter,
                settings: settingsStore.settings
            )
        } else {
            outcome = BlinkExportHelper.saveWithPanel(
                document: document,
                exporter: exporter,
                settings: settingsStore.settings,
                parentWindow: activePanel()
            )
        }

        switch outcome {
        case let .saved(url):
            let finishedDoc = document
            dismiss()
            onSaveCompleted?(finishedDoc, url)

        case .cancelled:
            activePanel()?.makeKeyAndOrderFront(nil)

        case let .fallbackToPasteboard(reason):
            toolbarPanel.showStatus(reason, isProgress: false, tone: .warning, autoDismissAfter: 3.5)

        case let .failed(reason):
            toolbarPanel.showStatus(reason, isProgress: false, tone: .warning, autoDismissAfter: 3.5)
        }
    }

    private func performPin() {
        guard let document else { return }
        canvasView?.commitPendingTextEdit()
        let handedOff = document
        dismiss()
        onPinRequested?(handedOff)
    }

    private func performOpenAssistant() {
        guard let document else { return }
        canvasView?.commitPendingTextEdit()
        let payload = AssistantHandoffPayload(
            document: document,
            ocrResult: lastOCRResult,
            suggestions: accumulatedSuggestions,
            selectedPresetID: selectedPresetID,
            customDirective: lastCustomDirective
        )
        dismiss()
        onOpenAssistantRequested?(payload)
    }

    // MARK: - 内部辅助

    private func activePanel() -> OverlayPanel? {
        guard let activeDisplayID else { return orderedPanels.first }
        return panelsByDisplayID[activeDisplayID]
    }

    private static func deduplicateSuggestions(_ items: [RedactionSuggestion]) -> [RedactionSuggestion] {
        // 后到的语义纠偏必须覆盖先到的快速通道项，不能用 first-wins 丢弃取消/类别修正。
        var indexByID: [SuggestionID: Int] = [:]
        var output: [RedactionSuggestion] = []
        output.reserveCapacity(items.count)
        for item in items {
            if let index = indexByID[item.id] {
                output[index] = item
            } else {
                indexByID[item.id] = output.count
                output.append(item)
            }
        }
        return output
    }

    /// 统计当前已启用的敏感类别，按命中频次降序去重（最多展示前 3 类，超出追加「等」）。
    private static func formatCategorySummary(from suggestions: [RedactionSuggestion]) -> String {
        var counts: [SensitiveCategory: Int] = [:]
        var firstSeenOrder: [SensitiveCategory: Int] = [:]

        for (index, suggestion) in suggestions.enumerated() where suggestion.isEnabled {
            counts[suggestion.category, default: 0] += 1
            if firstSeenOrder[suggestion.category] == nil {
                firstSeenOrder[suggestion.category] = index
            }
        }

        guard !counts.isEmpty else { return "" }

        let sortedCategories = counts.keys.sorted { lhs, rhs in
            let lhsCount = counts[lhs, default: 0]
            let rhsCount = counts[rhs, default: 0]
            if lhsCount != rhsCount {
                return lhsCount > rhsCount
            }
            return firstSeenOrder[lhs, default: 0] < firstSeenOrder[rhs, default: 0]
        }

        let topNames = sortedCategories.prefix(3).map(\.localizedDisplayName)
        let joined = topNames.joined(separator: "、")
        return sortedCategories.count > 3 ? "\(joined)等" : joined
    }
}
