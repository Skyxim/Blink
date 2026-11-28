import AppKit
import BlinkCanvas
import BlinkCore
import BlinkRedaction
import QuartzCore

/// 辅助精细编辑窗口（纯 AppKit 窗口壳 + `.unified` `NSToolbar` + `NSSplitViewController` + 悬浮玻璃缩放胶囊；零 SwiftUI 导入）。
@MainActor
public final class AssistantWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private enum ToolbarID {
        static let tools = NSToolbarItem.Identifier("blink.assistant.tools")
        static let style = NSToolbarItem.Identifier("blink.assistant.style")
        static let history = NSToolbarItem.Identifier("blink.assistant.history")
        static let redact = NSToolbarItem.Identifier("blink.assistant.redact")
        static let pin = NSToolbarItem.Identifier("blink.assistant.pin")
        static let save = NSToolbarItem.Identifier("blink.assistant.save")
        static let copy = NSToolbarItem.Identifier("blink.assistant.copy")
        static let inspector = NSToolbarItem.Identifier("blink.assistant.inspector")
    }

    /// 8 格紧凑工具栏项定义（合并三合一打码笔为第 6 格）。
    private enum ToolSlot: Int, CaseIterable {
        case select = 0
        case rect = 1
        case ellipse = 2
        case arrow = 3
        case pen = 4
        case redaction = 5
        case text = 6
        case counter = 7

        var tooltip: String {
            switch self {
            case .select: "选择与移动标注"
            case .rect: "矩形标注"
            case .ellipse: "椭圆标注"
            case .arrow: "箭头标注"
            case .pen: "自由画笔"
            case .redaction: "手动打码笔"
            case .text: "文字标注"
            case .counter: "递增序号标注"
            }
        }

        func symbolName(activeRedactionTool: CanvasTool) -> String {
            switch self {
            case .select: "cursorarrow"
            case .rect: "rectangle"
            case .ellipse: "circle"
            case .arrow: "arrow.up.right"
            case .pen: "scribble.variable"
            case .redaction:
                switch activeRedactionTool {
                case .blur: "drop.halffull"
                case .solidRedact: "rectangle.fill"
                default: "checkerboard.rectangle"
                }
            case .text: "textformat"
            case .counter: "1.circle"
            }
        }
    }

    public let captureDocument: CaptureDocument
    public let session: RedactionSessionModel

    private let renderer: DocumentRenderer
    private let exporter: DocumentExporter
    private let settingsStore: UserDefaultsSettingsStore
    private let presetStore: PromptPresetStore
    private let canvasView: CanvasView
    private let scrollView: NSScrollView
    private let splitVC = NSSplitViewController()
    private var canvasContainerVC: AssistantCanvasContainerViewController?

    // 工具栏控件引用
    private var toolSegmentedControl: NSSegmentedControl?
    private var styleContainerStack: NSStackView?
    private var colorDotButton: ColorDotToolbarButton?
    private var strokeSegmentedControl: NSSegmentedControl?
    private var redactionStyleSegmentedControl: NSSegmentedControl?
    private var historySegmentedControl: NSSegmentedControl?
    private var copyButton: NSButton?
    private var colorPopover: NSPopover?

    /// 当前三合一打码笔记住的打码工具类型。
    private var activeRedactionTool: CanvasTool = .mosaic
    private var copyFeedbackWorkItem: DispatchWorkItem?
    nonisolated(unsafe) private var undoObservers: [any NSObjectProtocol] = []

    /// 缩放档位与当前相对适配倍率（`1.0` 表示适配窗口，也支持切换到真实 `100%` 像素）。
    private static let zoomSteps: [CGFloat] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0, 4.0]
    private var currentZoomFactor: CGFloat = 1.0
    private var isActualPixelZoomMode: Bool = false

    public var onPinRequested: ((CaptureDocument) -> Void)?
    public var onClose: ((AssistantWindowController) -> Void)?

    public init(
        document: CaptureDocument,
        pipeline: any RedactionPipeline,
        renderer: DocumentRenderer,
        exporter: DocumentExporter,
        settingsStore: UserDefaultsSettingsStore,
        presetStore: PromptPresetStore,
        semanticRouter: SemanticEngineRouter? = nil,
        initialOCR: OCRResult? = nil,
        initialSuggestions: [RedactionSuggestion] = [],
        initialPresetID: UUID? = nil,
        initialDirective: String? = nil
    ) {
        self.captureDocument = document
        self.renderer = renderer
        self.exporter = exporter
        self.settingsStore = settingsStore
        self.presetStore = presetStore
        self.activeRedactionTool = Self.canvasTool(for: settingsStore.settings.defaultRedactionStyle)

        self.session = RedactionSessionModel(
            document: document,
            pipeline: pipeline,
            settingsStore: settingsStore,
            presetStore: presetStore,
            semanticRouter: semanticRouter,
            initialOCR: initialOCR,
            initialSuggestions: initialSuggestions,
            initialPresetID: initialPresetID,
            initialDirective: initialDirective
        )

        self.canvasView = CanvasView(document: document, renderer: renderer)
        self.canvasView.displayCropOnly = true
        self.canvasView.showsRedactionOverlays = true
        self.canvasView.activeTool = .select
        self.canvasView.zoomScale = 1.0

        self.scrollView = NSScrollView()

        let window = AssistantWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Blink 辅助编辑"
        window.minSize = NSSize(width: 900, height: 560)
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.center()

        super.init(window: window)
        window.delegate = self

        window.onZoomShortcut = { [weak self] action in
            self?.handleZoomShortcut(action)
        }

        canvasView.onDocumentEdited = { [weak self] in
            self?.syncHistoryAndSubtitle()
        }

        setupSplitContent(on: window)
        setupToolbar(on: window)
        observeUndoManager()
        syncHistoryAndSubtitle()

        if let defaultPipeline = pipeline as? DefaultRedactionPipeline {
            Task { await defaultPipeline.prewarmSemanticEngine() }
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        for observer in undoObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func present() {
        NSApp.activate()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        session.refreshActiveEngineStatus()
        updateCanvasFrameForScrollView()
    }

    // MARK: - NSWindowDelegate

    public func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        captureDocument.undoManager
    }

    public func windowDidResize(_ notification: Notification) {
        updateCanvasFrameForScrollView()
    }

    public func windowWillClose(_ notification: Notification) {
        copyFeedbackWorkItem?.cancel()
        colorPopover?.close()
        session.cancel()
        captureDocument.highlightedSuggestionID = nil
        onClose?(self)
    }

    // MARK: - 分栏与画布工作台布局

    private func setupSplitContent(on window: NSWindow) {
        // 左侧画布工作台（中性底色 + 纸张投影 + 底部 30pt 原生玻璃缩放胶囊）
        let canvasVC = AssistantCanvasContainerViewController(
            scrollView: scrollView,
            canvasView: canvasView,
            onLayout: { [weak self] in
                self?.updateCanvasFrameForScrollView()
            },
            onMagnify: { [weak self] magnification in
                self?.applyMagnificationDelta(magnification)
            },
            onZoomIn: { [weak self] in
                self?.stepZoom(zoomIn: true)
            },
            onZoomOut: { [weak self] in
                self?.stepZoom(zoomIn: false)
            },
            onZoomFit: { [weak self] in
                self?.resetZoomToFit()
            },
            onZoomToActualScale: { [weak self] scale in
                self?.setActualPixelZoom(scale)
            }
        )
        canvasContainerVC = canvasVC

        let leftItem = NSSplitViewItem(viewController: canvasVC)
        leftItem.minimumThickness = 540
        leftItem.holdingPriority = .defaultLow

        // 右侧 macOS 26/27 原生通透检查器侧栏
        let sidebarVC = makeAssistantSidebarViewController(session: session) { [weak self] suggestion in
            self?.focusOnSuggestion(suggestion)
        }
        let rightItem = NSSplitViewItem(inspectorWithViewController: sidebarVC)
        rightItem.minimumThickness = 320
        rightItem.maximumThickness = 420
        rightItem.canCollapse = true

        splitVC.addSplitViewItem(leftItem)
        splitVC.addSplitViewItem(rightItem)
        window.contentViewController = splitVC
    }

    private func updateCanvasFrameForScrollView() {
        guard let canvasContainerVC else { return }
        let visibleSize = scrollView.contentView.bounds.size
        guard visibleSize.width > 0, visibleSize.height > 0 else { return }

        let sourceSize = canvasView.displayedPixelRect.size
        guard sourceSize.width > 0, sourceSize.height > 0 else { return }

        let backingScale = max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        let actualLogicalSize = CGSize(
            width: sourceSize.width / backingScale,
            height: sourceSize.height / backingScale
        )

        let padding: CGFloat = 32
        let availableWidth = max(120, visibleSize.width - padding * 2)
        let availableHeight = max(120, visibleSize.height - padding * 2 - 44) // 避让底部悬浮缩放胶囊
        let fitScale = min(availableWidth / actualLogicalSize.width, availableHeight / actualLogicalSize.height)

        let effectiveLogicalScale: CGFloat
        if isActualPixelZoomMode {
            effectiveLogicalScale = currentZoomFactor
        } else {
            effectiveLogicalScale = fitScale * currentZoomFactor
        }

        let targetCanvasSize = CGSize(
            width: max(24, (actualLogicalSize.width * effectiveLogicalScale).rounded()),
            height: max(24, (actualLogicalSize.height * effectiveLogicalScale).rounded())
        )

        canvasContainerVC.updateWorkbenchLayout(
            visibleViewportSize: visibleSize,
            canvasDisplaySize: targetCanvasSize,
            effectivePercent: Int((effectiveLogicalScale * 100).rounded())
        )
    }

    private func focusOnSuggestion(_ suggestion: RedactionSuggestion) {
        captureDocument.highlightedSuggestionID = suggestion.id
        canvasView.needsDisplay = true
        if let firstRegion = suggestion.regions.first,
           let docView = scrollView.documentView
        {
            let rectInCanvas = canvasView.viewRect(from: firstRegion).insetBy(dx: -40, dy: -40)
            let rectInDoc = canvasView.convert(rectInCanvas, to: docView)
            docView.scrollToVisible(rectInDoc)
        }
    }

    // MARK: - 缩放控制（按钮 / 菜单 / 快捷键 / 双指捏合）

    private func currentEffectiveScale() -> CGFloat {
        let visibleSize = scrollView.contentView.bounds.size
        let sourceSize = canvasView.displayedPixelRect.size
        guard visibleSize.width > 0, visibleSize.height > 0, sourceSize.width > 0, sourceSize.height > 0 else {
            return 1.0
        }
        let backingScale = max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        let actualLogicalSize = CGSize(width: sourceSize.width / backingScale, height: sourceSize.height / backingScale)
        if isActualPixelZoomMode {
            return currentZoomFactor
        }
        let availableWidth = max(120, visibleSize.width - 64)
        let availableHeight = max(120, visibleSize.height - 108)
        let fitScale = min(availableWidth / actualLogicalSize.width, availableHeight / actualLogicalSize.height)
        return fitScale * currentZoomFactor
    }

    private func stepZoom(zoomIn: Bool) {
        let current = currentEffectiveScale()
        let next: CGFloat
        if zoomIn {
            next = Self.zoomSteps.first(where: { $0 > current + 0.02 }) ?? Self.zoomSteps.last ?? 4.0
        } else {
            next = Self.zoomSteps.last(where: { $0 < current - 0.02 }) ?? Self.zoomSteps.first ?? 0.25
        }
        setActualPixelZoom(next)
    }

    private func setActualPixelZoom(_ scale: CGFloat) {
        isActualPixelZoomMode = true
        currentZoomFactor = min(max(scale, 0.25), 4.0)
        updateCanvasFrameForScrollView()
    }

    private func resetZoomToFit() {
        isActualPixelZoomMode = false
        currentZoomFactor = 1.0
        updateCanvasFrameForScrollView()
    }

    private func applyMagnificationDelta(_ delta: CGFloat) {
        let current = currentEffectiveScale()
        let next = min(max(current * (1.0 + delta), 0.25), 4.0)
        isActualPixelZoomMode = true
        currentZoomFactor = next
        updateCanvasFrameForScrollView()
    }

    private func handleZoomShortcut(_ action: AssistantWindow.ZoomShortcut) {
        switch action {
        case .zoomIn: stepZoom(zoomIn: true)
        case .zoomOut: stepZoom(zoomIn: false)
        case .fitWindow: resetZoomToFit()
        case .actualPixels: setActualPixelZoom(1.0)
        }
    }

    // MARK: - NSToolbar 搭建（8 格工具 + 颜色圆点弹出 + 可视化粗细/样式 + 历史 + AI 菜单 + 主强调复制 + 检查器开关）

    private func setupToolbar(on window: NSWindow) {
        let toolbar = NSToolbar(identifier: "dev.blink.assistant.toolbar.v2")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            ToolbarID.tools,
            ToolbarID.style,
            ToolbarID.history,
            .flexibleSpace,
            ToolbarID.redact,
            ToolbarID.pin,
            ToolbarID.save,
            ToolbarID.copy,
            ToolbarID.inspector,
        ]
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case ToolbarID.tools:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "工具"
            let images = ToolSlot.allCases.compactMap { slot in
                NSImage(
                    systemSymbolName: slot.symbolName(activeRedactionTool: activeRedactionTool),
                    accessibilityDescription: slot.tooltip
                )
            }
            let segmented = NSSegmentedControl(
                images: images,
                trackingMode: .selectOne,
                target: self,
                action: #selector(handleToolSegmentChanged(_:))
            )
            for slot in ToolSlot.allCases {
                segmented.setToolTip(slot.tooltip, forSegment: slot.rawValue)
                segmented.setWidth(32, forSegment: slot.rawValue)
            }
            segmented.selectedSegment = ToolSlot.select.rawValue
            toolSegmentedControl = segmented
            item.view = segmented
            return item

        case ToolbarID.style:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "样式"

            let stack = NSStackView()
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = 6

            let dotBtn = ColorDotToolbarButton(color: canvasView.currentStyle.strokeColor) { [weak self] sender in
                self?.presentColorPopover(relativeTo: sender)
            }
            colorDotButton = dotBtn

            let dotImages: [NSImage] = [3, 5, 8, 11].map { Self.makeStrokeDotTemplateImage(diameter: $0) }
            let strokeSeg = NSSegmentedControl(
                images: dotImages,
                trackingMode: .selectOne,
                target: self,
                action: #selector(handleStrokeSizeChanged(_:))
            )
            let sizeTips = ["细 / 小", "标准 / 中", "粗 / 大", "特粗 / 特大"]
            for (idx, tip) in sizeTips.enumerated() {
                strokeSeg.setToolTip(tip, forSegment: idx)
                strokeSeg.setWidth(24, forSegment: idx)
            }
            strokeSeg.selectedSegment = 1
            strokeSegmentedControl = strokeSeg

            let redactSeg = NSSegmentedControl(
                labels: ["马赛克", "模糊", "纯色"],
                trackingMode: .selectOne,
                target: self,
                action: #selector(handleRedactionStyleChanged(_:))
            )
            redactSeg.segmentDistribution = .fillEqually
            redactSeg.selectedSegment = Self.redactionSegmentIndex(for: activeRedactionTool)
            redactSeg.isHidden = true
            redactionStyleSegmentedControl = redactSeg

            stack.addArrangedSubview(dotBtn)
            stack.addArrangedSubview(strokeSeg)
            stack.addArrangedSubview(redactSeg)
            styleContainerStack = stack
            item.view = stack
            syncStyleControlsForCurrentTool()
            return item

        case ToolbarID.history:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "历史"
            let images = [
                NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: "撤销"),
                NSImage(systemSymbolName: "arrow.uturn.forward", accessibilityDescription: "重做"),
            ].compactMap { $0 }
            let seg = NSSegmentedControl(
                images: images,
                trackingMode: .momentary,
                target: self,
                action: #selector(handleHistorySegmentClicked(_:))
            )
            seg.setToolTip("撤销 (⌘Z)", forSegment: 0)
            seg.setToolTip("重做 (⇧⌘Z)", forSegment: 1)
            seg.setWidth(30, forSegment: 0)
            seg.setWidth(30, forSegment: 1)
            historySegmentedControl = seg
            item.view = seg
            syncHistoryAndSubtitle()
            return item

        case ToolbarID.redact:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "AI 打码"
            item.paletteLabel = "AI 打码"
            item.toolTip = "一键执行 AI 隐私打码（下拉可快速切换预设）"
            item.image = NSImage(systemSymbolName: "wand.and.sparkles", accessibilityDescription: "AI 打码")
            item.title = "AI 打码"
            item.showsIndicator = true
            item.target = self
            item.action = #selector(handleRunRedaction)
            item.menu = buildAIRedactMenu()
            return item

        case ToolbarID.pin:
            return makeActionToolbarItem(
                id: itemIdentifier,
                label: "贴图",
                symbol: "pin",
                action: #selector(handlePin)
            )

        case ToolbarID.save:
            return makeActionToolbarItem(
                id: itemIdentifier,
                label: "保存",
                symbol: "square.and.arrow.down",
                action: #selector(handleSave)
            )

        case ToolbarID.copy:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "复制"
            item.paletteLabel = "复制"
            let btn = NSButton(
                title: "复制",
                image: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "复制") ?? NSImage(),
                target: self,
                action: #selector(handleCopy)
            )
            btn.bezelStyle = .toolbar
            btn.bezelColor = .controlAccentColor
            btn.imagePosition = .imageLeading
            btn.toolTip = "复制合成图像到剪贴板 (⌘C)"
            copyButton = btn
            item.view = btn
            return item

        case ToolbarID.inspector:
            return makeActionToolbarItem(
                id: itemIdentifier,
                label: "检查器",
                symbol: "sidebar.right",
                action: #selector(handleToggleInspector)
            )

        default:
            return nil
        }
    }

    private func makeActionToolbarItem(
        id: NSToolbarItem.Identifier,
        label: String,
        symbol: String,
        action: Selector
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = label
        item.paletteLabel = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self
        item.action = action
        return item
    }

    private func buildAIRedactMenu() -> NSMenu {
        let menu = NSMenu()
        let header = NSMenuItem(title: "切换预设并运行 AI 打码", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        for preset in presetStore.presets {
            let item = NSMenuItem(
                title: preset.name,
                action: #selector(handleSelectPresetAndRedact(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = preset.id
            item.state = (preset.id == session.selectedPresetID) ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    // MARK: - 工具栏与状态同步

    private func syncStyleControlsForCurrentTool() {
        let tool = canvasView.activeTool
        let isSelect = (tool == .select)
        let isRedaction = tool.isRedactionTool

        colorDotButton?.isHidden = isRedaction
        strokeSegmentedControl?.isHidden = isRedaction
        redactionStyleSegmentedControl?.isHidden = !isRedaction

        colorDotButton?.isEnabled = !isSelect
        strokeSegmentedControl?.isEnabled = !isSelect
        colorDotButton?.alphaValue = isSelect ? 0.42 : 1.0
        strokeSegmentedControl?.alphaValue = isSelect ? 0.42 : 1.0

        if isRedaction {
            redactionStyleSegmentedControl?.selectedSegment = Self.redactionSegmentIndex(for: activeRedactionTool)
        }
    }

    private func syncHistoryAndSubtitle() {
        let canUndo = captureDocument.undoManager.canUndo
        let canRedo = captureDocument.undoManager.canRedo
        historySegmentedControl?.setEnabled(canUndo, forSegment: 0)
        historySegmentedControl?.setEnabled(canRedo, forSegment: 1)

        let cropSize = captureDocument.cropRect.rect.size
        window?.subtitle = "\(Int(cropSize.width.rounded())) × \(Int(cropSize.height.rounded())) px"
    }

    private func observeUndoManager() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            .NSUndoManagerDidUndoChange,
            .NSUndoManagerDidRedoChange,
            .NSUndoManagerDidCloseUndoGroup,
        ]
        for name in names {
            let token = center.addObserver(
                forName: name,
                object: captureDocument.undoManager,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncHistoryAndSubtitle()
                    self?.updateCanvasFrameForScrollView()
                }
            }
            undoObservers.append(token)
        }
    }

    private func presentColorPopover(relativeTo anchor: NSView) {
        colorPopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        let controller = AssistantColorPalettePopoverController(
            selectedColor: canvasView.currentStyle.strokeColor
        ) { [weak self, weak popover] chosenColor in
            popover?.close()
            guard let self else { return }
            self.canvasView.currentStyle.strokeColor = chosenColor
            self.colorDotButton?.swatchColor = chosenColor
        }
        popover.contentViewController = controller
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        colorPopover = popover
    }

    // MARK: - 工具栏事件

    @objc private func handleToolSegmentChanged(_ sender: NSSegmentedControl) {
        guard let slot = ToolSlot(rawValue: sender.selectedSegment) else { return }
        switch slot {
        case .select: canvasView.activeTool = .select
        case .rect: canvasView.activeTool = .rect
        case .ellipse: canvasView.activeTool = .ellipse
        case .arrow: canvasView.activeTool = .arrow
        case .pen: canvasView.activeTool = .pen
        case .redaction: canvasView.activeTool = activeRedactionTool
        case .text: canvasView.activeTool = .text
        case .counter: canvasView.activeTool = .counter
        }
        syncStyleControlsForCurrentTool()
    }

    @objc private func handleStrokeSizeChanged(_ sender: NSSegmentedControl) {
        let lineWidths: [CGFloat] = [2, 4, 7, 11]
        let fontSizes: [CGFloat] = [16, 24, 34, 46]
        let idx = sender.selectedSegment
        guard lineWidths.indices.contains(idx) else { return }
        canvasView.currentStyle.lineWidth = lineWidths[idx]
        canvasView.currentStyle.fontSize = fontSizes[idx]
    }

    @objc private func handleRedactionStyleChanged(_ sender: NSSegmentedControl) {
        let tools: [CanvasTool] = [.mosaic, .blur, .solidRedact]
        let idx = sender.selectedSegment
        guard tools.indices.contains(idx) else { return }
        activeRedactionTool = tools[idx]
        canvasView.activeTool = activeRedactionTool
        if let image = NSImage(
            systemSymbolName: ToolSlot.redaction.symbolName(activeRedactionTool: activeRedactionTool),
            accessibilityDescription: ToolSlot.redaction.tooltip
        ) {
            toolSegmentedControl?.setImage(image, forSegment: ToolSlot.redaction.rawValue)
        }
    }

    @objc private func handleHistorySegmentClicked(_ sender: NSSegmentedControl) {
        if sender.selectedSegment == 0 {
            captureDocument.undoManager.undo()
        } else {
            captureDocument.undoManager.redo()
        }
        canvasView.needsDisplay = true
        syncHistoryAndSubtitle()
    }

    @objc private func handleRunRedaction() {
        session.runRedaction(skipFastChannel: false)
    }

    @objc private func handleSelectPresetAndRedact(_ sender: NSMenuItem) {
        guard let presetID = sender.representedObject as? UUID else { return }
        session.selectedPresetID = presetID
        if let redactItem = window?.toolbar?.items.first(where: { $0.itemIdentifier == ToolbarID.redact }) as? NSMenuToolbarItem {
            redactItem.menu = buildAIRedactMenu()
        }
        session.runRedaction(skipFastChannel: false)
    }

    @objc private func handlePin() {
        canvasView.commitPendingTextEdit()
        onPinRequested?(captureDocument)
    }

    @objc private func handleSave() {
        canvasView.commitPendingTextEdit()
        let outcome = BlinkExportHelper.saveWithPanel(
            document: captureDocument,
            exporter: exporter,
            settings: settingsStore.settings,
            parentWindow: window
        )
        if case let .fallbackToPasteboard(reason) = outcome {
            presentAlert(title: "保存回退提示", message: reason)
        } else if case let .failed(reason) = outcome {
            presentAlert(title: "保存失败", message: reason)
        }
    }

    @objc private func handleCopy() {
        canvasView.commitPendingTextEdit()
        do {
            try exporter.copyToPasteboard(document: captureDocument)
            BlinkLog.ui.info("copied document from assistant window")
            showCopySuccessFeedback()
        } catch {
            BlinkLog.ui.error("assistant copy failed: \(error.localizedDescription)")
            presentAlert(title: "复制失败", message: error.localizedDescription)
        }
    }

    @objc private func handleToggleInspector() {
        splitVC.toggleSidebar(nil)
    }

    private func showCopySuccessFeedback() {
        copyFeedbackWorkItem?.cancel()
        copyButton?.title = "已复制"
        copyButton?.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "已复制")
        let work = DispatchWorkItem { [weak self] in
            self?.copyButton?.title = "复制"
            self?.copyButton?.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "复制")
        }
        copyFeedbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func presentAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    // MARK: - 辅助工具

    private static func canvasTool(for style: RedactionStyle) -> CanvasTool {
        switch style {
        case .pixelate: .mosaic
        case .gaussianBlur: .blur
        case .solidBlock: .solidRedact
        }
    }

    private static func redactionSegmentIndex(for tool: CanvasTool) -> Int {
        switch tool {
        case .mosaic: 0
        case .blur: 1
        case .solidRedact: 2
        default: 0
        }
    }

    private static func makeStrokeDotTemplateImage(diameter: CGFloat) -> NSImage {
        let size = NSSize(width: 14, height: 14)
        let image = NSImage(size: size, flipped: false) { rect in
            let dotRect = NSRect(
                x: (rect.width - diameter) * 0.5,
                y: (rect.height - diameter) * 0.5,
                width: diameter,
                height: diameter
            )
            NSColor.labelColor.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        image.isTemplate = true
        return image
    }
}

// MARK: - 支持 ⌘+/⌘-/⌘0/⌘1 快捷键的辅助窗口子类

@MainActor
private final class AssistantWindow: NSWindow {
    enum ZoomShortcut {
        case zoomIn
        case zoomOut
        case fitWindow
        case actualPixels
    }

    var onZoomShortcut: ((ZoomShortcut) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if firstResponder is NSTextView {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command || flags == [.command, .shift] {
            switch event.charactersIgnoringModifiers {
            case "+", "=":
                onZoomShortcut?(.zoomIn)
                return true
            case "-":
                onZoomShortcut?(.zoomOut)
                return true
            case "0":
                onZoomShortcut?(.fitWindow)
                return true
            case "1":
                onZoomShortcut?(.actualPixels)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - 工具栏颜色圆点按钮与 8 色 Popover

@MainActor
private final class ColorDotToolbarButton: NSButton {
    private let onClick: (NSView) -> Void

    var swatchColor: RGBAColor {
        didSet { needsDisplay = true }
    }

    init(color: RGBAColor, onClick: @escaping (NSView) -> Void) {
        self.swatchColor = color
        self.onClick = onClick
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        isBordered = false
        title = ""
        toolTip = "标注颜色"
        target = self
        action = #selector(handleClick)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 28),
            heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let circle = CGRect(x: bounds.midX - 8, y: bounds.midY - 8, width: 16, height: 16)
        ctx.setFillColor(swatchColor.cgColor)
        ctx.fillEllipse(in: circle)

        let borderColor: NSColor = swatchColor.relativeLuminance > 0.85
            ? NSColor.black.withAlphaComponent(0.28)
            : NSColor.white.withAlphaComponent(0.45)
        ctx.setStrokeColor(borderColor.cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokeEllipse(in: circle.insetBy(dx: 0.5, dy: 0.5))
    }

    @objc private func handleClick() {
        onClick(self)
    }
}

@MainActor
private final class AssistantColorPalettePopoverController: NSViewController {
    private let selectedColor: RGBAColor
    private let onSelect: (RGBAColor) -> Void

    init(selectedColor: RGBAColor, onSelect: @escaping (RGBAColor) -> Void) {
        self.selectedColor = selectedColor
        self.onSelect = onSelect
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 204, height: 42))
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false

        for color in RGBAColor.presets {
            let dot = PopoverSwatchButton(color: color, isSelected: color == selectedColor) { [weak self] in
                self?.onSelect(color)
            }
            stack.addArrangedSubview(dot)
        }

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 204),
            container.heightAnchor.constraint(equalToConstant: 42),
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        view = container
    }
}

@MainActor
private final class PopoverSwatchButton: NSButton {
    private let swatchColor: RGBAColor
    private let isSelectedSwatch: Bool
    private let onClick: () -> Void

    init(color: RGBAColor, isSelected: Bool, onClick: @escaping () -> Void) {
        self.swatchColor = color
        self.isSelectedSwatch = isSelected
        self.onClick = onClick
        super.init(frame: .zero)
        isBordered = false
        title = ""
        target = self
        action = #selector(handleClick)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 20),
            heightAnchor.constraint(equalToConstant: 20),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        if isSelectedSwatch {
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: CGRect(x: center.x - 8.5, y: center.y - 8.5, width: 17, height: 17))
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: CGRect(x: center.x - 7.0, y: center.y - 7.0, width: 14, height: 14))
            ctx.setFillColor(swatchColor.cgColor)
            ctx.fillEllipse(in: CGRect(x: center.x - 6.0, y: center.y - 6.0, width: 12, height: 12))
        } else {
            let rect = CGRect(x: center.x - 7, y: center.y - 7, width: 14, height: 14)
            ctx.setFillColor(swatchColor.cgColor)
            ctx.fillEllipse(in: rect)
            let stroke = swatchColor.relativeLuminance > 0.85
                ? NSColor.black.withAlphaComponent(0.25)
                : NSColor.white.withAlphaComponent(0.35)
            ctx.setStrokeColor(stroke.cgColor)
            ctx.setLineWidth(0.8)
            ctx.strokeEllipse(in: rect.insetBy(dx: 0.4, dy: 0.4))
        }
    }

    @objc private func handleClick() {
        onClick()
    }
}

// MARK: - 左侧中性工作台 + 原图纸张投影 + 底部 30pt 悬浮玻璃缩放胶囊

@MainActor
private final class AssistantCanvasContainerViewController: NSViewController {
    private let scrollView: NSScrollView
    private let canvasView: CanvasView
    private let documentView = AssistantWorkbenchDocumentView()
    private let zoomBarView: CanvasZoomBarView

    private let onLayout: () -> Void

    init(
        scrollView: NSScrollView,
        canvasView: CanvasView,
        onLayout: @escaping () -> Void,
        onMagnify: @escaping (CGFloat) -> Void,
        onZoomIn: @escaping () -> Void,
        onZoomOut: @escaping () -> Void,
        onZoomFit: @escaping () -> Void,
        onZoomToActualScale: @escaping (CGFloat) -> Void
    ) {
        self.scrollView = scrollView
        self.canvasView = canvasView
        self.onLayout = onLayout
        self.zoomBarView = CanvasZoomBarView(
            onZoomOut: onZoomOut,
            onZoomIn: onZoomIn,
            onZoomFit: onZoomFit,
            onSelectActualScale: onZoomToActualScale
        )
        super.init(nibName: nil, bundle: nil)
        documentView.onMagnify = onMagnify
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = WorkbenchBackdropView()

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = BlinkColor.workbenchBg
        scrollView.allowsMagnification = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        documentView.mountCanvas(canvasView)
        scrollView.documentView = documentView

        zoomBarView.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(scrollView)
        root.addSubview(zoomBarView)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            zoomBarView.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            zoomBarView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])

        view = root
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        onLayout()
    }

    func updateWorkbenchLayout(
        visibleViewportSize: CGSize,
        canvasDisplaySize: CGSize,
        effectivePercent: Int
    ) {
        scrollView.backgroundColor = BlinkColor.workbenchBg
        documentView.layoutCanvas(
            viewportSize: visibleViewportSize,
            canvasDisplaySize: canvasDisplaySize
        )
        zoomBarView.updatePercent(effectivePercent)
    }
}

@MainActor
private final class WorkbenchBackdropView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        updateColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    private func updateColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = BlinkColor.workbenchBg.cgColor
        }
    }
}

/// 辅助工作台文档视图：铺设中性工作台底色（`BlinkColor.workbenchBg`），以柔和纸张投影（`L2 · Canvas`）与 `0.5pt` 细边框托起居中截图画布，并响应双指捏合缩放。
@MainActor
private final class AssistantWorkbenchDocumentView: NSView {
    private let shadowHostView = NSView()
    private let borderHostView = NSView()
    private weak var mountedCanvas: CanvasView?

    var onMagnify: ((CGFloat) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        shadowHostView.wantsLayer = true
        shadowHostView.layer?.masksToBounds = false

        borderHostView.wantsLayer = true
        borderHostView.layer?.masksToBounds = true
        borderHostView.layer?.borderWidth = 0.5

        shadowHostView.addSubview(borderHostView)
        addSubview(shadowHostView)
        applyAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    func mountCanvas(_ canvas: CanvasView) {
        mountedCanvas?.removeFromSuperview()
        mountedCanvas = canvas
        canvas.autoresizingMask = [.width, .height]
        borderHostView.addSubview(canvas)
    }

    func layoutCanvas(viewportSize: CGSize, canvasDisplaySize: CGSize) {
        let paddingH: CGFloat = 32
        let paddingTop: CGFloat = 32
        let paddingBottom: CGFloat = 68

        let docWidth = max(viewportSize.width, canvasDisplaySize.width + paddingH * 2)
        let docHeight = max(viewportSize.height, canvasDisplaySize.height + paddingTop + paddingBottom)
        frame = NSRect(x: 0, y: 0, width: ceil(docWidth), height: ceil(docHeight))

        let originX = floor((docWidth - canvasDisplaySize.width) * 0.5)
        let originY = floor(max(paddingTop, (docHeight - paddingBottom - canvasDisplaySize.height) * 0.5))
        let canvasFrame = NSRect(origin: CGPoint(x: originX, y: originY), size: canvasDisplaySize)

        shadowHostView.frame = canvasFrame
        borderHostView.frame = shadowHostView.bounds
        mountedCanvas?.frame = borderHostView.bounds
        mountedCanvas?.needsDisplay = true

        applyAppearanceColors()
    }

    override func magnify(with event: NSEvent) {
        onMagnify?(event.magnification)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    private func applyAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = BlinkColor.workbenchBg.cgColor
            borderHostView.layer?.borderColor = BlinkColor.canvasBorder.cgColor
            BlinkShadow.canvas.apply(
                to: shadowHostView.layer,
                appearance: effectiveAppearance,
                isFlipped: shadowHostView.isFlipped
            )
            if shadowHostView.bounds.width > 0, shadowHostView.bounds.height > 0 {
                shadowHostView.layer?.shadowPath = CGPath(rect: shadowHostView.bounds, transform: nil)
            }
        }
    }
}

/// 底部 30pt 原生 Liquid Glass 悬浮缩放胶囊（`[−] 100% ▾ [+] │ [⤢]`）。
@MainActor
private final class CanvasZoomBarView: NSView {
    private let pill = GlassPillContainer(
        cornerRadius: BlinkRadius.pill(forHeight: 30),
        style: .regular,
        interactive: true,
        shadowLevel: .floatingPill
    )
    private let percentButton = NSButton()
    private let onZoomOut: () -> Void
    private let onZoomIn: () -> Void
    private let onZoomFit: () -> Void
    private let onSelectActualScale: (CGFloat) -> Void

    init(
        onZoomOut: @escaping () -> Void,
        onZoomIn: @escaping () -> Void,
        onZoomFit: @escaping () -> Void,
        onSelectActualScale: @escaping (CGFloat) -> Void
    ) {
        self.onZoomOut = onZoomOut
        self.onZoomIn = onZoomIn
        self.onZoomFit = onZoomFit
        self.onSelectActualScale = onSelectActualScale
        super.init(frame: .zero)

        wantsLayer = true
        layer?.masksToBounds = false
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updatePercent(_ percent: Int) {
        percentButton.title = "\(percent)% ▾"
    }

    private func setupUI() {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let minusButton = ZoomCircleIconButton(symbolName: "minus", pointSize: 11, tooltip: "缩小 (⌘-)") { [weak self] in
            self?.onZoomOut()
        }

        percentButton.isBordered = false
        percentButton.title = "100% ▾"
        percentButton.font = BlinkTypography.numericReadout
        percentButton.contentTintColor = .labelColor
        percentButton.toolTip = "点击选择缩放倍率或重置 100%"
        percentButton.target = self
        percentButton.action = #selector(handlePercentClick)
        percentButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            percentButton.widthAnchor.constraint(equalToConstant: 62),
            percentButton.heightAnchor.constraint(equalToConstant: 22),
        ])

        let plusButton = ZoomCircleIconButton(symbolName: "plus", pointSize: 11, tooltip: "放大 (⌘+)") { [weak self] in
            self?.onZoomIn()
        }

        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 12),
        ])

        let fitButton = ZoomCircleIconButton(
            symbolName: "arrow.up.left.and.down.right.and.arrow.up.right.and.down.left",
            pointSize: 10.5,
            tooltip: "适配窗口大小 (⌘0)"
        ) { [weak self] in
            self?.onZoomFit()
        }

        stack.addArrangedSubview(minusButton)
        stack.addArrangedSubview(percentButton)
        stack.addArrangedSubview(plusButton)
        stack.addArrangedSubview(divider)
        stack.addArrangedSubview(fitButton)

        pill.contentView = stack
        pill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pill)

        NSLayoutConstraint.activate([
            pill.leadingAnchor.constraint(equalTo: leadingAnchor),
            pill.trailingAnchor.constraint(equalTo: trailingAnchor),
            pill.topAnchor.constraint(equalTo: topAnchor),
            pill.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 30),
        ])
    }

    @objc private func handlePercentClick() {
        let menu = NSMenu()

        let fitItem = NSMenuItem(title: "适配窗口 (⌘0)", action: #selector(handleMenuFit), keyEquivalent: "")
        fitItem.target = self
        menu.addItem(fitItem)

        let actualItem = NSMenuItem(title: "实际像素 100% (⌘1)", action: #selector(handleMenuScale(_:)), keyEquivalent: "")
        actualItem.target = self
        actualItem.representedObject = CGFloat(1.0)
        menu.addItem(actualItem)

        menu.addItem(.separator())

        for (title, scale) in [("50%", CGFloat(0.5)), ("200%", CGFloat(2.0)), ("400%", CGFloat(4.0))] {
            let item = NSMenuItem(title: title, action: #selector(handleMenuScale(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = scale
            menu.addItem(item)
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: percentButton.bounds.maxY + 6), in: percentButton)
    }

    @objc private func handleMenuFit() {
        onZoomFit()
    }

    @objc private func handleMenuScale(_ sender: NSMenuItem) {
        guard let scale = sender.representedObject as? CGFloat else { return }
        onSelectActualScale(scale)
    }
}

@MainActor
private final class ZoomCircleIconButton: NSButton {
    private let onClick: () -> Void
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { updateHighlight() }
    }

    init(symbolName: String, pointSize: CGFloat, tooltip: String, onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 11
        toolTip = tooltip
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)
        imagePosition = .imageOnly
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        contentTintColor = .labelColor
        target = self
        action = #selector(handleClick)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHighlight()
    }

    private func updateHighlight() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHovered
                ? NSColor.labelColor.withAlphaComponent(0.09).cgColor
                : NSColor.clear.cgColor
        }
    }

    @objc private func handleClick() {
        onClick()
    }
}
