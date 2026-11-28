import AppKit
import QuartzCore

/// 供 `ui-design.md` 蓝图与跨模块引用的别名。
public typealias GlassPillHostView = GlassPillContainer

/// 纯 AppKit 原生 Liquid Glass 悬浮胶囊容器：
/// - 外层透明宿主（`masksToBounds = false`）承载柔和外投影与精确胶囊 `shadowPath`，避免阴影被裁切。
/// - 内层正常模式使用原生 `NSGlassEffectView`，业务子树统一挂载至 `glassView.contentView`。
/// - 系统开启「降低透明度」时自动切换至实色背景 + `1.0pt` 细描边兜底，并实时监听无障碍设置变更。
@MainActor
public final class GlassPillContainer: NSView {
    /// 底层系统原生玻璃视图（请通过容器的 `contentView` 属性挂载子视图，避免直接调用 `addSubview`）。
    public let glassView = NSGlassEffectView()

    /// 降低透明度时的不透明兜底表面。
    private let fallbackSurface = NSView()

    /// 当前是否处于交互式玻璃模式（`true` 用于工具栏/缩放条，`false` 用于尺寸/Toast/贴图只读徽章）。
    public let isInteractiveGlass: Bool

    /// 圆角半径；当 `autoCapsuleRadius == true` 时自动按当前高度的一半动态计算。
    public var cornerRadius: CGFloat {
        didSet {
            guard abs(oldValue - cornerRadius) > 0.01 else { return }
            applyCornerRadiusAndShadowPath()
        }
    }

    /// 为 `true` 时在每次布局自动将圆角保持为 `bounds.height * 0.5`。
    public var autoCapsuleRadius: Bool {
        didSet {
            guard oldValue != autoCapsuleRadius else { return }
            applyCornerRadiusAndShadowPath()
        }
    }

    /// 外层投影层级（默认 `L3 · floatingPill`）。
    public var shadowLevel: BlinkShadow {
        didSet {
            guard oldValue != shadowLevel else { return }
            applyShadow()
        }
    }

    /// 是否允许命中鼠标事件（只读徽章设为 `false` 以完全透传点击）。
    public var allowsHitTesting: Bool = true

    /// 可选玻璃着色微调。
    public var tintColor: NSColor? {
        get { glassView.tintColor }
        set { glassView.tintColor = newValue }
    }

    /// 业务内容视图：正常态挂载至 `glassView.contentView`，降低透明度时自动迁移至 `fallbackSurface`。
    public var contentView: NSView? {
        didSet {
            guard oldValue !== contentView else { return }
            detachContentView(oldValue)
            mountContentView()
        }
    }

    /// 当前是否正处于「降低透明度」兜底渲染模式。
    public private(set) var isUsingReducedTransparencyFallback: Bool = false

    /// 降低透明度模式切换时的回调，便于只读徽章在深色实底兜底时同步调整文字对比色。
    public var onReducedTransparencyChanged: ((Bool) -> Void)?

    private var fallbackContentConstraints: [NSLayoutConstraint] = []
    nonisolated(unsafe) private var accessibilityObserver: (any NSObjectProtocol)?

    public init(
        cornerRadius: CGFloat = 0,
        autoCapsule: Bool = false,
        style: NSGlassEffectView.Style = .regular,
        interactive: Bool = true,
        shadowLevel: BlinkShadow = .floatingPill,
        contentView: NSView? = nil
    ) {
        self.cornerRadius = cornerRadius
        self.autoCapsuleRadius = autoCapsule
        self.isInteractiveGlass = interactive
        self.shadowLevel = shadowLevel
        super.init(frame: .zero)

        wantsLayer = true
        layer?.masksToBounds = false

        setupSurfaces(style: style)
        observeAccessibilityDisplayOptions()

        self.contentView = contentView
        applyGlassOrFallbackAppearance(notify: false)
        applyShadow()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let observer = accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        allowsHitTesting ? super.hitTest(point) : nil
    }

    public override func layout() {
        super.layout()
        applyCornerRadiusAndShadowPath()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyShadow()
        updateFallbackLayerColors()
    }

    // MARK: - 内部初始化与状态同步

    private func setupSurfaces(style: NSGlassEffectView.Style) {
        glassView.style = style
        glassView.cornerRadius = cornerRadius
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            glassView.effectIsInteractive = isInteractiveGlass
        }
        #endif
        glassView.translatesAutoresizingMaskIntoConstraints = false

        fallbackSurface.wantsLayer = true
        fallbackSurface.layer?.cornerCurve = .continuous
        fallbackSurface.layer?.cornerRadius = cornerRadius
        fallbackSurface.layer?.masksToBounds = true
        fallbackSurface.layer?.borderWidth = 1.0
        fallbackSurface.translatesAutoresizingMaskIntoConstraints = false
        fallbackSurface.isHidden = true

        addSubview(fallbackSurface)
        addSubview(glassView)

        NSLayoutConstraint.activate([
            glassView.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassView.trailingAnchor.constraint(equalTo: trailingAnchor),
            glassView.topAnchor.constraint(equalTo: topAnchor),
            glassView.bottomAnchor.constraint(equalTo: bottomAnchor),

            fallbackSurface.leadingAnchor.constraint(equalTo: leadingAnchor),
            fallbackSurface.trailingAnchor.constraint(equalTo: trailingAnchor),
            fallbackSurface.topAnchor.constraint(equalTo: topAnchor),
            fallbackSurface.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func observeAccessibilityDisplayOptions() {
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyGlassOrFallbackAppearance(notify: true)
            }
        }
    }

    private func applyGlassOrFallbackAppearance(notify: Bool) {
        let shouldReduce = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let changed = (shouldReduce != isUsingReducedTransparencyFallback)
        isUsingReducedTransparencyFallback = shouldReduce

        glassView.isHidden = shouldReduce
        fallbackSurface.isHidden = !shouldReduce
        updateFallbackLayerColors()
        mountContentView()
        applyCornerRadiusAndShadowPath()

        if notify, changed {
            onReducedTransparencyChanged?(shouldReduce)
        }
    }

    private func detachContentView(_ view: NSView?) {
        guard let view else { return }
        NSLayoutConstraint.deactivate(fallbackContentConstraints)
        fallbackContentConstraints.removeAll()
        if glassView.contentView === view {
            glassView.contentView = nil
        }
        if view.superview === fallbackSurface {
            view.removeFromSuperview()
        }
    }

    private func mountContentView() {
        guard let contentView else { return }
        contentView.translatesAutoresizingMaskIntoConstraints = false

        if isUsingReducedTransparencyFallback {
            if glassView.contentView === contentView {
                glassView.contentView = nil
            }
            if contentView.superview !== fallbackSurface {
                contentView.removeFromSuperview()
                fallbackSurface.addSubview(contentView)
                NSLayoutConstraint.deactivate(fallbackContentConstraints)
                fallbackContentConstraints = [
                    contentView.leadingAnchor.constraint(equalTo: fallbackSurface.leadingAnchor),
                    contentView.trailingAnchor.constraint(equalTo: fallbackSurface.trailingAnchor),
                    contentView.topAnchor.constraint(equalTo: fallbackSurface.topAnchor),
                    contentView.bottomAnchor.constraint(equalTo: fallbackSurface.bottomAnchor),
                ]
                NSLayoutConstraint.activate(fallbackContentConstraints)
            }
        } else {
            NSLayoutConstraint.deactivate(fallbackContentConstraints)
            fallbackContentConstraints.removeAll()
            if contentView.superview === fallbackSurface {
                contentView.removeFromSuperview()
            }
            if glassView.contentView !== contentView {
                glassView.contentView = contentView
            }
        }
    }

    private func applyShadow() {
        shadowLevel.apply(to: layer, appearance: effectiveAppearance, isFlipped: isFlipped)
        applyCornerRadiusAndShadowPath()
    }

    private func updateFallbackLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isInteractiveGlass {
                fallbackSurface.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
                fallbackSurface.layer?.borderColor = NSColor.separatorColor.cgColor
            } else {
                fallbackSurface.layer?.backgroundColor = BlinkColor.reducedTransparencyReadOnlyBg.cgColor
                fallbackSurface.layer?.borderColor = BlinkColor.reducedTransparencyReadOnlyBorder.cgColor
            }
        }
    }

    private func applyCornerRadiusAndShadowPath() {
        let rawRadius = autoCapsuleRadius ? BlinkRadius.pill(forHeight: bounds.height) : cornerRadius
        let maxAllowed = min(bounds.width, bounds.height) * 0.5
        let effectiveRadius = maxAllowed > 0 ? min(rawRadius, maxAllowed) : rawRadius

        glassView.cornerRadius = effectiveRadius
        fallbackSurface.layer?.cornerRadius = effectiveRadius

        if shadowLevel != .none, shadowLevel != .card, bounds.width > 0, bounds.height > 0 {
            let clamped = max(0, min(effectiveRadius, maxAllowed))
            layer?.shadowPath = CGPath(
                roundedRect: bounds,
                cornerWidth: clamped,
                cornerHeight: clamped,
                transform: nil
            )
        } else {
            layer?.shadowPath = nil
        }
    }
}
