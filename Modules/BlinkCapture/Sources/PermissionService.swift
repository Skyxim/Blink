import ApplicationServices
import CoreGraphics
import Foundation
import BlinkCore

/// 系统权限（屏幕录制与辅助功能）查询与请求服务。
public struct PermissionService: PermissionChecking {
    public init() {}

    public func screenCaptureStatus() -> PermissionStatus {
        CGPreflightScreenCaptureAccess() ? .authorized : .denied
    }

    @discardableResult
    public func requestScreenCaptureAccess() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public func accessibilityStatus() -> PermissionStatus {
        AXIsProcessTrusted() ? .authorized : .denied
    }

    @discardableResult
    public func requestAccessibilityAccess(prompt: Bool) -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }
}
