import AppKit
import CoreGraphics

/// Blink 品牌纯矢量图标绘制器（纯 AppKit + Core Graphics，零 SwiftUI 依赖）。
@MainActor
public enum BlinkBrandIcon {
    /// 生成 18×18pt 菜单栏模板图标：与主图标一致的左上/右下圆角折角 + 中央水平短条，适配浅色/深色 Retina 菜单栏。
    public static func makeMenuBarIcon() -> NSImage {
        let iconSize = NSSize(width: 18, height: 18)
        let image = NSImage(size: iconSize, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else {
                return false
            }

            context.saveGState()
            context.setAllowsAntialiasing(true)
            context.setShouldAntialias(true)

            // 1. 左上 ⌜ 与右下 ⌟ 圆角折角（1.8pt 线宽，像素对齐 2x Retina）
            let minEdge: CGFloat = 2.5
            let maxEdge: CGFloat = 15.5
            let arm: CGFloat = 4.5
            let cornerRadius: CGFloat = 1.6

            let framePath = CGMutablePath()

            // 左上 ⌜
            framePath.move(to: CGPoint(x: minEdge, y: minEdge + arm))
            framePath.addArc(
                tangent1End: CGPoint(x: minEdge, y: minEdge),
                tangent2End: CGPoint(x: minEdge + arm, y: minEdge),
                radius: cornerRadius
            )
            framePath.addLine(to: CGPoint(x: minEdge + arm, y: minEdge))

            // 右下 ⌟
            framePath.move(to: CGPoint(x: maxEdge - arm, y: maxEdge))
            framePath.addArc(
                tangent1End: CGPoint(x: maxEdge, y: maxEdge),
                tangent2End: CGPoint(x: maxEdge, y: maxEdge - arm),
                radius: cornerRadius
            )
            framePath.addLine(to: CGPoint(x: maxEdge, y: maxEdge - arm))

            context.setStrokeColor(NSColor.black.cgColor)
            context.setLineWidth(1.8)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.addPath(framePath)
            context.strokePath()

            // 2. 中央水平圆角胶囊横条（与主图标电光蓝横条完全呼应）
            let barW: CGFloat = 7.4
            let barH: CGFloat = 2.2
            let barRect = CGRect(
                x: (18.0 - barW) * 0.5,
                y: (18.0 - barH) * 0.5,
                width: barW,
                height: barH
            )
            context.setFillColor(NSColor.black.cgColor)
            context.addPath(CGPath(roundedRect: barRect, cornerWidth: barH * 0.5, cornerHeight: barH * 0.5, transform: nil))
            context.fillPath()

            context.restoreGState()
            return true
        }

        image.isTemplate = true
        image.accessibilityDescription = "Blink"
        return image
    }
}
