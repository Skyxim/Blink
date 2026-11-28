import AppKit
import CoreGraphics

/// Mosa 品牌纯矢量图标绘制器（纯 AppKit + Core Graphics，零 SwiftUI 依赖）。
@MainActor
public enum MosaBrandIcon {
    /// 生成 18×18pt 菜单栏模板图标：圆角取景器四角 L 边框 + 内部 2×2 错落马赛克方格。
    public static func makeMenuBarIcon() -> NSImage {
        let iconSize = NSSize(width: 18, height: 18)
        let image = NSImage(size: iconSize, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else {
                return false
            }

            context.saveGState()
            context.setAllowsAntialiasing(true)
            context.setShouldAntialias(true)

            // 1. 细腻的圆角取景器四角 L 边框（中心线 1.75..16.25pt，1.5pt 线宽在 2x Retina 像素对齐）
            let minEdge: CGFloat = 1.75
            let maxEdge: CGFloat = 16.25
            let arm: CGFloat = 4.0
            let cornerRadius: CGFloat = 2.0

            let framePath = CGMutablePath()

            // 左上 L
            framePath.move(to: CGPoint(x: minEdge, y: minEdge + arm))
            framePath.addArc(
                tangent1End: CGPoint(x: minEdge, y: minEdge),
                tangent2End: CGPoint(x: minEdge + arm, y: minEdge),
                radius: cornerRadius
            )
            framePath.addLine(to: CGPoint(x: minEdge + arm, y: minEdge))

            // 右上 L
            framePath.move(to: CGPoint(x: maxEdge - arm, y: minEdge))
            framePath.addArc(
                tangent1End: CGPoint(x: maxEdge, y: minEdge),
                tangent2End: CGPoint(x: maxEdge, y: minEdge + arm),
                radius: cornerRadius
            )
            framePath.addLine(to: CGPoint(x: maxEdge, y: minEdge + arm))

            // 右下 L
            framePath.move(to: CGPoint(x: maxEdge, y: maxEdge - arm))
            framePath.addArc(
                tangent1End: CGPoint(x: maxEdge, y: maxEdge),
                tangent2End: CGPoint(x: maxEdge - arm, y: maxEdge),
                radius: cornerRadius
            )
            framePath.addLine(to: CGPoint(x: maxEdge - arm, y: maxEdge))

            // 左下 L
            framePath.move(to: CGPoint(x: minEdge + arm, y: maxEdge))
            framePath.addArc(
                tangent1End: CGPoint(x: minEdge, y: maxEdge),
                tangent2End: CGPoint(x: minEdge, y: maxEdge - arm),
                radius: cornerRadius
            )
            framePath.addLine(to: CGPoint(x: minEdge, y: maxEdge - arm))

            context.setStrokeColor(NSColor.black.cgColor)
            context.setLineWidth(1.5)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.addPath(framePath)
            context.strokePath()

            // 2. 内部 2×2 错落马赛克小方格（外框 4.5..13.5pt，单格 4×4pt，间距 1pt）
            let tileSize: CGFloat = 4.0
            let solidRadius: CGFloat = 1.0

            // 左上与右下：实心圆角方块
            let topLeftTile = CGRect(x: 4.5, y: 4.5, width: tileSize, height: tileSize)
            let bottomRightTile = CGRect(x: 9.5, y: 9.5, width: tileSize, height: tileSize)

            context.setFillColor(NSColor.black.cgColor)
            context.addPath(CGPath(roundedRect: topLeftTile, cornerWidth: solidRadius, cornerHeight: solidRadius, transform: nil))
            context.addPath(CGPath(roundedRect: bottomRightTile, cornerWidth: solidRadius, cornerHeight: solidRadius, transform: nil))
            context.fillPath()

            // 右上与左下：轻描边圆角方块（外沿与实心格严格齐平）
            let strokeWidth: CGFloat = 1.0
            let inset = strokeWidth * 0.5
            let outlineRadius: CGFloat = 0.75
            let topRightTile = CGRect(x: 9.5, y: 4.5, width: tileSize, height: tileSize).insetBy(dx: inset, dy: inset)
            let bottomLeftTile = CGRect(x: 4.5, y: 9.5, width: tileSize, height: tileSize).insetBy(dx: inset, dy: inset)

            context.setStrokeColor(NSColor.black.withAlphaComponent(0.58).cgColor)
            context.setLineWidth(strokeWidth)
            context.addPath(CGPath(roundedRect: topRightTile, cornerWidth: outlineRadius, cornerHeight: outlineRadius, transform: nil))
            context.addPath(CGPath(roundedRect: bottomLeftTile, cornerWidth: outlineRadius, cornerHeight: outlineRadius, transform: nil))
            context.strokePath()

            context.restoreGState()
            return true
        }

        image.isTemplate = true
        image.accessibilityDescription = "Mosa"
        return image
    }
}
