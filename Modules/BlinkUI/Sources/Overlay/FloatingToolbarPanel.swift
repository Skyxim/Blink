import AppKit
import BlinkCanvas
import BlinkCore
import QuartzCore

/// 定格选区下方吸附的纯 AppKit 原生 Liquid Glass 悬浮工具栏（独立子 `NSPanel`，避免与遮罩事件冲突）。
@MainActor
public final class FloatingToolbarPanel: NSPanel, NSPopoverDelegate {
    // MARK: - 状态提示语义

    /// 轻量 Toast 状态胶囊的视觉语义（决定前置图标与配色）。
    public enum StatusTone: Sendable, Equatable {
        case neutral
        case success
        case warning
    }

    // MARK: - 动作回调

    public var onSelectTool: ((CanvasTool?) -> Void)?
    public var onStyleChanged: ((AnnotationStyle) -> Void)?
    public var onUndo: (() -> Void)?
    public var onRedo: (() -> Void)?
    /// OCR 按钮：开启或关闭文字选择模式。
    public var onOCR: (() -> Void)?
    public var onAIRedact: ((PromptPreset?, String?) -> Void)?
    /// 自动打码已出现时，主按钮在取消与恢复之间切换。
    public var onToggleAutoRedaction: (() -> Void)?
    public var onSelectPreset: ((UUID) -> Void)?
    public var onDirectivePopoverClosed: (() -> Void)?
    public var onPin: (() -> Void)?
    public var onOpenAssistant: (() -> Void)?
    /// 参数 `quickSave` 为 `true` 时直接保存到默认目录，否则弹出 `NSSavePanel`。
    public var onSave: ((Bool) -> Void)?
    public var onCopy: (() -> Void)?
    public var onCancel: (() -> Void)?

    // MARK: - 布局常量

    private static let mainPillHeight: CGFloat = 42
    private static let secondaryPillHeight: CGFloat = 34
    private static let statusPillHeight: CGFloat = 30
    /// 透明窗口四周为每条独立玻璃胶囊的外投影（L3：radius 16, offset -5）预留防裁切缓冲。
    private static let shadowBleedInsets = NSEdgeInsets(top: 16, left: 20, bottom: 24, right: 20)

    // MARK: - 状态与控件

    private let rootStack = NSStackView()

    private let mainRowContainer = GlassPillContainer(
        cornerRadius: BlinkRadius.pill(forHeight: 42),
        style: .regular,
        interactive: true,
        shadowLevel: .floatingPill
    )
    private let mainStack = NSStackView()

    private let secondaryRowContainer = GlassPillContainer(
        cornerRadius: BlinkRadius.pill(forHeight: 34),
        style: .regular,
        interactive: true,
        shadowLevel: .floatingPill
    )
    private let secondaryStack = NSStackView()

    private let statusHUDPanel: NSPanel = {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        return panel
    }()
    private let statusContainer = GlassPillContainer(
        cornerRadius: BlinkRadius.pill(forHeight: 30),
        style: .regular,
        interactive: false,
        shadowLevel: .floatingPill
    )
    private let statusSpinner = NSProgressIndicator()
    private let statusIconView = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")

    private var toolButtons: [CanvasTool: ToolbarIconButton] = [:]
    private var redactionBrushButton: ToolbarIconButton!
    private var redactionModeButtons: [(tool: CanvasTool, button: RedactionModePillButton)] = []
    private var colorButtons: [(color: RGBAColor, button: ColorSwatchButton)] = []
    private var strokeDotButtons: [(value: CGFloat, button: StrokeDotButton)] = []
    private var fontSizeButtons: [(value: CGFloat, button: FontSizeStepButton)] = []

    private var undoButton: ToolbarIconButton!
    private var redoButton: ToolbarIconButton!
    private var ocrButton: ToolbarIconButton!
    private var aiSplitPill: AISplitPillView!
    private var saveButton: ToolbarIconButton!
    private var finishButton: FinishActionPillButton!

    private var selectedTool: CanvasTool?
    /// 当前三合一「打码笔」记住的打码样式（默认读取用户偏好，切换二级条时实时同步）。
    public private(set) var activeRedactionTool: CanvasTool = .mosaic
    private var currentStyle: AnnotationStyle = .default
    private var presets: [PromptPreset] = []
    private var selectedPresetID: UUID?
    private var statusDismissWorkItem: DispatchWorkItem?
    private var statusAnimationGeneration: UInt64 = 0
    private var directivePopover: NSPopover?

    private var lastAnchorSelectionRect: NSRect = .zero
    private var lastAnchorScreenFrame: NSRect = .zero

    public init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 82),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        buildUI()
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    // MARK: - 外部状态同步

    /// 按用户默认设置初始化三合一「打码笔」对应的打码样式。
    public func setDefaultRedactionStyle(_ style: RedactionStyle) {
        activeRedactionTool = Self.canvasTool(for: style)
        syncRedactionBrushSymbol()
        if selectedTool?.isRedactionTool == true {
            selectedTool = activeRedactionTool
            updateSecondarySelectionVisuals()
        }
    }

    /// 同步工具栏高亮态与二级属性胶囊（`.select` 自动归一为 `nil` 默认选择态）。
    public func setSelectedTool(_ tool: CanvasTool?) {
        let normalized: CanvasTool? = (tool == .select) ? nil : tool
        selectedTool = normalized
        if let normalized, normalized.isRedactionTool {
            activeRedactionTool = normalized
            syncRedactionBrushSymbol()
        }

        for (candidate, button) in toolButtons {
            button.isToggledOn = (candidate == normalized)
        }
        redactionBrushButton.isToggledOn = (normalized?.isRedactionTool == true)

        rebuildSecondaryBar()
        relayoutPanel()
    }

    public func setOCRModeEnabled(_ enabled: Bool) {
        ocrButton.isToggledOn = enabled
    }

    public func setStyle(_ style: AnnotationStyle) {
        currentStyle = style
        updateSecondarySelectionVisuals()
    }

    /// 顺次切换三合一打码笔样式（马赛克 → 高斯模糊 → 纯色块），并同步主按钮图标与二级胶囊。
    @discardableResult
    public func cycleRedactionStyle() -> CanvasTool {
        let cycle: [CanvasTool] = [.mosaic, .blur, .solidRedact]
        let nextTool: CanvasTool
        if let currentIndex = cycle.firstIndex(of: activeRedactionTool) {
            nextTool = cycle[(currentIndex + 1) % cycle.count]
        } else {
            nextTool = .mosaic
        }
        activeRedactionTool = nextTool
        selectedTool = nextTool
        syncRedactionBrushSymbol()
        for (candidate, button) in toolButtons {
            button.isToggledOn = (candidate == nextTool)
        }
        redactionBrushButton.isToggledOn = true
        rebuildSecondaryBar()
        relayoutPanel()
        return nextTool
    }

    /// 按当前激活工具分四档调节线宽（几何/画笔）或字号（文字/序号），并返回更新后的样式。
    public func adjustCurrentStyleSize(increase: Bool) -> AnnotationStyle? {
        guard let tool = selectedTool, !tool.isRedactionTool else { return nil }
        let isFontTool = (tool == .text || tool == .counter)
        if isFontTool {
            let options: [CGFloat] = [16, 24, 34, 46]
            let currentIdx = Self.nearestIndex(for: currentStyle.fontSize, in: options)
            let nextIdx = min(max(currentIdx + (increase ? 1 : -1), 0), options.count - 1)
            guard nextIdx != currentIdx else { return nil }
            currentStyle.fontSize = options[nextIdx]
        } else {
            let options: [CGFloat] = [2, 4, 7, 11]
            let currentIdx = Self.nearestIndex(for: currentStyle.lineWidth, in: options)
            let nextIdx = min(max(currentIdx + (increase ? 1 : -1), 0), options.count - 1)
            guard nextIdx != currentIdx else { return nil }
            currentStyle.lineWidth = options[nextIdx]
        }
        updateSecondarySelectionVisuals()
        return currentStyle
    }

    /// 快捷键直接打开临时 AI 打码指令输入浮层。
    public func presentCustomDirectivePopover() {
        handleOpenCustomDirectivePopover()
    }

    private static func nearestIndex(for value: CGFloat, in options: [CGFloat]) -> Int {
        var bestIndex = 0
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, candidate) in options.enumerated() {
            let distance = abs(candidate - value)
            if distance < bestDistance {
                bestDistance = distance
                bestIndex = index
            }
        }
        return bestIndex
    }

    public func updateUndoRedoState(canUndo: Bool, canRedo: Bool) {
        undoButton.isEnabled = canUndo
        redoButton.isEnabled = canRedo
    }

    public func updatePresets(_ presets: [PromptPreset], selectedPresetID: UUID?) {
        self.presets = presets
        self.selectedPresetID = selectedPresetID ?? presets.first?.id
    }

    public func setRedacting(_ isRedacting: Bool) {
        aiSplitPill.isRedacting = isRedacting
    }

    /// 自动打码完成后的取消/恢复状态；按钮图标和提示同步反映当前是否已关闭自动打码。
    public func setAutoRedactToggleState(hasAutoRedaction: Bool, isSuppressed: Bool) {
        aiSplitPill.setAutoRedactToggleState(
            isAvailable: hasAutoRedaction,
            isSuppressed: hasAutoRedaction && isSuppressed
        )
    }

    /// 显示独立顶部居中 HUD 状态玻璃胶囊（与工具栏完全解耦，绝不引起工具栏尺寸或位置跳动）。
    public func showStatus(
        _ message: String,
        isProgress: Bool = false,
        tone: StatusTone = .neutral,
        autoDismissAfter seconds: TimeInterval? = 2.8,
        in screenAppKitFrame: NSRect? = nil
    ) {
        if let screenAppKitFrame {
            lastAnchorScreenFrame = screenAppKitFrame
        }
        statusDismissWorkItem?.cancel()
        statusDismissWorkItem = nil
        statusAnimationGeneration &+= 1
        let expectedGen = statusAnimationGeneration

        statusLabel.stringValue = message
        statusSpinner.isHidden = !isProgress
        if isProgress {
            statusSpinner.startAnimation(nil)
            statusIconView.isHidden = true
        } else {
            statusSpinner.stopAnimation(nil)
            configureStatusIcon(for: tone)
            statusIconView.isHidden = false
        }

        let wasHidden = !statusHUDPanel.isVisible || statusContainer.isHidden
        statusContainer.isHidden = false
        layoutAndPositionStatusHUD()

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            statusHUDPanel.alphaValue = 1.0
            statusContainer.alphaValue = 1.0
            statusHUDPanel.orderFrontRegardless()
        } else {
            statusContainer.alphaValue = 1.0
            if wasHidden {
                statusHUDPanel.alphaValue = 0.0
            }
            statusHUDPanel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                statusHUDPanel.animator().alphaValue = 1.0
            }
        }

        if let seconds, !isProgress {
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, self.statusAnimationGeneration == expectedGen else { return }
                self.hideStatus()
            }
            statusDismissWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: workItem)
        }
    }

    /// 隐藏独立状态玻璃胶囊（不影响悬浮工具栏位置）。
    public func hideStatus() {
        statusDismissWorkItem?.cancel()
        statusDismissWorkItem = nil
        statusSpinner.stopAnimation(nil)
        guard statusHUDPanel.isVisible || !statusContainer.isHidden else { return }

        statusAnimationGeneration &+= 1
        let expectedGen = statusAnimationGeneration

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            statusHUDPanel.alphaValue = 0.0
            statusContainer.isHidden = true
            statusHUDPanel.orderOut(nil)
            return
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            statusHUDPanel.animator().alphaValue = 0.0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.statusAnimationGeneration == expectedGen else { return }
                self.statusContainer.isHidden = true
                self.statusHUDPanel.orderOut(nil)
            }
        }
    }

    public override func orderOut(_ sender: Any?) {
        statusDismissWorkItem?.cancel()
        statusDismissWorkItem = nil
        statusSpinner.stopAnimation(nil)
        statusContainer.isHidden = true
        statusHUDPanel.orderOut(nil)
        super.orderOut(sender)
    }

    public override func close() {
        statusDismissWorkItem?.cancel()
        statusDismissWorkItem = nil
        statusSpinner.stopAnimation(nil)
        statusContainer.isHidden = true
        statusHUDPanel.orderOut(nil)
        super.close()
    }

    /// 自动吸附选区下沿；空间不足翻到上沿或内部，并水平夹紧屏幕边界。
    public func reposition(relativeTo selectionAppKitRect: NSRect, in screenAppKitFrame: NSRect) {
        lastAnchorSelectionRect = selectionAppKitRect
        lastAnchorScreenFrame = screenAppKitFrame
        applyPositioning()
        if statusHUDPanel.isVisible {
            layoutAndPositionStatusHUD()
        }
    }

    public func dismissPopovers() {
        directivePopover?.close()
        directivePopover = nil
    }

    // MARK: - 界面搭建

    private func buildUI() {
        let wrapper = NSView()
        wrapper.wantsLayer = true
        wrapper.layer?.masksToBounds = false

        rootStack.orientation = .vertical
        rootStack.alignment = .trailing
        rootStack.spacing = 6
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        buildMainBar()
        buildSecondaryBarContainer()
        buildStatusBarContainer()

        rootStack.addArrangedSubview(mainRowContainer)
        rootStack.addArrangedSubview(secondaryRowContainer)

        wrapper.addSubview(rootStack)
        let insets = Self.shadowBleedInsets
        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: insets.left),
            rootStack.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -insets.right),
            rootStack.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: insets.top),
            rootStack.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -insets.bottom),
        ])

        contentView = wrapper
        relayoutPanel()
    }

    private func buildMainBar() {
        mainRowContainer.translatesAutoresizingMaskIntoConstraints = false
        mainStack.orientation = .horizontal
        mainStack.alignment = .centerY
        mainStack.spacing = 2
        mainStack.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        // 1. 几何与手绘（4）
        let geometrySpecs: [(CanvasTool, String, String)] = [
            (.rect, "rectangle", "矩形标注 (1)"),
            (.ellipse, "circle", "椭圆标注 (2)"),
            (.arrow, "arrow.up.right", "箭头标注 (3)"),
            (.pen, "scribble.variable", "自由画笔 (4)"),
        ]
        for (tool, symbol, tip) in geometrySpecs {
            let button = makeToolButton(tool: tool, symbol: symbol, tooltip: tip)
            mainStack.addArrangedSubview(button)
        }

        mainStack.addArrangedSubview(makeSeparator(containerWidth: 11, lineHeight: 16))

        // 2. 打码与文字（3）：三合一打码笔 + 文字 + 序号
        redactionBrushButton = ToolbarIconButton(
            symbolName: Self.symbolName(for: activeRedactionTool),
            tooltip: "手动打码笔 (5 / M，激活后再按 M 切换马赛克/模糊/纯色)"
        ) { [weak self] in
            guard let self else { return }
            let nextTool: CanvasTool? = (self.selectedTool?.isRedactionTool == true) ? nil : self.activeRedactionTool
            self.setSelectedTool(nextTool)
            self.onSelectTool?(nextTool)
        }
        mainStack.addArrangedSubview(redactionBrushButton)

        let textButton = makeToolButton(tool: .text, symbol: "textformat", tooltip: "文字标注 (6)")
        let counterButton = makeToolButton(tool: .counter, symbol: "1.circle", tooltip: "递增序号标注 (7)")
        mainStack.addArrangedSubview(textButton)
        mainStack.addArrangedSubview(counterButton)

        mainStack.addArrangedSubview(makeSeparator(containerWidth: 11, lineHeight: 16))

        // 3. 历史栈（2）
        undoButton = ToolbarIconButton(symbolName: "arrow.uturn.backward", tooltip: "撤销 (⌘Z)") { [weak self] in
            self?.onUndo?()
        }
        undoButton.isEnabled = false
        redoButton = ToolbarIconButton(symbolName: "arrow.uturn.forward", tooltip: "重做 (⇧⌘Z)") { [weak self] in
            self?.onRedo?()
        }
        redoButton.isEnabled = false
        mainStack.addArrangedSubview(undoButton)
        mainStack.addArrangedSubview(redoButton)

        mainStack.addArrangedSubview(makeSeparator(containerWidth: 11, lineHeight: 16))

        // 4. 智能能力（2）：OCR + AI 打码组合微胶囊
        ocrButton = ToolbarIconButton(symbolName: "doc.text.viewfinder", tooltip: "开启或关闭 OCR 文字选择 (O)") { [weak self] in
            self?.onOCR?()
        }
        mainStack.addArrangedSubview(ocrButton)

        aiSplitPill = AISplitPillView(
            onPrimaryClick: { [weak self] in
                guard let self else { return }
                if self.aiSplitPill.hasAutoRedaction {
                    self.onToggleAutoRedaction?()
                    return
                }
                let activePreset = self.presets.first { $0.id == self.selectedPresetID }
                self.onAIRedact?(activePreset, nil)
            },
            onMenuClick: { [weak self] in
                self?.presentAIMenu()
            }
        )
        mainStack.addArrangedSubview(aiSplitPill)

        mainStack.addArrangedSubview(makeSeparator(containerWidth: 11, lineHeight: 16))

        // 5. 工作流转（2）
        let pinButton = ToolbarIconButton(symbolName: "pin", tooltip: "贴图置顶 (P)") { [weak self] in
            self?.onPin?()
        }
        let assistantButton = ToolbarIconButton(symbolName: "sidebar.right", tooltip: "在辅助工作台中精细编辑 (E)") { [weak self] in
            self?.onOpenAssistant?()
        }
        mainStack.addArrangedSubview(pinButton)
        mainStack.addArrangedSubview(assistantButton)

        mainStack.addArrangedSubview(makeSeparator(containerWidth: 11, lineHeight: 16))

        // 6. 终结动作（3）：保存 + 「✓ 完成」主强调胶囊 + 取消
        saveButton = ToolbarIconButton(
            symbolName: "square.and.arrow.down",
            tooltip: "保存截图 (⌘S，按住 ⌥ 快速保存)"
        ) { [weak self] in
            let isOptionPressed = NSEvent.modifierFlags.contains(.option)
            self?.onSave?(isOptionPressed)
        }
        finishButton = FinishActionPillButton(
            tooltip: "复制到剪贴板并完成 (⌘C / Return)"
        ) { [weak self] in
            self?.onCopy?()
        }
        let cancelButton = ToolbarIconButton(
            symbolName: "xmark",
            tooltip: "退出截屏 (Esc)",
            isDestructiveHover: true
        ) { [weak self] in
            self?.onCancel?()
        }

        mainStack.addArrangedSubview(saveButton)
        mainStack.addArrangedSubview(finishButton)
        mainStack.addArrangedSubview(cancelButton)

        mainRowContainer.contentView = mainStack
        NSLayoutConstraint.activate([
            mainRowContainer.heightAnchor.constraint(equalToConstant: Self.mainPillHeight),
        ])
    }

    private func buildSecondaryBarContainer() {
        secondaryRowContainer.translatesAutoresizingMaskIntoConstraints = false
        secondaryStack.orientation = .horizontal
        secondaryStack.alignment = .centerY
        secondaryStack.spacing = 5
        secondaryStack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        secondaryStack.translatesAutoresizingMaskIntoConstraints = false

        secondaryRowContainer.contentView = secondaryStack
        secondaryRowContainer.isHidden = true
        NSLayoutConstraint.activate([
            secondaryRowContainer.heightAnchor.constraint(equalToConstant: Self.secondaryPillHeight),
        ])
    }

    private func buildStatusBarContainer() {
        statusContainer.translatesAutoresizingMaskIntoConstraints = false
        statusContainer.allowsHitTesting = false
        statusContainer.isHidden = true
        statusContainer.alphaValue = 0.0

        let statusStack = NSStackView()
        statusStack.orientation = .horizontal
        statusStack.alignment = .centerY
        statusStack.spacing = 6
        statusStack.edgeInsets = NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 12)
        statusStack.translatesAutoresizingMaskIntoConstraints = false

        statusSpinner.style = .spinning
        statusSpinner.controlSize = .small
        statusSpinner.isDisplayedWhenStopped = false
        statusSpinner.isHidden = true
        statusSpinner.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusSpinner.widthAnchor.constraint(equalToConstant: 14),
            statusSpinner.heightAnchor.constraint(equalToConstant: 14),
        ])

        statusIconView.imageScaling = .scaleProportionallyDown
        statusIconView.isHidden = true
        statusIconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusIconView.widthAnchor.constraint(equalToConstant: 14),
            statusIconView.heightAnchor.constraint(equalToConstant: 14),
        ])

        statusLabel.font = BlinkTypography.captionMedium
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.maximumNumberOfLines = 1
        updateStatusLabelColor(reducedTransparency: statusContainer.isUsingReducedTransparencyFallback)

        statusStack.addArrangedSubview(statusSpinner)
        statusStack.addArrangedSubview(statusIconView)
        statusStack.addArrangedSubview(statusLabel)
        statusContainer.contentView = statusStack
        statusContainer.onReducedTransparencyChanged = { [weak self] reduced in
            self?.updateStatusLabelColor(reducedTransparency: reduced)
        }

        NSLayoutConstraint.activate([
            statusContainer.heightAnchor.constraint(equalToConstant: Self.statusPillHeight),
            statusLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])

        // 挂载到独立的顶部居中 HUD 浮窗中，彻底与悬浮工具栏布局隔离。
        let hudWrapper = NSView()
        hudWrapper.wantsLayer = true
        hudWrapper.layer?.masksToBounds = false
        hudWrapper.addSubview(statusContainer)
        let insets = Self.shadowBleedInsets
        NSLayoutConstraint.activate([
            statusContainer.leadingAnchor.constraint(equalTo: hudWrapper.leadingAnchor, constant: insets.left),
            statusContainer.trailingAnchor.constraint(equalTo: hudWrapper.trailingAnchor, constant: -insets.right),
            statusContainer.topAnchor.constraint(equalTo: hudWrapper.topAnchor, constant: insets.top),
            statusContainer.bottomAnchor.constraint(equalTo: hudWrapper.bottomAnchor, constant: -insets.bottom),
        ])
        statusHUDPanel.contentView = hudWrapper
    }

    /// 计算并将独立状态 HUD 胶囊定位于当前活动屏幕顶部正中（避开菜单栏与刘海，不遮挡工具栏且永不引起工具栏位移）。
    private func layoutAndPositionStatusHUD() {
        statusHUDPanel.contentView?.layoutSubtreeIfNeeded()
        let contentSize = statusContainer.fittingSize
        let insets = Self.shadowBleedInsets
        let visibleWidth = ceil(max(contentSize.width, 80))
        let visibleHeight = Self.statusPillHeight
        let panelSize = NSSize(
            width: visibleWidth + insets.left + insets.right,
            height: visibleHeight + insets.top + insets.bottom
        )
        statusHUDPanel.setContentSize(panelSize)

        let anchorScreenFrame: NSRect
        let visibleTopY: CGFloat
        if !lastAnchorScreenFrame.isEmpty {
            anchorScreenFrame = lastAnchorScreenFrame
            if let matchedScreen = NSScreen.screens.first(where: {
                abs($0.frame.minX - lastAnchorScreenFrame.minX) < 2
                    && abs($0.frame.minY - lastAnchorScreenFrame.minY) < 2
            }) {
                visibleTopY = matchedScreen.visibleFrame.maxY - 14
            } else {
                visibleTopY = lastAnchorScreenFrame.maxY - 48
            }
        } else if let mainScreen = NSScreen.main {
            anchorScreenFrame = mainScreen.frame
            visibleTopY = mainScreen.visibleFrame.maxY - 14
        } else {
            return
        }

        let visibleX = anchorScreenFrame.midX - visibleWidth * 0.5
        let visibleY = visibleTopY - visibleHeight
        statusHUDPanel.setFrameOrigin(NSPoint(
            x: floor(visibleX - insets.left),
            y: floor(visibleY - insets.bottom)
        ))
    }

    private func makeToolButton(tool: CanvasTool, symbol: String, tooltip: String) -> ToolbarIconButton {
        let button = ToolbarIconButton(symbolName: symbol, tooltip: tooltip) { [weak self] in
            guard let self else { return }
            let nextTool: CanvasTool? = (self.selectedTool == tool) ? nil : tool
            self.setSelectedTool(nextTool)
            self.onSelectTool?(nextTool)
        }
        toolButtons[tool] = button
        return button
    }

    private func makeSeparator(containerWidth: CGFloat, lineHeight: CGFloat) -> NSView {
        let holder = NSView()
        holder.translatesAutoresizingMaskIntoConstraints = false

        let line = DynamicDividerView()
        line.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(line)

        NSLayoutConstraint.activate([
            holder.widthAnchor.constraint(equalToConstant: containerWidth),
            holder.heightAnchor.constraint(equalToConstant: lineHeight),
            line.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
            line.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            line.widthAnchor.constraint(equalToConstant: 1),
            line.heightAnchor.constraint(equalToConstant: lineHeight),
        ])
        return holder
    }

    private func configureStatusIcon(for tone: StatusTone) {
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
        let symbolName: String
        let tintColor: NSColor
        switch tone {
        case .success:
            symbolName = "checkmark.circle.fill"
            tintColor = BlinkColor.readyGreen
        case .warning:
            symbolName = "exclamationmark.circle.fill"
            tintColor = BlinkColor.warnAmber
        case .neutral:
            symbolName = "info.circle.fill"
            tintColor = BlinkColor.infoCalm
        }
        statusIconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        statusIconView.contentTintColor = tintColor
    }

    private func updateStatusLabelColor(reducedTransparency: Bool) {
        statusLabel.textColor = reducedTransparency ? .white : .labelColor
    }

    private func syncRedactionBrushSymbol() {
        redactionBrushButton.setSymbolName(Self.symbolName(for: activeRedactionTool))
    }

    private static func canvasTool(for style: RedactionStyle) -> CanvasTool {
        switch style {
        case .pixelate: .mosaic
        case .gaussianBlur: .blur
        case .solidBlock: .solidRedact
        }
    }

    private static func symbolName(for redactionTool: CanvasTool) -> String {
        switch redactionTool {
        case .mosaic: "checkerboard.rectangle"
        case .blur: "drop.halffull"
        case .solidRedact: "rectangle.fill"
        default: "checkerboard.rectangle"
        }
    }

    // MARK: - 二级属性胶囊（模式 A 打码样式 / 模式 B 颜色+线宽 / 模式 C 颜色+字号）

    private func rebuildSecondaryBar() {
        for view in secondaryStack.arrangedSubviews {
            secondaryStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        redactionModeButtons.removeAll()
        colorButtons.removeAll()
        strokeDotButtons.removeAll()
        fontSizeButtons.removeAll()

        guard let tool = selectedTool else {
            secondaryRowContainer.isHidden = true
            return
        }

        // 模式 A：打码笔三合一样式切换
        if tool.isRedactionTool {
            let modes: [(CanvasTool, String, String)] = [
                (.mosaic, "checkerboard.rectangle", "马赛克"),
                (.blur, "drop.halffull", "高斯模糊"),
                (.solidRedact, "rectangle.fill", "纯色块"),
            ]
            for (modeTool, symbol, title) in modes {
                let btn = RedactionModePillButton(symbolName: symbol, title: title) { [weak self] in
                    guard let self else { return }
                    self.activeRedactionTool = modeTool
                    self.selectedTool = modeTool
                    self.syncRedactionBrushSymbol()
                    self.updateSecondarySelectionVisuals()
                    self.onSelectTool?(modeTool)
                }
                redactionModeButtons.append((modeTool, btn))
                secondaryStack.addArrangedSubview(btn)
            }
            secondaryRowContainer.isHidden = false
            updateSecondarySelectionVisuals()
            return
        }

        // 模式 B / C：8 色预设圆点
        for presetColor in RGBAColor.presets {
            let swatch = ColorSwatchButton(color: presetColor) { [weak self] in
                guard let self else { return }
                self.currentStyle.strokeColor = presetColor
                self.updateSecondarySelectionVisuals()
                self.onStyleChanged?(self.currentStyle)
            }
            colorButtons.append((presetColor, swatch))
            secondaryStack.addArrangedSubview(swatch)
        }

        secondaryStack.addArrangedSubview(makeSeparator(containerWidth: 9, lineHeight: 16))

        let isFontTool = (tool == .text || tool == .counter)
        if isFontTool {
            // 模式 C：4 档阶梯尺寸 "Aa" 预览
            let fontOptions: [(canvasSize: CGFloat, previewPointSize: CGFloat, tooltip: String)] = [
                (16, 10.0, "小字号 (16px)"),
                (24, 11.5, "标准字号 (24px)"),
                (34, 13.5, "大字号 (34px)"),
                (46, 15.5, "特大字号 (46px)"),
            ]
            for option in fontOptions {
                let btn = FontSizeStepButton(
                    previewFontSize: option.previewPointSize,
                    tooltip: option.tooltip
                ) { [weak self] in
                    guard let self else { return }
                    self.currentStyle.fontSize = option.canvasSize
                    self.updateSecondarySelectionVisuals()
                    self.onStyleChanged?(self.currentStyle)
                }
                fontSizeButtons.append((option.canvasSize, btn))
                secondaryStack.addArrangedSubview(btn)
            }
        } else {
            // 模式 B：4 档实心线宽圆点预览（3 / 5 / 8 / 11pt）
            let strokeOptions: [(canvasWidth: CGFloat, dotDiameter: CGFloat, tooltip: String)] = [
                (2, 3, "细线宽 (2px)"),
                (4, 5, "标准线宽 (4px)"),
                (7, 8, "粗线宽 (7px)"),
                (11, 11, "特粗线宽 (11px)"),
            ]
            for option in strokeOptions {
                let btn = StrokeDotButton(
                    dotDiameter: option.dotDiameter,
                    tooltip: option.tooltip
                ) { [weak self] in
                    guard let self else { return }
                    self.currentStyle.lineWidth = option.canvasWidth
                    self.updateSecondarySelectionVisuals()
                    self.onStyleChanged?(self.currentStyle)
                }
                strokeDotButtons.append((option.canvasWidth, btn))
                secondaryStack.addArrangedSubview(btn)
            }
        }

        secondaryRowContainer.isHidden = false
        updateSecondarySelectionVisuals()
    }

    private func updateSecondarySelectionVisuals() {
        for (modeTool, button) in redactionModeButtons {
            button.isSelectedMode = (modeTool == activeRedactionTool)
        }
        for (color, button) in colorButtons {
            button.isSelectedSwatch = (color == currentStyle.strokeColor)
        }
        for (value, button) in strokeDotButtons {
            button.isSelectedOption = abs(value - currentStyle.lineWidth) < 0.5
        }
        for (value, button) in fontSizeButtons {
            button.isSelectedOption = abs(value - currentStyle.fontSize) < 0.5
        }
    }

    // MARK: - AI 预设菜单与临时指令浮层

    private func presentAIMenu() {
        let menu = NSMenu()

        let header = NSMenuItem(title: "AI 打码预设", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        for preset in presets {
            let item = NSMenuItem(
                title: preset.name,
                action: #selector(handleSelectPresetMenuItem(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = preset.id
            item.state = (preset.id == selectedPresetID) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let directiveItem = NSMenuItem(
            title: "输入临时指令并立即打码…",
            action: #selector(handleOpenCustomDirectivePopover),
            keyEquivalent: ""
        )
        directiveItem.target = self
        menu.addItem(directiveItem)

        let point = NSPoint(x: 0, y: -4)
        menu.popUp(positioning: nil, at: point, in: aiSplitPill)
    }

    @objc private func handleSelectPresetMenuItem(_ sender: NSMenuItem) {
        guard let presetID = sender.representedObject as? UUID,
              let preset = presets.first(where: { $0.id == presetID })
        else {
            return
        }
        selectedPresetID = presetID
        onSelectPreset?(presetID)
        onAIRedact?(preset, nil)
    }

    @objc private func handleOpenCustomDirectivePopover() {
        directivePopover?.close()

        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        let controller = QuickDirectiveViewController(
            onSubmit: { [weak self, weak popover] directive in
                popover?.close()
                guard let self else { return }
                let preset = self.presets.first { $0.id == self.selectedPresetID }
                self.onAIRedact?(preset, directive)
            },
            onCancel: { [weak popover] in
                popover?.close()
            }
        )
        popover.contentViewController = controller
        popover.show(relativeTo: aiSplitPill.bounds, of: aiSplitPill, preferredEdge: .minY)
        directivePopover = popover
    }

    public func popoverDidClose(_ notification: Notification) {
        if let closed = notification.object as? NSPopover, closed === directivePopover {
            directivePopover = nil
        }
        onDirectivePopoverClosed?()
    }

    // MARK: - 自适应布局与位置计算

    private func relayoutPanel() {
        contentView?.layoutSubtreeIfNeeded()
        let contentSize = rootStack.fittingSize
        let insets = Self.shadowBleedInsets
        let panelSize = NSSize(
            width: ceil(contentSize.width) + insets.left + insets.right,
            height: ceil(contentSize.height) + insets.top + insets.bottom
        )
        setContentSize(panelSize)
        if !lastAnchorSelectionRect.isEmpty, !lastAnchorScreenFrame.isEmpty {
            applyPositioning()
        }
    }

    private func applyPositioning() {
        let insets = Self.shadowBleedInsets
        let visibleSize = NSSize(
            width: max(0, frame.width - insets.left - insets.right),
            height: max(0, frame.height - insets.top - insets.bottom)
        )
        let gap: CGFloat = 8
        let margin: CGFloat = 8
        let selection = lastAnchorSelectionRect
        let screen = lastAnchorScreenFrame

        // 优先吸附选区下沿；空间不足翻到上沿；两者都不够时置于选区内部底部。
        let belowY = selection.minY - gap - visibleSize.height
        let aboveY = selection.maxY + gap
        let insideBottomY = selection.minY + 12

        let visibleY: CGFloat
        if belowY >= screen.minY + margin {
            visibleY = belowY
        } else if aboveY + visibleSize.height <= screen.maxY - margin {
            visibleY = aboveY
        } else {
            visibleY = min(
                max(insideBottomY, screen.minY + margin),
                screen.maxY - visibleSize.height - margin
            )
        }

        // 水平默认与选区右对齐（rootStack 同步右对齐）；靠左贴边时自动切为左对齐。
        var visibleX = selection.maxX - visibleSize.width
        let anchorLeading: Bool
        if visibleX < screen.minX + margin {
            visibleX = selection.minX
            anchorLeading = true
        } else {
            anchorLeading = false
        }
        visibleX = min(
            max(visibleX, screen.minX + margin),
            screen.maxX - visibleSize.width - margin
        )

        let desiredAlignment: NSLayoutConstraint.Attribute = anchorLeading ? .leading : .trailing
        if rootStack.alignment != desiredAlignment {
            rootStack.alignment = desiredAlignment
            contentView?.layoutSubtreeIfNeeded()
        }

        setFrameOrigin(NSPoint(
            x: floor(visibleX - insets.left),
            y: floor(visibleY - insets.bottom)
        ))
    }
}

// MARK: - 细竖分割线

@MainActor
private final class DynamicDividerView: NSView {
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
            layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        }
    }
}

// MARK: - 纯 AppKit 临时指令输入浮层控制器

@MainActor
private final class QuickDirectiveViewController: NSViewController, NSTextFieldDelegate {
    private let textField = NSTextField()
    private let onSubmit: (String) -> Void
    private let onCancel: () -> Void

    init(onSubmit: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 96))

        let titleLabel = NSTextField(labelWithString: "临时 AI 打码指令")
        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let scopeBadge = NSView()
        scopeBadge.wantsLayer = true
        scopeBadge.layer?.cornerRadius = 8
        scopeBadge.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        scopeBadge.translatesAutoresizingMaskIntoConstraints = false

        let scopeLabel = NSTextField(labelWithString: "仅本次生效")
        scopeLabel.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        scopeLabel.textColor = .secondaryLabelColor
        scopeLabel.translatesAutoresizingMaskIntoConstraints = false
        scopeBadge.addSubview(scopeLabel)

        textField.placeholderString = "例如：隐藏所有客户名、项目代号与合同金额"
        textField.font = NSFont.systemFont(ofSize: 12)
        textField.bezelStyle = .roundedBezel
        textField.delegate = self
        textField.translatesAutoresizingMaskIntoConstraints = false

        let runButton = NSButton(title: "立即打码 ⏎", target: self, action: #selector(handleSubmit))
        runButton.bezelStyle = .rounded
        runButton.controlSize = .small
        runButton.bezelColor = .controlAccentColor
        runButton.keyEquivalent = "\r"
        runButton.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(titleLabel)
        container.addSubview(scopeBadge)
        container.addSubview(textField)
        container.addSubview(runButton)

        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 320),
            container.heightAnchor.constraint(equalToConstant: 96),

            titleLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),

            scopeBadge.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            scopeBadge.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            scopeBadge.heightAnchor.constraint(equalToConstant: 16),
            scopeLabel.leadingAnchor.constraint(equalTo: scopeBadge.leadingAnchor, constant: 6),
            scopeLabel.trailingAnchor.constraint(equalTo: scopeBadge.trailingAnchor, constant: -6),
            scopeLabel.centerYAnchor.constraint(equalTo: scopeBadge.centerYAnchor),

            textField.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            textField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            textField.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            textField.heightAnchor.constraint(equalToConstant: 26),

            runButton.topAnchor.constraint(equalTo: textField.bottomAnchor, constant: 8),
            runButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
        ])

        view = container
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeKey()
        view.window?.makeFirstResponder(textField)
    }

    @objc private func handleSubmit() {
        let trimmed = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSubmit(trimmed)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            handleSubmit()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onCancel()
            return true
        }
        return false
    }
}

// MARK: - 主工具栏 30×30pt 同心微胶囊按钮

@MainActor
private final class ToolbarIconButton: NSButton {
    private let onClick: () -> Void
    private let isDestructiveHover: Bool
    private var trackingArea: NSTrackingArea?
    private var isHovered: Bool = false {
        didSet { updateAppearance() }
    }
    private var isPressed: Bool = false {
        didSet { updateAppearance() }
    }

    var isToggledOn: Bool = false {
        didSet { updateAppearance() }
    }

    init(
        symbolName: String,
        tooltip: String,
        width: CGFloat = 30,
        isDestructiveHover: Bool = false,
        onClick: @escaping () -> Void
    ) {
        self.onClick = onClick
        self.isDestructiveHover = isDestructiveHover
        super.init(frame: .zero)

        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = BlinkRadius.toolbarItem
        layer?.cornerCurve = .continuous
        toolTip = tooltip
        imagePosition = .imageOnly
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        setSymbolName(symbolName)

        target = self
        action = #selector(handleClick)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 30),
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSymbolName(_ symbolName: String) {
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)
    }

    override var isEnabled: Bool {
        didSet {
            if !isEnabled {
                isHovered = false
                isPressed = false
            }
            alphaValue = isEnabled ? 1.0 : 0.32
            updateAppearance()
        }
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
        guard isEnabled else { return }
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        super.mouseDown(with: event)
        isPressed = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            guard isEnabled else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
                contentTintColor = .labelColor
                return
            }

            if isToggledOn {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isPressed ? 0.26 : 0.18).cgColor
                layer?.borderWidth = 1.0
                layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.38).cgColor
                contentTintColor = .controlAccentColor
            } else if isPressed {
                let fill = isDestructiveHover
                    ? BlinkColor.dangerRed.withAlphaComponent(0.22)
                    : NSColor.labelColor.withAlphaComponent(0.16)
                layer?.backgroundColor = fill.cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
                contentTintColor = isDestructiveHover ? BlinkColor.dangerRed : .labelColor
            } else if isHovered {
                let fill = isDestructiveHover
                    ? BlinkColor.dangerRed.withAlphaComponent(0.14)
                    : NSColor.labelColor.withAlphaComponent(0.09)
                layer?.backgroundColor = fill.cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
                contentTintColor = isDestructiveHover ? BlinkColor.dangerRed : .labelColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
                contentTintColor = .labelColor
            }
        }
    }

    @objc private func handleClick() {
        onClick()
    }
}

// MARK: - AI 打码靛紫微强调组合胶囊（48 × 30pt, R15）

@MainActor
private final class AISplitPillView: NSView {
    private let primaryButton: SplitSegmentButton
    private let dividerView = NSView()
    private let menuButton: SplitSegmentButton
    private let spinner = NSProgressIndicator()
    private(set) var hasAutoRedaction = false
    private var isAutoRedactSuppressed = false

    var isRedacting: Bool = false {
        didSet {
            guard oldValue != isRedacting else { return }
            updateRedactingState()
        }
    }

    func setAutoRedactToggleState(isAvailable: Bool, isSuppressed: Bool) {
        hasAutoRedaction = isAvailable
        isAutoRedactSuppressed = isAvailable && isSuppressed
        updateRedactingState()
    }

    init(
        onPrimaryClick: @escaping () -> Void,
        onMenuClick: @escaping () -> Void
    ) {
        self.primaryButton = SplitSegmentButton(
            symbolName: "wand.and.sparkles",
            pointSize: 13,
            weight: .medium,
            tooltip: "一键 AI 深度打码 (D)",
            onClick: onPrimaryClick
        )
        self.menuButton = SplitSegmentButton(
            symbolName: "chevron.down",
            pointSize: 9,
            weight: .bold,
            tooltip: "切换预设或输入临时指令 (⌘K)",
            onClick: onMenuClick
        )
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = BlinkRadius.toolbarItem
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.8

        dividerView.wantsLayer = true
        dividerView.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        spinner.translatesAutoresizingMaskIntoConstraints = false

        primaryButton.translatesAutoresizingMaskIntoConstraints = false
        menuButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(primaryButton)
        addSubview(spinner)
        addSubview(dividerView)
        addSubview(menuButton)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 48),
            heightAnchor.constraint(equalToConstant: 30),

            primaryButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            primaryButton.topAnchor.constraint(equalTo: topAnchor),
            primaryButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            primaryButton.widthAnchor.constraint(equalToConstant: 30),

            spinner.centerXAnchor.constraint(equalTo: primaryButton.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: primaryButton.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 14),
            spinner.heightAnchor.constraint(equalToConstant: 14),

            dividerView.leadingAnchor.constraint(equalTo: primaryButton.trailingAnchor),
            dividerView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dividerView.widthAnchor.constraint(equalToConstant: 0.5),
            dividerView.heightAnchor.constraint(equalToConstant: 14),

            menuButton.leadingAnchor.constraint(equalTo: dividerView.trailingAnchor),
            menuButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            menuButton.topAnchor.constraint(equalTo: topAnchor),
            menuButton.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        updateChromeColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChromeColors()
    }

    private func updateRedactingState() {
        if isRedacting {
            primaryButton.image = nil
            primaryButton.toolTip = "正在自动打码…"
        } else if hasAutoRedaction {
            let symbol = isAutoRedactSuppressed ? "eye" : "eye.slash"
            let description = isAutoRedactSuppressed ? "恢复自动打码" : "取消自动打码"
            primaryButton.image = NSImage(
                systemSymbolName: symbol,
                accessibilityDescription: description
            )
            primaryButton.toolTip = description
        } else {
            primaryButton.image = NSImage(
                systemSymbolName: "wand.and.sparkles",
                accessibilityDescription: "一键 AI 深度打码（自动复用已识别文字）"
            )
            primaryButton.toolTip = "一键 AI 深度打码 (D)"
        }
        spinner.isHidden = !isRedacting
        if isRedacting {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
        updateChromeColors()
    }

    private func updateChromeColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fillAlpha: CGFloat = isRedacting ? 0.16 : 0.10
            layer?.backgroundColor = BlinkColor.aiIndigo.withAlphaComponent(fillAlpha).cgColor
            layer?.borderColor = BlinkColor.aiIndigo.withAlphaComponent(isRedacting ? 0.42 : 0.26).cgColor
            dividerView.layer?.backgroundColor = BlinkColor.aiIndigo.withAlphaComponent(0.24).cgColor
        }
    }
}

@MainActor
private final class SplitSegmentButton: NSButton {
    private let onClick: () -> Void
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { updateHighlight() }
    }
    private var isPressed = false {
        didSet { updateHighlight() }
    }

    init(
        symbolName: String,
        pointSize: CGFloat,
        weight: NSFont.Weight,
        tooltip: String,
        onClick: @escaping () -> Void
    ) {
        self.onClick = onClick
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        toolTip = tooltip
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)
        imagePosition = .imageOnly
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        contentTintColor = BlinkColor.aiIndigo
        target = self
        action = #selector(handleClick)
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

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        super.mouseDown(with: event)
        isPressed = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        contentTintColor = BlinkColor.aiIndigo
        updateHighlight()
    }

    private func updateHighlight() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isPressed {
                layer?.backgroundColor = BlinkColor.aiIndigo.withAlphaComponent(0.20).cgColor
            } else if isHovered {
                layer?.backgroundColor = BlinkColor.aiIndigo.withAlphaComponent(0.12).cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }

    @objc private func handleClick() {
        onClick()
    }
}

// MARK: - 主强调「✓ 完成」胶囊按钮（58 × 30pt, R15）

@MainActor
private final class FinishActionPillButton: NSButton {
    private let onClick: () -> Void
    private let overlayLayer = CALayer()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { updateAppearance() }
    }
    private var isPressed = false {
        didSet { updateAppearance() }
    }

    init(tooltip: String, onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)

        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = BlinkRadius.toolbarItem
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        toolTip = tooltip
        title = ""

        overlayLayer.cornerRadius = BlinkRadius.toolbarItem
        overlayLayer.cornerCurve = .continuous
        layer?.addSublayer(overlayLayer)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false

        let checkView = NSImageView()
        checkView.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11.5, weight: .bold))
        checkView.contentTintColor = .white

        let textLabel = NSTextField(labelWithString: "完成")
        textLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        textLabel.textColor = .white

        stack.addArrangedSubview(checkView)
        stack.addArrangedSubview(textLabel)
        addSubview(stack)

        target = self
        action = #selector(handleClick)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 58),
            heightAnchor.constraint(equalToConstant: 30),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlayLayer.frame = bounds
        CATransaction.commit()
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

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        super.mouseDown(with: event)
        isPressed = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            if isPressed {
                overlayLayer.backgroundColor = NSColor.black.withAlphaComponent(0.12).cgColor
            } else if isHovered {
                overlayLayer.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            } else {
                overlayLayer.backgroundColor = NSColor.clear.cgColor
            }
        }
    }

    @objc private func handleClick() {
        onClick()
    }
}

// MARK: - 二级条：三合一打码样式胶囊按钮（高 26pt, R13）

@MainActor
private final class RedactionModePillButton: NSButton {
    private let onClick: () -> Void
    private let iconView = NSImageView()
    private let textLabel = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { updateAppearance() }
    }

    var isSelectedMode: Bool = false {
        didSet { updateAppearance() }
    }

    init(symbolName: String, title: String, onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)

        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = BlinkRadius.secondaryItem
        layer?.cornerCurve = .continuous
        self.title = ""
        toolTip = title

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false

        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))

        textLabel.stringValue = title
        textLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)

        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(textLabel)
        addSubview(stack)

        target = self
        action = #selector(handleClick)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        updateAppearance()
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
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelectedMode {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.20).cgColor
                iconView.contentTintColor = .controlAccentColor
                textLabel.textColor = .controlAccentColor
            } else if isHovered {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
                iconView.contentTintColor = .labelColor
                textLabel.textColor = .labelColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                iconView.contentTintColor = .secondaryLabelColor
                textLabel.textColor = .secondaryLabelColor
            }
        }
    }

    @objc private func handleClick() {
        onClick()
    }
}

// MARK: - 二级条：8 色双层白环圆点选择器（22 × 22pt）

@MainActor
private final class ColorSwatchButton: NSButton {
    private let swatchColor: RGBAColor
    private let onClick: () -> Void
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { needsDisplay = true }
    }

    var isSelectedSwatch: Bool = false {
        didSet { needsDisplay = true }
    }

    init(color: RGBAColor, onClick: @escaping () -> Void) {
        self.swatchColor = color
        self.onClick = onClick
        super.init(frame: .zero)
        isBordered = false
        title = ""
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

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)

        if isSelectedSwatch {
            // 选中态：中心 13×13pt 色圆 + 1.5pt 纯白内环 + 1.5pt 系统强调色外环（总外径 19×19pt）。
            let outerRingRect = CGRect(x: center.x - 8.75, y: center.y - 8.75, width: 17.5, height: 17.5)
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: outerRingRect)

            let whiteRingRect = CGRect(x: center.x - 7.25, y: center.y - 7.25, width: 14.5, height: 14.5)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: whiteRingRect)

            let innerDotRect = CGRect(x: center.x - 6.5, y: center.y - 6.5, width: 13, height: 13)
            ctx.setFillColor(swatchColor.cgColor)
            ctx.fillEllipse(in: innerDotRect)
        } else {
            // 未选中态：中心 14×14pt 实心色圆 + 0.8pt 对比细边（白色块采用暗描边）。
            let dotSize: CGFloat = isHovered ? 15 : 14
            let circleRect = CGRect(
                x: center.x - dotSize * 0.5,
                y: center.y - dotSize * 0.5,
                width: dotSize,
                height: dotSize
            )
            ctx.setFillColor(swatchColor.cgColor)
            ctx.fillEllipse(in: circleRect)

            let isVeryBright = swatchColor.relativeLuminance > 0.88
            let borderColor: NSColor = isVeryBright
                ? NSColor.black.withAlphaComponent(0.25)
                : NSColor.white.withAlphaComponent(0.35)
            ctx.setStrokeColor(borderColor.cgColor)
            ctx.setLineWidth(0.8)
            ctx.strokeEllipse(in: circleRect.insetBy(dx: 0.4, dy: 0.4))
        }
    }

    @objc private func handleClick() {
        onClick()
    }
}

// MARK: - 二级条：可视化实心线宽圆点按钮（26 × 26pt, R13）

@MainActor
private final class StrokeDotButton: NSButton {
    private let dotDiameter: CGFloat
    private let onClick: () -> Void
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { needsDisplay = true }
    }

    var isSelectedOption: Bool = false {
        didSet { needsDisplay = true }
    }

    init(dotDiameter: CGFloat, tooltip: String, onClick: @escaping () -> Void) {
        self.dotDiameter = dotDiameter
        self.onClick = onClick
        super.init(frame: .zero)
        isBordered = false
        title = ""
        toolTip = tooltip
        target = self
        action = #selector(handleClick)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 26),
            heightAnchor.constraint(equalToConstant: 26),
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

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        if isSelectedOption {
            ctx.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor)
            ctx.fillEllipse(in: bounds)
        } else if isHovered {
            ctx.setFillColor(NSColor.labelColor.withAlphaComponent(0.08).cgColor)
            ctx.fillEllipse(in: bounds)
        }

        let dotRect = CGRect(
            x: bounds.midX - dotDiameter * 0.5,
            y: bounds.midY - dotDiameter * 0.5,
            width: dotDiameter,
            height: dotDiameter
        )
        let dotColor: NSColor = isSelectedOption
            ? .controlAccentColor
            : NSColor.labelColor.withAlphaComponent(0.80)
        ctx.setFillColor(dotColor.cgColor)
        ctx.fillEllipse(in: dotRect)
    }

    @objc private func handleClick() {
        onClick()
    }
}

// MARK: - 二级条：可视化字号阶梯 "Aa" 按钮（28 × 26pt, R13）

@MainActor
private final class FontSizeStepButton: NSButton {
    private let onClick: () -> Void
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { updateAppearance() }
    }

    var isSelectedOption: Bool = false {
        didSet { updateAppearance() }
    }

    init(previewFontSize: CGFloat, tooltip: String, onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = BlinkRadius.secondaryItem
        layer?.cornerCurve = .continuous
        title = "Aa"
        toolTip = tooltip
        font = NSFont.systemFont(ofSize: previewFontSize, weight: .semibold)
        alignment = .center
        target = self
        action = #selector(handleClick)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 28),
            heightAnchor.constraint(equalToConstant: 26),
        ])
        updateAppearance()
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
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelectedOption {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
                contentTintColor = .controlAccentColor
            } else if isHovered {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
                contentTintColor = .labelColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                contentTintColor = .secondaryLabelColor
            }
        }
    }

    @objc private func handleClick() {
        onClick()
    }
}
