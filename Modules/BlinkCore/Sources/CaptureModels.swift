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

/// 截屏会话的直达触发模式。
public enum CaptureMode: String, Sendable, Hashable, CaseIterable, Codable {
    /// 标准截屏：选区后显示完整标注与打码悬浮工具栏。
    case standard
    /// 直接 OCR 识别：框选或确认吸附目标后立即提取纯文本复制到剪贴板并退出。
    case ocr
    /// 直接贴图：框选或确认吸附目标后直接创建置顶贴图窗口。
    case pin
    /// 直接 AI 隐私打码：框选或确认吸附目标后立即运行完整 AI 语义打码并停留遮罩确认。
    case aiRedact
    /// 直接快速保存：框选或确认吸附目标后直接保存到默认保存目录并退出。
    case quickSave
    /// 直接进入辅助工作台：框选或确认吸附目标后直接打开辅助精细编辑窗口。
    case assistant
}
