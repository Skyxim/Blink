import Foundation

// MARK: - 捕获与权限协议

public protocol ScreenCapturing: Sendable {
    /// 捕获当前所有在线显示器的定格帧。
    func captureAllDisplays() async throws -> [CapturedFrame]
    /// 捕获当前主显示器的定格帧。
    func captureMainDisplay() async throws -> CapturedFrame
}

public protocol ElementHitTesting: Sendable {
    /// 在指定窗口内查询给定全局点命中的 UI 元素区域。
    func element(at point: GlobalScreenRect.Point, in window: WindowSnapshot) async -> GlobalScreenRect?
}

public protocol PermissionChecking: Sendable {
    func screenCaptureStatus() -> PermissionStatus
    @discardableResult
    func requestScreenCaptureAccess() -> Bool
    func accessibilityStatus() -> PermissionStatus
    @discardableResult
    func requestAccessibilityAccess(prompt: Bool) -> Bool
}

// MARK: - 快捷键协议

/// 全局快捷键动作标识。
public enum HotKeyAction: String, Sendable, Hashable, Codable {
    case capture
    case pinClipboard
}

/// 快捷键组合描述（Carbon 虚拟键码与修饰键掩码）。
public struct HotKeyDescriptor: Sendable, Hashable, Codable {
    public let keyCode: UInt32
    public let modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// 默认截图快捷键：F1（kVK_F1 = 0x7A）。
    public static let defaultCapture = HotKeyDescriptor(keyCode: 0x7A, modifiers: 0)
    /// 默认贴图快捷键：F3（kVK_F3 = 0x63）。
    public static let defaultPin = HotKeyDescriptor(keyCode: 0x63, modifiers: 0)
}

@MainActor
public protocol HotKeyRegistering: AnyObject {
    func register(
        action: HotKeyAction,
        descriptor: HotKeyDescriptor,
        handler: @escaping @MainActor @Sendable () -> Void
    ) throws
    func unregister(action: HotKeyAction)
    func unregisterAll()
}
