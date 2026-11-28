import AppKit
import CoreGraphics
import Foundation
import BlinkCore

// MARK: - 颜色模型

/// 与平台无关的 RGBA 颜色值类型（sRGB 色彩空间，分量范围 0...1）。
public nonisolated struct RGBAColor: Sendable, Hashable, Codable {
    public var red: CGFloat
    public var green: CGFloat
    public var blue: CGFloat
    public var alpha: CGFloat

    public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1.0) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
        self.alpha = min(max(alpha, 0), 1)
    }

    /// 从 AppKit `NSColor` 转换到 sRGB 空间的 `RGBAColor`。
    public init(nsColor: NSColor) {
        let converted = nsColor.usingColorSpace(.sRGB) ?? nsColor
        self.red = min(max(converted.redComponent, 0), 1)
        self.green = min(max(converted.greenComponent, 0), 1)
        self.blue = min(max(converted.blueComponent, 0), 1)
        self.alpha = min(max(converted.alphaComponent, 0), 1)
    }

    /// 转换为 sRGB `CGColor`。
    public var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    /// 转换为 sRGB `NSColor`。
    public var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    /// 感知亮度（0...1），用于判断徽章文字对比色。
    public var relativeLuminance: CGFloat {
        0.299 * red + 0.587 * green + 0.114 * blue
    }

    // MARK: 常用预设颜色

    public static let red = RGBAColor(red: 1.0, green: 0.231, blue: 0.188)
    public static let orange = RGBAColor(red: 1.0, green: 0.584, blue: 0.0)
    public static let yellow = RGBAColor(red: 1.0, green: 0.8, blue: 0.0)
    public static let green = RGBAColor(red: 0.204, green: 0.780, blue: 0.349)
    public static let blue = RGBAColor(red: 0.0, green: 0.478, blue: 1.0)
    public static let purple = RGBAColor(red: 0.686, green: 0.322, blue: 0.871)
    public static let black = RGBAColor(red: 0.0, green: 0.0, blue: 0.0)
    public static let white = RGBAColor(red: 1.0, green: 1.0, blue: 1.0)

    /// 工具栏预设调色板顺序。
    public static let presets: [RGBAColor] = [
        .red, .orange, .yellow, .green, .blue, .purple, .black, .white,
    ]
}

// MARK: - 标注样式

/// 矢量标注外观样式配置。
public nonisolated struct AnnotationStyle: Sendable, Hashable, Codable {
    public var strokeColor: RGBAColor
    public var lineWidth: CGFloat
    public var fontSize: CGFloat
    public var fillColor: RGBAColor?

    public init(
        strokeColor: RGBAColor = .red,
        lineWidth: CGFloat = 4.0,
        fontSize: CGFloat = 24.0,
        fillColor: RGBAColor? = nil
    ) {
        self.strokeColor = strokeColor
        self.lineWidth = max(1.0, lineWidth)
        self.fontSize = max(8.0, fontSize)
        self.fillColor = fillColor
    }

    public static let `default` = AnnotationStyle()
}

// MARK: - 画布工具

/// 画布当前激活的交互工具。
public nonisolated enum CanvasTool: String, Sendable, Hashable, CaseIterable, Codable {
    case select
    case rect
    case ellipse
    case arrow
    case pen
    case mosaic
    case blur
    case solidRedact
    case text
    case counter

    /// 是否为手动打码绘制工具。
    public var isRedactionTool: Bool {
        redactionStyle != nil
    }

    /// 对应的打码样式（非打码工具返回 `nil`）。
    public var redactionStyle: RedactionStyle? {
        switch self {
        case .mosaic:
            .pixelate
        case .blur:
            .gaussianBlur
        case .solidRedact:
            .solidBlock
        default:
            nil
        }
    }
}

// MARK: - 矢量标注模型

/// 画布中的单条矢量标注，所有坐标均为图像左上原点的像素坐标。
public nonisolated enum Annotation: Sendable, Identifiable, Hashable {
    case rect(id: UUID, bounds: PixelRect, style: AnnotationStyle)
    case ellipse(id: UUID, bounds: PixelRect, style: AnnotationStyle)
    case arrow(id: UUID, start: CGPoint, end: CGPoint, style: AnnotationStyle)
    case pen(id: UUID, points: [CGPoint], style: AnnotationStyle)
    case text(id: UUID, origin: CGPoint, content: String, style: AnnotationStyle)
    case counter(id: UUID, center: CGPoint, number: Int, style: AnnotationStyle)

    public var id: UUID {
        switch self {
        case let .rect(id, _, _),
             let .ellipse(id, _, _),
             let .arrow(id, _, _, _),
             let .pen(id, _, _),
             let .text(id, _, _, _),
             let .counter(id, _, _, _):
            id
        }
    }

    public var style: AnnotationStyle {
        switch self {
        case let .rect(_, _, style),
             let .ellipse(_, _, style),
             let .arrow(_, _, _, style),
             let .pen(_, _, style),
             let .text(_, _, _, style),
             let .counter(_, _, _, style):
            style
        }
    }

    /// 兼容旧占位构造：使用默认样式创建矩形标注。
    public static func rect(id: UUID, bounds: PixelRect) -> Annotation {
        .rect(id: id, bounds: bounds, style: .default)
    }

    /// 计算标注在像素坐标系中的包围盒（用于选中框绘制与粗筛命中测试）。
    public var boundingRect: PixelRect {
        switch self {
        case let .rect(_, bounds, style),
             let .ellipse(_, bounds, style):
            let pad = style.lineWidth * 0.5
            return PixelRect(bounds.rect.standardized.insetBy(dx: -pad, dy: -pad))

        case let .arrow(_, start, end, style):
            let minX = min(start.x, end.x)
            let maxX = max(start.x, end.x)
            let minY = min(start.y, end.y)
            let maxY = max(start.y, end.y)
            let headMargin = max(14, style.lineWidth * 4.2) * 0.5
            return PixelRect(
                x: minX - headMargin,
                y: minY - headMargin,
                width: (maxX - minX) + headMargin * 2,
                height: (maxY - minY) + headMargin * 2
            )

        case let .pen(_, points, style):
            guard let first = points.first else {
                return PixelRect(.zero)
            }
            var minX = first.x
            var maxX = first.x
            var minY = first.y
            var maxY = first.y
            for pt in points.dropFirst() {
                minX = min(minX, pt.x)
                maxX = max(maxX, pt.x)
                minY = min(minY, pt.y)
                maxY = max(maxY, pt.y)
            }
            let pad = max(2, style.lineWidth * 0.5)
            return PixelRect(
                x: minX - pad,
                y: minY - pad,
                width: (maxX - minX) + pad * 2,
                height: (maxY - minY) + pad * 2
            )

        case let .text(_, origin, content, style):
            let textSize = Self.measureTextSize(content: content, fontSize: style.fontSize)
            let paddingH: CGFloat = style.fillColor != nil ? 8 : 2
            let paddingV: CGFloat = style.fillColor != nil ? 4 : 2
            return PixelRect(
                x: origin.x - paddingH,
                y: origin.y - paddingV,
                width: max(textSize.width, style.fontSize) + paddingH * 2,
                height: max(textSize.height, style.fontSize * 1.2) + paddingV * 2
            )

        case let .counter(_, center, _, style):
            let radius = Self.counterDiameter(fontSize: style.fontSize) * 0.5 + 2
            return PixelRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )
        }
    }

    /// 序号徽章外径（像素）。
    public static func counterDiameter(fontSize: CGFloat) -> CGFloat {
        max(24, fontSize * 1.35)
    }

    /// 估算文字渲染尺寸（像素）。
    public static func measureTextSize(content: String, fontSize: CGFloat) -> CGSize {
        let font = NSFont.systemFont(ofSize: max(8, fontSize), weight: .semibold)
        let text = content.isEmpty ? " " : content
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let rect = (text as NSString).boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        )
        return CGSize(width: ceil(rect.width), height: ceil(rect.height))
    }

    /// 按指定像素偏移平移标注几何。
    public func translated(by delta: CGPoint) -> Annotation {
        switch self {
        case let .rect(id, bounds, style):
            .rect(id: id, bounds: PixelRect(bounds.rect.offsetBy(dx: delta.x, dy: delta.y)), style: style)
        case let .ellipse(id, bounds, style):
            .ellipse(id: id, bounds: PixelRect(bounds.rect.offsetBy(dx: delta.x, dy: delta.y)), style: style)
        case let .arrow(id, start, end, style):
            .arrow(
                id: id,
                start: CGPoint(x: start.x + delta.x, y: start.y + delta.y),
                end: CGPoint(x: end.x + delta.x, y: end.y + delta.y),
                style: style
            )
        case let .pen(id, points, style):
            .pen(
                id: id,
                points: points.map { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) },
                style: style
            )
        case let .text(id, origin, content, style):
            .text(
                id: id,
                origin: CGPoint(x: origin.x + delta.x, y: origin.y + delta.y),
                content: content,
                style: style
            )
        case let .counter(id, center, number, style):
            .counter(
                id: id,
                center: CGPoint(x: center.x + delta.x, y: center.y + delta.y),
                number: number,
                style: style
            )
        }
    }

    /// 判断给定像素点是否命中当前标注。
    public func hitTest(point: CGPoint, tolerance: CGFloat = 10) -> Bool {
        let hitPadding = max(tolerance, style.lineWidth * 0.5 + 4)

        switch self {
        case let .rect(_, bounds, style):
            let r = bounds.rect.standardized
            let outer = r.insetBy(dx: -hitPadding, dy: -hitPadding)
            guard outer.contains(point) else { return false }
            if style.fillColor != nil {
                return true
            }
            let inner = r.insetBy(dx: hitPadding, dy: hitPadding)
            if inner.isNull || inner.width <= 0 || inner.height <= 0 {
                return true
            }
            return !inner.contains(point)

        case let .ellipse(_, bounds, style):
            let r = bounds.rect.standardized
            guard r.width > 0, r.height > 0 else { return false }
            let cx = r.midX
            let cy = r.midY
            let rxOuter = r.width * 0.5 + hitPadding
            let ryOuter = r.height * 0.5 + hitPadding
            let normOuter = pow((point.x - cx) / rxOuter, 2) + pow((point.y - cy) / ryOuter, 2)
            guard normOuter <= 1.0 else { return false }
            if style.fillColor != nil {
                return true
            }
            let rxInner = r.width * 0.5 - hitPadding
            let ryInner = r.height * 0.5 - hitPadding
            if rxInner <= 0 || ryInner <= 0 {
                return true
            }
            let normInner = pow((point.x - cx) / rxInner, 2) + pow((point.y - cy) / ryInner, 2)
            return normInner >= 1.0

        case let .arrow(_, start, end, _):
            return Self.distanceFromPoint(point, toSegmentStart: start, end: end) <= hitPadding

        case let .pen(_, points, _):
            guard let first = points.first else { return false }
            if points.count == 1 {
                return hypot(point.x - first.x, point.y - first.y) <= hitPadding
            }
            for i in 0..<(points.count - 1) {
                if Self.distanceFromPoint(point, toSegmentStart: points[i], end: points[i + 1]) <= hitPadding {
                    return true
                }
            }
            return false

        case .text:
            return boundingRect.rect.insetBy(dx: -tolerance * 0.5, dy: -tolerance * 0.5).contains(point)

        case let .counter(_, center, _, style):
            let radius = Self.counterDiameter(fontSize: style.fontSize) * 0.5 + tolerance * 0.5
            return hypot(point.x - center.x, point.y - center.y) <= radius
        }
    }

    /// 点到线段的最小欧式距离。
    private static func distanceFromPoint(_ p: CGPoint, toSegmentStart a: CGPoint, end b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lengthSq = dx * dx + dy * dy
        if lengthSq < 0.0001 {
            return hypot(p.x - a.x, p.y - a.y)
        }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSq))
        let projX = a.x + t * dx
        let projY = a.y + t * dy
        return hypot(p.x - projX, p.y - projY)
    }

    // MARK: Hashable

    public func hash(into hasher: inout Hasher) {
        switch self {
        case let .rect(id, bounds, style):
            hasher.combine(0)
            hasher.combine(id)
            hasher.combine(bounds)
            hasher.combine(style)
        case let .ellipse(id, bounds, style):
            hasher.combine(1)
            hasher.combine(id)
            hasher.combine(bounds)
            hasher.combine(style)
        case let .arrow(id, start, end, style):
            hasher.combine(2)
            hasher.combine(id)
            hasher.combine(start.x)
            hasher.combine(start.y)
            hasher.combine(end.x)
            hasher.combine(end.y)
            hasher.combine(style)
        case let .pen(id, points, style):
            hasher.combine(3)
            hasher.combine(id)
            hasher.combine(points.count)
            for point in points {
                hasher.combine(point.x)
                hasher.combine(point.y)
            }
            hasher.combine(style)
        case let .text(id, origin, content, style):
            hasher.combine(4)
            hasher.combine(id)
            hasher.combine(origin.x)
            hasher.combine(origin.y)
            hasher.combine(content)
            hasher.combine(style)
        case let .counter(id, center, number, style):
            hasher.combine(5)
            hasher.combine(id)
            hasher.combine(center.x)
            hasher.combine(center.y)
            hasher.combine(number)
            hasher.combine(style)
        }
    }
}
