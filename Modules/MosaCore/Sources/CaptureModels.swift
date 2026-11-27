import CoreGraphics
import Foundation

/// 定格瞬间单个可见窗口的快照信息。
public struct WindowSnapshot: Sendable, Hashable, Codable {
    public let windowID: CGWindowID
    public let pid: pid_t
    public let frame: GlobalScreenRect
    public let title: String?

    public init(
        windowID: CGWindowID,
        pid: pid_t,
        frame: GlobalScreenRect,
        title: String?
    ) {
        self.windowID = windowID
        self.pid = pid
        self.frame = frame
        self.title = title
    }
}

/// 单块显示器定格捕获的不可变帧数据。
public struct CapturedFrame: Sendable {
    public let displayID: CGDirectDisplayID
    public let image: CGImage
    public let geometry: DisplayGeometry
    /// 定格瞬间该屏幕上的窗口列表，按前到后 Z 序排列。
    public let windows: [WindowSnapshot]

    public init(
        displayID: CGDirectDisplayID,
        image: CGImage,
        geometry: DisplayGeometry,
        windows: [WindowSnapshot]
    ) {
        self.displayID = displayID
        self.image = image
        self.geometry = geometry
        self.windows = windows
    }

    /// 整张定格图的规范像素区域。
    public var fullPixelRect: PixelRect {
        PixelRect(
            x: 0,
            y: 0,
            width: CGFloat(image.width),
            height: CGFloat(image.height)
        )
    }
}

/// 系统权限授权状态。
public enum PermissionStatus: Sendable, Equatable {
    case authorized
    case denied
}
