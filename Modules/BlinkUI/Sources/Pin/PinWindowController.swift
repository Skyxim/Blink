import AppKit
import CoreGraphics
import BlinkCanvas
import BlinkCore
import QuartzCore

/// 纯 AppKit 无边框浮动贴图窗口控制器：支持拖动、滚轮缩放、⌘+滚轮调透明度、双击关闭与右键菜单。
@MainActor
public final class PinWindowController: NSWindowController, NSWindowDelegate {
    private let captureDocument: CaptureDocument?
    private let standaloneImage: CGImage?
    private let renderer: DocumentRenderer
    private let exporter: DocumentExporter
    private let settingsStore: UserDefaultsSettingsStore

    private let pinView: PinContentView
    private let baseLogicalSize: NSSize
    private var currentZoom: CGFloat = 1.0

    public var onEditInAssistant: ((CaptureDocument) -> Void)?
    public var onClose: ((PinWindowController) -> Void)?

    /// 从共享 `CaptureDocument` 创建贴图窗口（支持在辅助窗口中继续编辑同一文档）。
    public init(
        document: CaptureDocument,
        renderer: DocumentRenderer,
        exporter: DocumentExporter,
        settingsStore: UserDefaultsSettingsStore
    ) {
        self.captureDocument = document
        self.standaloneImage = nil
        self.renderer = renderer
        self.exporter = exporter
        self.settingsStore = settingsStore

        let pinImage = exporter.makePinImage(document: document)
        self.baseLogicalSize = Self.initialLogicalSize(for: pinImage.size)
        self.pinView = PinContentView(document: document, standaloneImage: nil, renderer: renderer)

        let initialOrigin = Self.initialOrigin(for: document, size: baseLogicalSize)
        let panel = PinPanel(contentRect: NSRect(origin: initialOrigin, size: baseLogicalSize))
        panel.contentView = pinView
        super.init(window: panel)
        panel.delegate = self
        wireInteractions(on: panel)
    }

    /// 从纯图像（例如系统剪贴板）创建贴图窗口。
    public init(
        image: CGImage,
        renderer: DocumentRenderer,
        exporter: DocumentExporter,
        settingsStore: UserDefaultsSettingsStore
    ) {
        self.captureDocument = nil
        self.standaloneImage = image
        self.renderer = renderer
        self.exporter = exporter
        self.settingsStore = settingsStore

        let scale = max(1.0, NSScreen.main?.backingScaleFactor ?? 2.0)
        let rawSize = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        self.baseLogicalSize = Self.initialLogicalSize(for: rawSize)
        self.pinView = PinContentView(document: nil, standaloneImage: image, renderer: renderer)

        let initialOrigin = Self.centeredOrigin(for: baseLogicalSize)
        let panel = PinPanel(contentRect: NSRect(origin: initialOrigin, size: baseLogicalSize))
        panel.contentView = pinView
        super.init(window: panel)
        panel.delegate = self
        wireInteractions(on: panel)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func present() {
        showWindow(nil)
        window?.orderFrontRegardless()
        window?.invalidateShadow()
    }

    public func refreshContent() {
        pinView.needsDisplay = true
    }

    public func windowWillClose(_ notification: Notification) {
        onClose?(self)
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        pinView.isKeyHighlightActive = true
    }

    public func windowDidResignKey(_ notification: Notification) {
        pinView.isKeyHighlightActive = false
    }

    // MARK: - 交互绑定

    private func wireInteractions(on panel: PinPanel) {
        pinView.onScrollZoom = { [weak self] deltaY in
            self?.adjustZoom(byScrollDelta: deltaY)
        }
        pinView.onScrollOpacity = { [weak self] deltaY in
            self?.adjustOpacity(byScrollDelta: deltaY)
        }
        pinView.onDoubleClick = { [weak self] in
            self?.close()
        }
        pinView.onContextMenuRequest = { [weak self] in
            self?.buildContextMenu()
        }
        panel.onKeyDownEvent = { [weak self] event in
            self?.handleKeyDown(event) ?? false
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 0x35 || (flags == .command && event.keyCode == 0x0D) { // Esc / ⌘W
            close()
            return true
        }
        if flags == .command, event.keyCode == 0x08 { // ⌘C
            copyCurrentImage()
            return true
        }
        if flags == .command, event.keyCode == 0x01 { // ⌘S
            saveCurrentImage()
            return true
        }
        return false
    }

    private func adjustZoom(byScrollDelta deltaY: CGFloat) {
        guard let window, abs(deltaY) > 0.001 else { return }
        let step = 1.0 + (deltaY > 0 ? 0.06 : -0.06)
        let nextZoom = min(max(currentZoom * step, 0.2), 5.0)
        guard abs(nextZoom - currentZoom) > 0.001 else { return }
        currentZoom = nextZoom

        let newSize = NSSize(
            width: max(48, (baseLogicalSize.width * currentZoom).rounded()),
            height: max(48, (baseLogicalSize.height * currentZoom).rounded())
        )
        let oldFrame = window.frame
        let newOrigin = NSPoint(
            x: (oldFrame.midX - newSize.width * 0.5).rounded(),
            y: (oldFrame.midY - newSize.height * 0.5).rounded()
        )
        window.setFrame(NSRect(origin: newOrigin, size: newSize), display: true, animate: false)
        window.invalidateShadow()
        pinView.showTransientBadge("\(Int((currentZoom * 100).rounded()))%")
    }

    private func adjustOpacity(byScrollDelta deltaY: CGFloat) {
        guard let window, abs(deltaY) > 0.001 else { return }
        let delta: CGFloat = deltaY > 0 ? 0.05 : -0.05
        let nextAlpha = min(max(window.alphaValue + delta, 0.15), 1.0)
        window.alphaValue = nextAlpha
        pinView.showTransientBadge("透明度 \(Int((nextAlpha * 100).rounded()))%")
    }

    // MARK: - 右键菜单与动作

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(makeMenuItem(title: "复制图像", action: #selector(handleCopy), keyEquivalent: "c"))
        menu.addItem(makeMenuItem(title: "保存图像…", action: #selector(handleSave), keyEquivalent: "s"))
        menu.addItem(makeMenuItem(title: "在辅助窗口中编辑", action: #selector(handleEditInAssistant)))
        menu.addItem(.separator())
        menu.addItem(makeMenuItem(title: "重置大小与透明度", action: #selector(handleResetTransform)))
        menu.addItem(.separator())
        menu.addItem(makeMenuItem(title: "关闭贴图", action: #selector(handleClose), keyEquivalent: "w"))
        return menu
    }

    private func makeMenuItem(title: String, action: Selector, keyEquivalent: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        return item
    }

    @objc private func handleCopy() {
        copyCurrentImage()
    }

    @objc private func handleSave() {
        saveCurrentImage()
    }

    @objc private func handleEditInAssistant() {
        let targetDocument: CaptureDocument
        if let captureDocument {
            targetDocument = captureDocument
        } else if let standaloneImage {
            targetDocument = BlinkExportHelper.makeSyntheticDocument(from: standaloneImage)
        } else {
            return
        }
        onEditInAssistant?(targetDocument)
    }

    @objc private func handleResetTransform() {
        guard let window else { return }
        currentZoom = 1.0
        window.alphaValue = 1.0
        let oldFrame = window.frame
        let newOrigin = NSPoint(
            x: (oldFrame.midX - baseLogicalSize.width * 0.5).rounded(),
            y: (oldFrame.midY - baseLogicalSize.height * 0.5).rounded()
        )
        window.setFrame(NSRect(origin: newOrigin, size: baseLogicalSize), display: true, animate: false)
        window.invalidateShadow()
        pinView.showTransientBadge("已重置")
    }

    @objc private func handleClose() {
        close()
    }

    private func copyCurrentImage() {
        do {
            if let captureDocument {
                try exporter.copyToPasteboard(document: captureDocument)
            } else if let standaloneImage {
                try exporter.copyToPasteboard(standaloneImage)
            }
            pinView.showTransientBadge("已复制")
        } catch {
            BlinkLog.ui.error("failed to copy pin image: \(error.localizedDescription)")
            pinView.showTransientBadge("复制失败")
        }
    }

    private func saveCurrentImage() {
        let outcome: BlinkSaveOutcome
        if let captureDocument {
            outcome = BlinkExportHelper.saveWithPanel(
                document: captureDocument,
                exporter: exporter,
                settings: settingsStore.settings,
                parentWindow: window
            )
        } else if let standaloneImage {
            outcome = BlinkExportHelper.saveImageWithPanel(
                standaloneImage,
                exporter: exporter,
                settings: settingsStore.settings
            )
        } else {
            return
        }

        switch outcome {
        case .saved:
            pinView.showTransientBadge("已保存")
        case .fallbackToPasteboard:
            pinView.showTransientBadge("保存失败，已复制")
        case .failed:
            pinView.showTransientBadge("保存失败")
        case .cancelled:
            break
        }
    }

    // MARK: - 初始尺寸与位置辅助

    private static func initialLogicalSize(for rawSize: NSSize) -> NSSize {
        let screenVisible = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let maxWidth = max(240, screenVisible.width * 0.85)
        let maxHeight = max(180, screenVisible.height * 0.85)

        var width = max(48, rawSize.width)
        var height = max(48, rawSize.height)
        let ratio = min(1.0, min(maxWidth / width, maxHeight / height))
        width = (width * ratio).rounded()
        height = (height * ratio).rounded()
        return NSSize(width: width, height: height)
    }

    private static func initialOrigin(for document: CaptureDocument, size: NSSize) -> NSPoint {
        let globalRect = document.frame.geometry.toGlobal(document.cropRect)
        let appKitRect = document.frame.geometry.toAppKit(globalRect).rect
        if abs(appKitRect.width - size.width) < 4, abs(appKitRect.height - size.height) < 4 {
            return NSPoint(x: appKitRect.minX.rounded(), y: appKitRect.minY.rounded())
        }
        return centeredOrigin(for: size)
    }

    private static func centeredOrigin(for size: NSSize) -> NSPoint {
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSPoint(
            x: (screenFrame.midX - size.width * 0.5).rounded(),
            y: (screenFrame.midY - size.height * 0.5).rounded()
        )
    }
}

// MARK: - 贴图浮动面板与内容视图

@MainActor
private final class PinPanel: NSPanel {
    var onKeyDownEvent: ((NSEvent) -> Bool)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = true
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if onKeyDownEvent?(event) == true {
            return
        }
        super.keyDown(with: event)
    }
}

@MainActor
private final class PinContentView: NSView {
    private static let frameCornerRadius: CGFloat = BlinkRadius.badge
    private static let badgeHeight: CGFloat = 24

    private let document: CaptureDocument?
    private let standaloneImage: CGImage?
    private let renderer: DocumentRenderer

    private let badgePill = GlassPillContainer(
        cornerRadius: BlinkRadius.pill(forHeight: 24),
        style: .regular,
        interactive: false,
        shadowLevel: .floatingPill
    )
    private let badgeLabel = NSTextField(labelWithString: "")
    private var badgeHideWorkItem: DispatchWorkItem?
    private var badgeGeneration: UInt64 = 0

    var isKeyHighlightActive: Bool = false {
        didSet {
            guard oldValue != isKeyHighlightActive else { return }
            needsDisplay = true
        }
    }

    var onScrollZoom: ((CGFloat) -> Void)?
    var onScrollOpacity: ((CGFloat) -> Void)?
    var onDoubleClick: (() -> Void)?
    var onContextMenuRequest: (() -> NSMenu?)?

    init(document: CaptureDocument?, standaloneImage: CGImage?, renderer: DocumentRenderer) {
        self.document = document
        self.standaloneImage = standaloneImage
        self.renderer = renderer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = Self.frameCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        setupBadge()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    func showTransientBadge(_ text: String) {
        badgeHideWorkItem?.cancel()
        badgeGeneration &+= 1
        let currentGen = badgeGeneration

        badgeLabel.stringValue = text
        badgePill.isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            badgePill.alphaValue = 1.0
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                badgePill.animator().alphaValue = 1.0
            }
        }

        let item = DispatchWorkItem { [weak self] in
            self?.hideTransientBadge(expectedGeneration: currentGen)
        }
        badgeHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
    }

    private func hideTransientBadge(expectedGeneration: UInt64) {
        guard badgeGeneration == expectedGeneration else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            badgePill.alphaValue = 0.0
            badgePill.isHidden = true
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            badgePill.animator().alphaValue = 0.0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.badgeGeneration == expectedGeneration else { return }
                self.badgePill.isHidden = true
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let imageToDraw: CGImage?
        if let document {
            // 读取可观察属性，使得辅助窗口修改同一文档时贴图窗口自动刷新。
            _ = document.cropRect
            _ = document.annotations
            _ = document.redactions
            imageToDraw = renderer.renderExportImage(document: document)
        } else {
            imageToDraw = standaloneImage
        }

        let radius = min(Self.frameCornerRadius, min(bounds.width, bounds.height) * 0.5)
        let clipPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()

        if let imageToDraw {
            ctx.interpolationQuality = .high
            ctx.draw(imageToDraw, in: bounds)
        }
        ctx.restoreGState()

        // 精致双层细边框：外环 1.0pt 柔白高光 + 内环 0.5pt 暗衬，亮暗壁纸上均清晰克制。
        let outerRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let outerRadius = max(0, radius - 0.5)
        let outerPath = CGPath(roundedRect: outerRect, cornerWidth: outerRadius, cornerHeight: outerRadius, transform: nil)
        ctx.addPath(outerPath)
        let outerBorderColor: NSColor = isKeyHighlightActive
            ? NSColor.white.withAlphaComponent(0.42)
            : NSColor.white.withAlphaComponent(0.28)
        ctx.setStrokeColor(outerBorderColor.cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        let innerRect = bounds.insetBy(dx: 1.25, dy: 1.25)
        let innerRadius = max(0, radius - 1.25)
        let innerPath = CGPath(roundedRect: innerRect, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil)
        ctx.addPath(innerPath)
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.setLineWidth(0.5)
        ctx.strokePath()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let deltaY = event.scrollingDeltaY
        guard abs(deltaY) > 0.001 else { return }
        if event.modifierFlags.contains(.command) {
            onScrollOpacity?(deltaY)
        } else {
            onScrollZoom?(deltaY)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onContextMenuRequest?()
    }

    override func layout() {
        super.layout()
        guard !badgePill.isHidden else { return }
        let labelSize = badgeLabel.intrinsicContentSize
        let pillWidth = ceil(labelSize.width) + 20
        let pillHeight = Self.badgeHeight
        badgePill.frame = NSRect(
            x: floor((bounds.width - pillWidth) * 0.5),
            y: 12,
            width: pillWidth,
            height: pillHeight
        )
    }

    private func setupBadge() {
        badgePill.allowsHitTesting = false
        badgePill.isHidden = true
        badgePill.alphaValue = 0.0

        let badgeStack = NSStackView()
        badgeStack.orientation = .horizontal
        badgeStack.alignment = .centerY
        badgeStack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        badgeStack.translatesAutoresizingMaskIntoConstraints = false

        badgeLabel.font = BlinkTypography.numericReadoutSemibold
        badgeLabel.alignment = .center
        badgeLabel.lineBreakMode = .byTruncatingTail
        badgeLabel.maximumNumberOfLines = 1
        updateBadgeLabelColor(reducedTransparency: badgePill.isUsingReducedTransparencyFallback)

        badgeStack.addArrangedSubview(badgeLabel)
        badgePill.contentView = badgeStack
        badgePill.onReducedTransparencyChanged = { [weak self] reduced in
            self?.updateBadgeLabelColor(reducedTransparency: reduced)
        }

        addSubview(badgePill)
    }

    private func updateBadgeLabelColor(reducedTransparency: Bool) {
        badgeLabel.textColor = reducedTransparency ? .white : .labelColor
    }
}
