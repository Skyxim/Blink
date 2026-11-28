import AppKit
import CoreGraphics
import Foundation
import BlinkCore

// MARK: - 颜色采样与格式

/// 像素放大镜颜色展示格式。
public nonisolated enum PixelColorFormat: Sendable, Equatable {
    case hex
    case rgb

    public mutating func toggle() {
        self = (self == .hex) ? .rgb : .hex
    }

    /// 放大镜右侧紧凑格式徽标文案。
    public var badgeTitle: String {
        switch self {
        case .hex: "HEX"
        case .rgb: "RGB"
        }
    }
}

/// 单个像素的 sRGB 颜色采样值。
public nonisolated struct PixelColorSample: Sendable, Equatable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8
    public let a: UInt8

    public var hexString: String {
        String(format: "#%02X%02X%02X", r, g, b)
    }

    public var rgbString: String {
        "rgb(\(r), \(g), \(b))"
    }

    /// 供放大镜有限宽度内展示的紧凑数值字符串（RGB 省去前缀，配合右侧 `RGB` 微标呈现）。
    public func compactDisplayString(as format: PixelColorFormat) -> String {
        switch format {
        case .hex: hexString
        case .rgb: "\(r), \(g), \(b)"
        }
    }

    public func formatted(as format: PixelColorFormat) -> String {
        switch format {
        case .hex: hexString
        case .rgb: rgbString
        }
    }

    public var cgColor: CGColor {
        CGColor(
            srgbRed: CGFloat(r) / 255.0,
            green: CGFloat(g) / 255.0,
            blue: CGFloat(b) / 255.0,
            alpha: 1.0
        )
    }
}

/// 定格图一次性 BGRA 像素缓冲解码器，提供 O(1) 像素取色。
public final class PixelBufferSampler {
    public let width: Int
    public let height: Int
    private let bytesPerRow: Int
    private let buffer: [UInt8]

    public init(image: CGImage) {
        let w = max(1, image.width)
        let h = max(1, image.height)
        let rowBytes = w * 4
        self.width = w
        self.height = h
        self.bytesPerRow = rowBytes

        var storage = [UInt8](repeating: 0, count: rowBytes * h)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        storage.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: rowBytes,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  )
            else {
                return
            }
            // Core Graphics 默认左下原点，绘制后内存中 row 0 即图像顶部，直接对应 PixelRect 左上原点。
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }

        self.buffer = storage
    }

    /// O(1) 读取指定像素坐标 `(x, y)` 的颜色（左上原点，越界自动夹紧）。
    public func color(atPixelX x: Int, y: Int) -> PixelColorSample {
        let clampedX = min(max(x, 0), width - 1)
        let clampedY = min(max(y, 0), height - 1)
        let offset = clampedY * bytesPerRow + clampedX * 4
        guard offset + 3 < buffer.count else {
            return PixelColorSample(r: 0, g: 0, b: 0, a: 255)
        }
        // byteOrder32Little + premultipliedFirst => 内存顺序 B, G, R, A
        let b = buffer[offset]
        let g = buffer[offset + 1]
        let r = buffer[offset + 2]
        let a = buffer[offset + 3]
        return PixelColorSample(r: r, g: g, b: b, a: a)
    }
}

// MARK: - 纯 AppKit 像素放大镜视图

/// 实时像素放大镜：150×216pt、14pt 连续大圆角、15×15 最近邻像素网格、黑白双环中心准线与等宽 HEX/XY/WH 暗色底座。
@MainActor
public final class PixelMagnifierView: NSView {
    /// 放大镜网格行列数（奇数保证中心像素精确居中）。
    public static let gridDimension = 15
    /// 单个放大像素格的逻辑点边长（整数点长杜绝亚像素模糊）。
    public static let cellPoints: CGFloat = 10
    /// 底部高对比信息底座高度。
    private static let infoHeight: CGFloat = 66
    /// 整体外轮廓圆角半径。
    private static let cornerRadius: CGFloat = BlinkRadius.cardLarge
    /// 整体放大镜固定尺寸（150 × 216pt）。
    public static let preferredSize = NSSize(
        width: CGFloat(gridDimension) * cellPoints,
        height: CGFloat(gridDimension) * cellPoints + infoHeight
    )

    private let sampler: PixelBufferSampler

    /// 当前光标所在的规范像素坐标（左上原点）。
    public var pixelPoint: CGPoint = .zero {
        didSet {
            if Int(oldValue.x) != Int(pixelPoint.x) || Int(oldValue.y) != Int(pixelPoint.y) {
                needsDisplay = true
            }
        }
    }

    /// 当前选区或吸附区域的像素尺寸（存在时第 2 行切换为 `WH` 尺寸读数）。
    public var selectionPixelSize: CGSize? {
        didSet {
            if oldValue != selectionPixelSize {
                needsDisplay = true
            }
        }
    }

    /// 当前颜色文本显示格式（HEX / RGB）。
    public var colorFormat: PixelColorFormat = .hex {
        didSet {
            if oldValue != colorFormat {
                needsDisplay = true
            }
        }
    }

    /// 底部快捷提示文本（吸附态与自由态可区分提示）。
    public var shortcutHint: String = "C 复制 · ⇧ 切换格式" {
        didSet {
            if oldValue != shortcutHint {
                needsDisplay = true
            }
        }
    }

    public init(sampler: PixelBufferSampler) {
        self.sampler = sampler
        super.init(frame: NSRect(origin: .zero, size: Self.preferredSize))
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = false
        applyLoupeShadow()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var isFlipped: Bool { true }

    /// 放大镜不拦截任何鼠标事件。
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func layout() {
        super.layout()
        applyLoupeShadow()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLoupeShadow()
    }

    /// 当前光标中心像素采样色值。
    public var currentSample: PixelColorSample {
        sampler.color(atPixelX: Int(pixelPoint.x.rounded(.down)), y: Int(pixelPoint.y.rounded(.down)))
    }

    /// 切换 HEX / RGB 颜色展示格式。
    public func toggleColorFormat() {
        colorFormat.toggle()
    }

    /// 复制当前中心像素颜色值到系统剪贴板并返回复制的文本。
    @discardableResult
    public func copyCurrentColorToPasteboard() -> String {
        let formatted = currentSample.formatted(as: colorFormat)
        BlinkExportHelper.copyTextToPasteboard(formatted)
        return formatted
    }

    /// 根据光标在父视图（flipped 坐标）中的位置自动计算不越界的放大镜位置，靠边自动翻转。
    public static func preferredFrame(
        forCursor cursorInView: CGPoint,
        in containerBounds: CGRect,
        margin: CGFloat = 12,
        offset: CGFloat = 20
    ) -> CGRect {
        let size = preferredSize
        var x = cursorInView.x + offset
        var y = cursorInView.y + offset

        if x + size.width + margin > containerBounds.maxX {
            x = cursorInView.x - offset - size.width
        }
        if y + size.height + margin > containerBounds.maxY {
            y = cursorInView.y - offset - size.height
        }

        x = min(max(x, containerBounds.minX + margin), containerBounds.maxX - size.width - margin)
        y = min(max(y, containerBounds.minY + margin), containerBounds.maxY - size.height - margin)
        return CGRect(origin: CGPoint(x: floor(x), y: floor(y)), size: size)
    }

    // MARK: - 绘制

    public override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        let radius = Self.cornerRadius
        let boundsPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.saveGState()
        context.addPath(boundsPath)
        context.clip()

        let gridCount = Self.gridDimension
        let cell = Self.cellPoints
        let gridHeight = CGFloat(gridCount) * cell
        let half = gridCount / 2
        let centerX = Int(pixelPoint.x.rounded(.down))
        let centerY = Int(pixelPoint.y.rounded(.down))

        // 1. 绘制 15×15 最近邻放大像素网格。
        for row in 0..<gridCount {
            let py = centerY + (row - half)
            for col in 0..<gridCount {
                let px = centerX + (col - half)
                let sample = sampler.color(atPixelX: px, y: py)
                context.setFillColor(sample.cgColor)
                context.fill(CGRect(x: CGFloat(col) * cell, y: CGFloat(row) * cell, width: cell, height: cell))
            }
        }

        // 2. 绘制像素辅助细网格线（0.5pt black 0.14）。
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.14).cgColor)
        context.setLineWidth(0.5)
        for i in 1..<gridCount {
            let pos = CGFloat(i) * cell
            context.move(to: CGPoint(x: pos, y: 0))
            context.addLine(to: CGPoint(x: pos, y: gridHeight))
            context.move(to: CGPoint(x: 0, y: pos))
            context.addLine(to: CGPoint(x: bounds.width, y: pos))
        }
        context.strokePath()

        // 3. 绘制 Snipaste 风格主题青蓝精密十字准线（底层轻暗衬 + 1pt 清透青蓝，避开中心格）。
        let centerCellRect = CGRect(x: CGFloat(half) * cell, y: CGFloat(half) * cell, width: cell, height: cell)
        strokeCrosshair(
            in: context,
            centerCellRect: centerCellRect,
            gridHeight: gridHeight,
            color: NSColor.black.withAlphaComponent(0.28),
            lineWidth: 2.0
        )
        strokeCrosshair(
            in: context,
            centerCellRect: centerCellRect,
            gridHeight: gridHeight,
            color: BlinkColor.captureAccent.withAlphaComponent(0.85),
            lineWidth: 1.0
        )

        // 中心像素黑白双层取色框（外扩 0.5pt 绘 1.8pt 黑框，内缩 0.5pt 绘 1.2pt 白框）。
        context.setStrokeColor(NSColor.black.cgColor)
        context.setLineWidth(1.8)
        context.stroke(centerCellRect.insetBy(dx: -0.5, dy: -0.5))
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1.2)
        context.stroke(centerCellRect.insetBy(dx: 0.5, dy: 0.5))

        // 4. 绘制底部深色高对比信息底座（150 × 66pt）。
        let infoRect = CGRect(x: 0, y: gridHeight, width: bounds.width, height: Self.infoHeight)
        context.setFillColor(BlinkColor.loupeInfoBackground.cgColor)
        context.fill(infoRect)

        // 顶部 1pt 高光分割线。
        context.setFillColor(NSColor.white.withAlphaComponent(0.14).cgColor)
        context.fill(CGRect(x: 0, y: gridHeight, width: bounds.width, height: 1))

        // Row 1（y = 150 + 9）：14×14pt R4 圆角色块 + 等宽色值 + 右对齐 HEX/RGB 微标。
        let sample = currentSample
        let swatchRect = CGRect(x: 10, y: gridHeight + 9, width: 14, height: 14)
        let swatchRadius = BlinkRadius.swatch
        let swatchPath = CGPath(roundedRect: swatchRect, cornerWidth: swatchRadius, cornerHeight: swatchRadius, transform: nil)
        context.addPath(swatchPath)
        context.setFillColor(sample.cgColor)
        context.fillPath()

        let innerSwatchPath = CGPath(
            roundedRect: swatchRect.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: max(0, swatchRadius - 0.5),
            cornerHeight: max(0, swatchRadius - 0.5),
            transform: nil
        )
        context.addPath(innerSwatchPath)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.70).cgColor)
        context.setLineWidth(1.0)
        context.strokePath()

        context.addPath(swatchPath)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        context.setLineWidth(0.5)
        context.strokePath()

        let colorDisplay = sample.compactDisplayString(as: colorFormat)
        let colorFont: NSFont = (colorFormat == .rgb && colorDisplay.count > 10)
            ? NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)
            : BlinkTypography.codeValue
        let colorAttributes: [NSAttributedString.Key: Any] = [
            .font: colorFont,
            .foregroundColor: NSColor.white,
        ]
        (colorDisplay as NSString).draw(
            at: CGPoint(x: 30, y: gridHeight + 9),
            withAttributes: colorAttributes
        )

        let badgeAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.45),
        ]
        let badgeText = colorFormat.badgeTitle as NSString
        let badgeSize = badgeText.size(withAttributes: badgeAttributes)
        badgeText.draw(
            at: CGPoint(x: bounds.width - 10 - ceil(badgeSize.width), y: gridHeight + 11),
            withAttributes: badgeAttributes
        )

        // Row 2（y = 150 + 28）：等宽对齐 WH（选区/吸附态）或 XY（自由态）。
        let metricFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        let tagAttributes: [NSAttributedString.Key: Any] = [
            .font: metricFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.48),
        ]
        let valueAttributes: [NSAttributedString.Key: Any] = [
            .font: metricFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.88),
        ]

        let metricTag: String
        let metricValue: String
        if let size = selectionPixelSize, size.width >= 1, size.height >= 1 {
            metricTag = "WH"
            metricValue = "\(Int(size.width.rounded())) × \(Int(size.height.rounded()))"
        } else {
            metricTag = "XY"
            metricValue = "\(centerX), \(centerY)"
        }
        (metricTag as NSString).draw(at: CGPoint(x: 10, y: gridHeight + 28), withAttributes: tagAttributes)
        (metricValue as NSString).draw(at: CGPoint(x: 30, y: gridHeight + 28), withAttributes: valueAttributes)

        // Row 3（y = 150 + 46）：低调键位提示。
        let hintAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.48),
        ]
        (shortcutHint as NSString).draw(at: CGPoint(x: 10, y: gridHeight + 46), withAttributes: hintAttributes)

        context.restoreGState()

        // 5. 双层精细外描边（外圈 1.0pt white 0.28 + 内缩 1.0pt 0.5pt black 0.35）。
        let outerRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let outerRadius = max(0, radius - 0.5)
        let outerPath = CGPath(roundedRect: outerRect, cornerWidth: outerRadius, cornerHeight: outerRadius, transform: nil)
        context.addPath(outerPath)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.28).cgColor)
        context.setLineWidth(1.0)
        context.strokePath()

        let innerRect = bounds.insetBy(dx: 1.25, dy: 1.25)
        let innerRadius = max(0, radius - 1.25)
        let innerPath = CGPath(roundedRect: innerRect, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil)
        context.addPath(innerPath)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        context.setLineWidth(0.5)
        context.strokePath()
    }

    // MARK: - 内部绘制辅助

    private func strokeCrosshair(
        in context: CGContext,
        centerCellRect: CGRect,
        gridHeight: CGFloat,
        color: NSColor,
        lineWidth: CGFloat
    ) {
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(lineWidth)
        // 水平准线（避开中心格）
        context.move(to: CGPoint(x: 0, y: centerCellRect.midY))
        context.addLine(to: CGPoint(x: centerCellRect.minX, y: centerCellRect.midY))
        context.move(to: CGPoint(x: centerCellRect.maxX, y: centerCellRect.midY))
        context.addLine(to: CGPoint(x: bounds.width, y: centerCellRect.midY))
        // 垂直准线（避开中心格）
        context.move(to: CGPoint(x: centerCellRect.midX, y: 0))
        context.addLine(to: CGPoint(x: centerCellRect.midX, y: centerCellRect.minY))
        context.move(to: CGPoint(x: centerCellRect.midX, y: centerCellRect.maxY))
        context.addLine(to: CGPoint(x: centerCellRect.midX, y: gridHeight))
        context.strokePath()
    }

    private func applyLoupeShadow() {
        BlinkShadow.loupe.apply(to: layer, appearance: effectiveAppearance, isFlipped: isFlipped)
        guard bounds.width > 0, bounds.height > 0 else { return }
        let radius = min(Self.cornerRadius, min(bounds.width, bounds.height) * 0.5)
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
}
