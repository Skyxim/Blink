import AppKit
import QuartzCore

// MARK: - 全局圆角令牌

/// Blink 全模块统一的圆角体系，所有非胶囊矩形均应搭配 `.continuous` 连续曲率圆角。
public enum BlinkRadius {
    /// 胶囊圆角：严格等于高度的一半（如 42pt → R21、34pt → R17、30pt → R15、24pt → R12）。
    public static func pill(forHeight height: CGFloat) -> CGFloat {
        height * 0.5
    }

    /// 主工具栏内部按钮与胶囊（外高 42pt 减上下内边距 6pt = 高 30pt；R21 - 6pt = R15 严格同心）。
    public static let toolbarItem: CGFloat = 15
    /// 二级属性条内部模式按钮（外高 34pt 减上下内边距 4pt = 高 26pt；R17 - 4pt = R13 严格同心）。
    public static let secondaryItem: CGFloat = 13
    /// 像素放大镜外框、设置页分组卡片、权限引导卡片。
    public static let cardLarge: CGFloat = 14
    /// 辅助窗口右侧栏分区卡片、设置顶部状态摘要横幅。
    public static let cardMedium: CGFloat = 12
    /// 临时 AI 指令输入浮层、建议列表单项卡片。
    public static let popover: CGFloat = 10
    /// 侧栏导航选中行、多行文本编辑框、内联告警横幅。
    public static let control: CGFloat = 8
    /// 侧栏图标徽章、敏感类别徽章、贴图窗口外框。
    public static let badge: CGFloat = 6
    /// 放大镜 14×14pt 实时取色预览色块。
    public static let swatch: CGFloat = 4
}

// MARK: - 全局阴影层级令牌

/// Blink 四级浮起投影体系（自动区分浅/深色外观不透明度，并校准 flipped 视图垂直偏移方向）。
public enum BlinkShadow: Sendable, Equatable {
    /// 无外投影。
    case none
    /// L1 · 卡片（无外投影，依赖 0.5pt 内描边区分边界）。
    case card
    /// L2 · 辅助窗口画布内截图原图边界。
    case canvas
    /// L3 · 悬浮工具栏主条、二级条、Toast、尺寸与缩放胶囊。
    case floatingPill
    /// L4 · 像素放大镜、浮动贴图窗口。
    case loupe

    /// 浅色外观下的阴影不透明度。
    public var lightOpacity: Float {
        switch self {
        case .none, .card: 0
        case .canvas: 0.16
        case .floatingPill: 0.22
        case .loupe: 0.36
        }
    }

    /// 深色外观下的阴影不透明度。
    public var darkOpacity: Float {
        switch self {
        case .none, .card: 0
        case .canvas: 0.42
        case .floatingPill: 0.38
        case .loupe: 0.50
        }
    }

    /// 阴影模糊半径。
    public var radius: CGFloat {
        switch self {
        case .none, .card: 0
        case .canvas: 18
        case .floatingPill: 16
        case .loupe: 20
        }
    }

    /// 标准 AppKit（左下原点）下的向下投影偏移量。
    public var offset: CGSize {
        switch self {
        case .none, .card: .zero
        case .canvas: CGSize(width: 0, height: -6)
        case .floatingPill: CGSize(width: 0, height: -5)
        case .loupe: CGSize(width: 0, height: -8)
        }
    }

    /// 判断给定外观是否为深色模式。
    public static func isDarkAppearance(_ appearance: NSAppearance?) -> Bool {
        let effective = appearance ?? NSApp?.effectiveAppearance
        return effective?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// 返回当前外观对应的阴影不透明度。
    public func opacity(for appearance: NSAppearance?) -> Float {
        Self.isDarkAppearance(appearance) ? darkOpacity : lightOpacity
    }

    /// 将当前阴影层级应用到指定 `CALayer`（自动适配 flipped 坐标系确保投影始终视觉向下）。
    public func apply(
        to layer: CALayer?,
        appearance: NSAppearance? = nil,
        isFlipped: Bool = false
    ) {
        guard let layer else { return }
        let resolvedOpacity = opacity(for: appearance)
        guard resolvedOpacity > 0 else {
            layer.shadowOpacity = 0
            layer.shadowRadius = 0
            layer.shadowOffset = .zero
            layer.shadowColor = nil
            return
        }

        let geometryFlipped = isFlipped || layer.isGeometryFlipped
        let adjustedOffset = CGSize(
            width: offset.width,
            height: geometryFlipped ? abs(offset.height) : -abs(offset.height)
        )
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = resolvedOpacity
        layer.shadowRadius = radius
        layer.shadowOffset = adjustedOffset
    }
}

// MARK: - 全局语义配色令牌（纯 AppKit 动态自适应）

/// Blink 全模块语义配色令牌，内置浅色/深色外观动态解析，可直接用于 AppKit 或由 SwiftUI 通过 `Color(nsColor:)` 复用。
public enum BlinkColor {
    /// 主强调色：工具栏「完成」主按钮、激活态文字与描边、表单主操作。
    public static var accent: NSColor { .controlAccentColor }

    /// Snipaste 风格截屏主题青蓝（Light `#1296F5` / Dark `#29B6F6`，用于识别框、选区边框、精密锚点与十字参考线）。
    public static let captureAccent = dynamic(
        name: "Blink.captureAccent",
        light: srgb(0x12, 0x96, 0xF5),
        dark: srgb(0x29, 0xB6, 0xF6)
    )

    /// 窗口/AX 识别框主描边（Snipaste 经典清透青蓝）。
    public static let snapStroke = captureAccent

    /// 识别框与选区外缘极细暗衬，确保浅蓝或纯白背景下边界依然锐利可辨。
    public static let snapOuterContrast = NSColor.black.withAlphaComponent(0.32)

    /// 识别框内部零蒙层填充，完整保留原图通透像素。
    public static let snapFill = NSColor.clear

    /// 全屏精密十字定位参考线颜色（半透明主题青蓝，辅助对齐窗口与文字边缘）。
    public static let crosshairGuide = dynamic(
        name: "Blink.crosshairGuide",
        light: srgb(0x12, 0x96, 0xF5, alpha: 0.45),
        dark: srgb(0x29, 0xB6, 0xF6, alpha: 0.48)
    )

    /// AI 语义靛紫（Light `#5E5CE6` / Dark `#7D7AFF`，仅克制点缀使用）。
    public static let aiIndigo = dynamic(
        name: "Blink.aiIndigo",
        light: srgb(0x5E, 0x5C, 0xE6),
        dark: srgb(0x7D, 0x7A, 0xFF)
    )

    /// 就绪绿（Light `#28CD41` / Dark `#32D74B`）。
    public static let readyGreen = dynamic(
        name: "Blink.readyGreen",
        light: srgb(0x28, 0xCD, 0x41),
        dark: srgb(0x32, 0xD7, 0x4B)
    )

    /// 静谧信息蓝前景（Light `#007AFF` / Dark `#0A84FF`）。
    public static let infoCalm = dynamic(
        name: "Blink.infoCalm",
        light: srgb(0x00, 0x7A, 0xFF),
        dark: srgb(0x0A, 0x84, 0xFF)
    )

    /// 静谧信息蓝浅底（Light `0.08` / Dark `0.14`）。
    public static let infoCalmBackground = dynamic(
        name: "Blink.infoCalmBackground",
        light: srgb(0x00, 0x7A, 0xFF, alpha: 0.08),
        dark: srgb(0x0A, 0x84, 0xFF, alpha: 0.14)
    )

    /// 警示琥珀色前景（Light `#FF9500` / Dark `#FF9F0A`）。
    public static let warnAmber = dynamic(
        name: "Blink.warnAmber",
        light: srgb(0xFF, 0x95, 0x00),
        dark: srgb(0xFF, 0x9F, 0x0A)
    )

    /// 警示琥珀色浅底（Light `0.10` / Dark `0.16`）。
    public static let warnAmberBackground = dynamic(
        name: "Blink.warnAmberBackground",
        light: srgb(0xFF, 0x95, 0x00, alpha: 0.10),
        dark: srgb(0xFF, 0x9F, 0x0A, alpha: 0.16)
    )

    /// 危险红（Light `#FF3B30` / Dark `#FF453A`）。
    public static let dangerRed = dynamic(
        name: "Blink.dangerRed",
        light: srgb(0xFF, 0x3B, 0x30),
        dark: srgb(0xFF, 0x45, 0x3A)
    )

    /// 辅助窗口画布中性工作台底色（Light `#ECEEF2` / Dark `#16171A`）。
    public static let workbenchBg = dynamic(
        name: "Blink.workbenchBg",
        light: srgb(0xEC, 0xEE, 0xF2),
        dark: srgb(0x16, 0x17, 0x1A)
    )

    /// 设置页与辅助侧栏内的圆角分组卡片底色（Light `#FFFFFF 0.82` / Dark `#FFFFFF 0.05`）。
    public static let cardSurface = dynamic(
        name: "Blink.cardSurface",
        light: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.82),
        dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.05)
    )

    /// L1 卡片 0.5pt 内描边色（Light `black 0.07` / Dark `white 0.10`）。
    public static let cardBorder = dynamic(
        name: "Blink.cardBorder",
        light: NSColor.black.withAlphaComponent(0.07),
        dark: NSColor.white.withAlphaComponent(0.10)
    )

    /// L2 画布原图 0.5pt 细边框色。
    public static var canvasBorder: NSColor {
        NSColor.separatorColor.withAlphaComponent(0.45)
    }

    /// 全屏定格遮罩暗化层底色（参考 Snipaste 聚光对比度 `0.42`）。
    public static let dimMask = NSColor.black.withAlphaComponent(0.42)

    /// 截屏尺寸读数紧凑深色标签底色与描边。
    public static let dimensionBadgeBg = NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 0.88)
    public static let dimensionBadgeBorder = NSColor.white.withAlphaComponent(0.16)

    /// 像素放大镜底部高对比信息底座底色。
    public static let loupeInfoBackground = NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 0.92)

    /// 只读悬浮徽章在「降低透明度」模式下的深色实底回退。
    public static let reducedTransparencyReadOnlyBg = NSColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 0.96)

    /// 只读悬浮徽章在「降低透明度」模式下的高光描边。
    public static let reducedTransparencyReadOnlyBorder = NSColor.white.withAlphaComponent(0.22)

    /// 透明图像棋盘格主格颜色（Light `#FFFFFF` / Dark `#1F2024`）。
    public static let checkerboardPrimary = dynamic(
        name: "Blink.checkerboardPrimary",
        light: srgb(0xFF, 0xFF, 0xFF),
        dark: srgb(0x1F, 0x20, 0x24)
    )

    /// 透明图像棋盘格次格颜色（Light `#F3F4F6` / Dark `#26282D`）。
    public static let checkerboardSecondary = dynamic(
        name: "Blink.checkerboardSecondary",
        light: srgb(0xF3, 0xF4, 0xF6),
        dark: srgb(0x26, 0x28, 0x2D)
    )

    private static func srgb(_ r: Int, _ g: Int, _ b: Int, alpha: CGFloat = 1.0) -> NSColor {
        NSColor(
            srgbRed: CGFloat(r) / 255.0,
            green: CGFloat(g) / 255.0,
            blue: CGFloat(b) / 255.0,
            alpha: alpha
        )
    }

    private static func dynamic(name: String, light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: NSColor.Name(name)) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }
}

// MARK: - 全局排版阶梯令牌（纯 AppKit NSFont）

/// Blink 统一字号与字重阶梯；动态读数强制采用等宽数字字体杜绝拖拽跳动。
public enum BlinkTypography {
    /// 页面大标题（18pt Semibold）。
    public static let pageTitle = NSFont.systemFont(ofSize: 18, weight: .semibold)
    /// 卡片分组标题（13pt Semibold）。
    public static let cardTitle = NSFont.systemFont(ofSize: 13, weight: .semibold)
    /// 标准控件正文（13pt Regular）。
    public static let body = NSFont.systemFont(ofSize: 13, weight: .regular)
    /// 紧凑列表标题与工具栏动作文案（12.5pt Medium）。
    public static let compactTitle = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    /// 辅助说明与 Toast 状态文本（11.5pt Regular）。
    public static let caption = NSFont.systemFont(ofSize: 11.5, weight: .regular)
    /// 辅助强调文本（11.5pt Medium）。
    public static let captionMedium = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    /// 微型胶囊标签（10.5pt Semibold）。
    public static let microBadge = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    /// 动态数值读数（11.5pt Medium 等宽数字）。
    public static let numericReadout = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
    /// 强调型动态数值读数（11.5pt Semibold 等宽数字，如选区尺寸与贴图缩放徽章）。
    public static let numericReadoutSemibold = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
    /// 放大镜色值与规则代码（11.5pt Semibold 等宽字体）。
    public static let codeValue = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)
    /// OCR 文本校对编辑器（12pt Regular 等宽字体）。
    public static let codeEditor = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
}
