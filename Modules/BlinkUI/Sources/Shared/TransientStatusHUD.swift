import AppKit
import QuartzCore

/// 独立于截屏遮罩生命周期的顶部居中 Liquid Glass 轻量反馈胶囊（不抢焦点、不拦截点击，供直达 OCR / 快速保存 / 全屏截图退出后提示）。
@MainActor
public final class TransientStatusHUD {
    public enum Tone: Sendable, Equatable {
        case neutral
        case success
        case warning
    }

    public static let shared = TransientStatusHUD()

    private static let pillHeight: CGFloat = 32
    private static let shadowBleedInsets = NSEdgeInsets(top: 16, left: 20, bottom: 24, right: 20)

    private let panel: NSPanel
    private let container = GlassPillContainer(
        cornerRadius: BlinkRadius.pill(forHeight: 32),
        style: .regular,
        interactive: false,
        shadowLevel: .floatingPill
    )
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")

    private var dismissWorkItem: DispatchWorkItem?
    private var generation: UInt64 = 0

    private init() {
        let hudPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 72),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hudPanel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        hudPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hudPanel.animationBehavior = .none
        hudPanel.isOpaque = false
        hudPanel.backgroundColor = .clear
        hudPanel.hasShadow = false
        hudPanel.hidesOnDeactivate = false
        hudPanel.isReleasedWhenClosed = false
        hudPanel.ignoresMouseEvents = true
        self.panel = hudPanel

        buildUI()
    }

    /// 在指定屏幕（默认鼠标所在屏或主屏）顶部正中展示短暂状态反馈。
    public func show(
        _ message: String,
        tone: Tone = .success,
        onScreenFrame screenFrame: NSRect? = nil,
        duration: TimeInterval = 2.0
    ) {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        generation &+= 1
        let expectedGen = generation

        label.stringValue = message
        configureIcon(for: tone)
        layoutAndPosition(screenFrame: screenFrame)

        let wasHidden = !panel.isVisible
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        } else {
            if wasHidden {
                panel.alphaValue = 0.0
            }
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1.0
            }
        }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.generation == expectedGen else { return }
            self.hide()
        }
        dismissWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: workItem)
    }

    public func hide() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        guard panel.isVisible else { return }

        generation &+= 1
        let expectedGen = generation

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.alphaValue = 0.0
            panel.orderOut(nil)
            return
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0.0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGen else { return }
                self.panel.orderOut(nil)
            }
        }
    }

    // MARK: - 布局与外观

    private func buildUI() {
        container.translatesAutoresizingMaskIntoConstraints = false
        container.allowsHitTesting = false

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 13, bottom: 5, right: 13)
        stack.translatesAutoresizingMaskIntoConstraints = false

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),
        ])

        label.font = BlinkTypography.captionMedium
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        updateLabelColor(reducedTransparency: container.isUsingReducedTransparencyFallback)

        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(label)
        container.contentView = stack
        container.onReducedTransparencyChanged = { [weak self] reduced in
            self?.updateLabelColor(reducedTransparency: reduced)
        }

        NSLayoutConstraint.activate([
            container.heightAnchor.constraint(equalToConstant: Self.pillHeight),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
        ])

        let wrapper = NSView()
        wrapper.wantsLayer = true
        wrapper.layer?.masksToBounds = false
        wrapper.addSubview(container)

        let insets = Self.shadowBleedInsets
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: insets.left),
            container.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -insets.right),
            container.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: insets.top),
            container.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -insets.bottom),
        ])
        panel.contentView = wrapper
    }

    private func layoutAndPosition(screenFrame: NSRect?) {
        panel.contentView?.layoutSubtreeIfNeeded()
        let contentSize = container.fittingSize
        let insets = Self.shadowBleedInsets
        let visibleWidth = ceil(max(contentSize.width, 96))
        let visibleHeight = Self.pillHeight
        panel.setContentSize(NSSize(
            width: visibleWidth + insets.left + insets.right,
            height: visibleHeight + insets.top + insets.bottom
        ))

        let resolvedScreen: NSScreen?
        if let screenFrame {
            resolvedScreen = NSScreen.screens.first {
                abs($0.frame.minX - screenFrame.minX) < 2 && abs($0.frame.minY - screenFrame.minY) < 2
            }
        } else {
            let mouse = NSEvent.mouseLocation
            resolvedScreen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
        }

        let anchorFrame = screenFrame ?? resolvedScreen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visibleTopY: CGFloat = if let resolvedScreen {
            resolvedScreen.visibleFrame.maxY - 14
        } else {
            anchorFrame.maxY - 48
        }

        let visibleX = anchorFrame.midX - visibleWidth * 0.5
        let visibleY = visibleTopY - visibleHeight
        panel.setFrameOrigin(NSPoint(
            x: floor(visibleX - insets.left),
            y: floor(visibleY - insets.bottom)
        ))
    }

    private func configureIcon(for tone: Tone) {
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
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        iconView.contentTintColor = tintColor
    }

    private func updateLabelColor(reducedTransparency: Bool) {
        label.textColor = reducedTransparency ? .white : .labelColor
    }
}
