import CoreGraphics

// MARK: - 强类型坐标系（禁止裸 CGRect 跨模块传递）

/// 主屏左上角为原点、点为单位、Y 向下的全局屏幕坐标（CGWindowList / ScreenCaptureKit / AX）。
public struct GlobalScreenRect: Sendable, Hashable, Codable {
    public var rect: CGRect

    public init(_ rect: CGRect) {
        self.rect = rect
    }

    public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        self.rect = CGRect(x: x, y: y, width: width, height: height)
    }

    public struct Point: Sendable, Hashable, Codable {
        public var x: CGFloat
        public var y: CGFloat

        public init(x: CGFloat, y: CGFloat) {
            self.x = x
            self.y = y
        }

        public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
    }

    public func contains(_ point: Point) -> Bool {
        rect.contains(point.cgPoint)
    }
}

/// 主屏左下角为原点、点为单位、Y 向上的 AppKit 屏幕坐标（NSScreen / NSWindow）。
public struct AppKitScreenRect: Sendable, Hashable, Codable {
    public var rect: CGRect

    public init(_ rect: CGRect) {
        self.rect = rect
    }

    public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        self.rect = CGRect(x: x, y: y, width: width, height: height)
    }
}

/// 图像左上角为原点、像素为单位、Y 向下的文档规范坐标（标注 / 打码 / 导出统一使用）。
public struct PixelRect: Sendable, Hashable, Codable {
    public var rect: CGRect

    public init(_ rect: CGRect) {
        self.rect = rect
    }

    public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        self.rect = CGRect(x: x, y: y, width: width, height: height)
    }

    public var isEmpty: Bool { rect.isEmpty }

    public func clamped(to imageSize: CGSize) -> PixelRect {
        let bounds = CGRect(origin: .zero, size: imageSize)
        return PixelRect(rect.intersection(bounds))
    }
}

/// 图像左下角为原点、范围 [0, 1] 的 Vision 归一化坐标。
public struct NormalizedRect: Sendable, Hashable, Codable {
    public var rect: CGRect

    public init(_ rect: CGRect) {
        self.rect = rect
    }

    /// 转换为以图像左上角为原点的像素坐标。
    public func toPixelRect(imageSize: CGSize) -> PixelRect {
        let x = rect.minX * imageSize.width
        let y = (1.0 - rect.maxY) * imageSize.height
        let width = rect.width * imageSize.width
        let height = rect.height * imageSize.height
        return PixelRect(x: x, y: y, width: width, height: height).clamped(to: imageSize)
    }
}

// MARK: - 显示器几何与坐标换算

/// 单块显示器的几何描述与四套坐标系纯函数换算。
public struct DisplayGeometry: Sendable, Hashable, Codable {
    public let displayID: CGDirectDisplayID
    /// 显示器在全局屏幕坐标系（主屏左上原点，Y 向下）中的区域。
    public let globalFrame: GlobalScreenRect
    /// 主屏高度（点），用于 GlobalScreenRect 与 AppKitScreenRect 之间的 Y 轴翻转。
    public let primaryDisplayHeight: CGFloat
    /// 像素倍率（如 Retina 屏为 2.0）。
    public let backingScaleFactor: CGFloat

    public init(
        displayID: CGDirectDisplayID,
        globalFrame: GlobalScreenRect,
        primaryDisplayHeight: CGFloat,
        backingScaleFactor: CGFloat
    ) {
        self.displayID = displayID
        self.globalFrame = globalFrame
        self.primaryDisplayHeight = primaryDisplayHeight
        self.backingScaleFactor = backingScaleFactor
    }

    /// 显示器自身对应的 AppKit 屏幕区域。
    public var appKitFrame: AppKitScreenRect {
        toAppKit(globalFrame)
    }

    /// 显示器截图的像素尺寸。
    public var pixelSize: CGSize {
        CGSize(
            width: globalFrame.rect.width * backingScaleFactor,
            height: globalFrame.rect.height * backingScaleFactor
        )
    }

    /// 全局屏幕坐标（左上原点）→ AppKit 屏幕坐标（左下原点）。
    public func toAppKit(_ global: GlobalScreenRect) -> AppKitScreenRect {
        let r = global.rect
        let flippedY = primaryDisplayHeight - r.maxY
        return AppKitScreenRect(x: r.minX, y: flippedY, width: r.width, height: r.height)
    }

    /// AppKit 屏幕坐标（左下原点）→ 全局屏幕坐标（左上原点）。
    public func toGlobal(_ appKit: AppKitScreenRect) -> GlobalScreenRect {
        let r = appKit.rect
        let flippedY = primaryDisplayHeight - r.maxY
        return GlobalScreenRect(x: r.minX, y: flippedY, width: r.width, height: r.height)
    }

    /// 全局屏幕坐标 → 当前显示器截图的规范像素坐标。
    public func toPixel(_ global: GlobalScreenRect) -> PixelRect {
        let r = global.rect
        let localX = (r.minX - globalFrame.rect.minX) * backingScaleFactor
        let localY = (r.minY - globalFrame.rect.minY) * backingScaleFactor
        let width = r.width * backingScaleFactor
        let height = r.height * backingScaleFactor
        return PixelRect(x: localX, y: localY, width: width, height: height).clamped(to: pixelSize)
    }

    /// 当前显示器截图的规范像素坐标 → 全局屏幕坐标。
    public func toGlobal(_ pixel: PixelRect) -> GlobalScreenRect {
        let r = pixel.rect
        let x = globalFrame.rect.minX + r.minX / backingScaleFactor
        let y = globalFrame.rect.minY + r.minY / backingScaleFactor
        let width = r.width / backingScaleFactor
        let height = r.height / backingScaleFactor
        return GlobalScreenRect(x: x, y: y, width: width, height: height)
    }
}
