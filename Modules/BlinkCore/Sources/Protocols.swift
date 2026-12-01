import Foundation

// MARK: - 捕获与权限协议

public protocol ScreenCapturing: Sendable {
    /// 捕获当前所有在线显示器的定格帧。
    func captureAllDisplays() async throws -> [CapturedFrame]
    /// 捕获当前主显示器的定格帧。
    func captureMainDisplay() async throws -> CapturedFrame
    /// 捕获当前所有在线显示器的定格帧，可指定是否包含鼠标指针。
    func captureAllDisplays(showsCursor: Bool) async throws -> [CapturedFrame]
    /// 捕获当前主显示器的定格帧，可指定是否包含鼠标指针。
    func captureMainDisplay(showsCursor: Bool) async throws -> CapturedFrame
}

public extension ScreenCapturing {
    func captureAllDisplays(showsCursor: Bool) async throws -> [CapturedFrame] {
        try await captureAllDisplays()
    }

    func captureMainDisplay(showsCursor: Bool) async throws -> CapturedFrame {
        try await captureMainDisplay()
    }
}

public protocol ElementHitTesting: Sendable {
    /// 在指定窗口内查询给定全局点命中的最内层 UI 元素区域。
    func element(at point: GlobalScreenRect.Point, in window: WindowSnapshot) async -> GlobalScreenRect?
    /// 在指定窗口内查询给定全局点命中的元素层级区域列表（从最内层元素到父级，供逐级扩大选区）。
    func elementHierarchy(at point: GlobalScreenRect.Point, in window: WindowSnapshot) async -> [GlobalScreenRect]
}

public extension ElementHitTesting {
    func elementHierarchy(at point: GlobalScreenRect.Point, in window: WindowSnapshot) async -> [GlobalScreenRect] {
        guard let rect = await element(at: point, in: window) else { return [] }
        return [rect]
    }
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
public enum HotKeyAction: String, Sendable, Hashable, CaseIterable, Codable {
    /// 标准截屏（默认 F1）。
    case capture
    /// 直接进入 OCR 识别模式（默认 F2）。
    case captureOCR
    /// 贴图剪贴板图像（默认 F3）。
    case pinClipboard
    /// 截屏并直接贴图置顶（默认未绑定）。
    case capturePin
    /// 截屏并直接运行 AI 隐私打码（默认未绑定）。
    case captureAIRedact
    /// 截屏并直接快速保存到默认目录（默认未绑定）。
    case captureQuickSave
    /// 截屏并直接打开辅助编辑工作台（默认未绑定）。
    case captureAssistant
    /// 免框选直接截取当前屏幕并复制（默认未绑定）。
    case captureFullscreen
}

/// 快捷键组合描述（Carbon 虚拟键码与修饰键掩码）。
public struct HotKeyDescriptor: Sendable, Hashable, Codable {
    /// 常用 Carbon 修饰键掩码常量（与 HIToolbox/Events.h 一致）。
    public enum Modifiers {
        public static let command: UInt32 = 0x0100
        public static let shift: UInt32 = 0x0200
        public static let option: UInt32 = 0x0800
        public static let control: UInt32 = 0x1000
    }

    /// 常用 Carbon 虚拟键码常量（与 HIToolbox/Events.h 一致）。
    public enum KeyCode {
        public static let a: UInt32 = 0x00
        public static let s: UInt32 = 0x01
        public static let d: UInt32 = 0x02
        public static let f: UInt32 = 0x03
        public static let h: UInt32 = 0x04
        public static let g: UInt32 = 0x05
        public static let z: UInt32 = 0x06
        public static let x: UInt32 = 0x07
        public static let c: UInt32 = 0x08
        public static let v: UInt32 = 0x09
        public static let b: UInt32 = 0x0B
        public static let q: UInt32 = 0x0C
        public static let w: UInt32 = 0x0D
        public static let e: UInt32 = 0x0E
        public static let r: UInt32 = 0x0F
        public static let y: UInt32 = 0x10
        public static let t: UInt32 = 0x11
        public static let num1: UInt32 = 0x12
        public static let num2: UInt32 = 0x13
        public static let num3: UInt32 = 0x14
        public static let num4: UInt32 = 0x15
        public static let num6: UInt32 = 0x16
        public static let num5: UInt32 = 0x17
        public static let equal: UInt32 = 0x18
        public static let num9: UInt32 = 0x19
        public static let num7: UInt32 = 0x1A
        public static let minus: UInt32 = 0x1B
        public static let num8: UInt32 = 0x1C
        public static let num0: UInt32 = 0x1D
        public static let rightBracket: UInt32 = 0x1E
        public static let o: UInt32 = 0x1F
        public static let u: UInt32 = 0x20
        public static let leftBracket: UInt32 = 0x21
        public static let i: UInt32 = 0x22
        public static let p: UInt32 = 0x23
        public static let `return`: UInt32 = 0x24
        public static let l: UInt32 = 0x25
        public static let j: UInt32 = 0x26
        public static let quote: UInt32 = 0x27
        public static let k: UInt32 = 0x28
        public static let semicolon: UInt32 = 0x29
        public static let backslash: UInt32 = 0x2A
        public static let comma: UInt32 = 0x2B
        public static let slash: UInt32 = 0x2C
        public static let n: UInt32 = 0x2D
        public static let m: UInt32 = 0x2E
        public static let period: UInt32 = 0x2F
        public static let tab: UInt32 = 0x30
        public static let space: UInt32 = 0x31
        public static let grave: UInt32 = 0x32
        public static let delete: UInt32 = 0x33
        public static let escape: UInt32 = 0x35
        public static let keypadEnter: UInt32 = 0x4C
        public static let forwardDelete: UInt32 = 0x75
        public static let f1: UInt32 = 0x7A
        public static let f2: UInt32 = 0x78
        public static let f3: UInt32 = 0x63
        public static let f4: UInt32 = 0x76
        public static let f5: UInt32 = 0x60
        public static let f6: UInt32 = 0x61
        public static let f7: UInt32 = 0x62
        public static let f8: UInt32 = 0x64
        public static let f9: UInt32 = 0x65
        public static let f10: UInt32 = 0x6D
        public static let f11: UInt32 = 0x67
        public static let f12: UInt32 = 0x6F
        public static let f13: UInt32 = 0x69
        public static let f14: UInt32 = 0x6B
        public static let f15: UInt32 = 0x71
        public static let f16: UInt32 = 0x6A
        public static let f17: UInt32 = 0x40
        public static let f18: UInt32 = 0x4F
        public static let f19: UInt32 = 0x50
        public static let f20: UInt32 = 0x5A
        public static let leftArrow: UInt32 = 0x7B
        public static let rightArrow: UInt32 = 0x7C
        public static let downArrow: UInt32 = 0x7D
        public static let upArrow: UInt32 = 0x7E
    }

    public let keyCode: UInt32
    public let modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// 默认截图快捷键：F1（kVK_F1 = 0x7A）。
    public static let defaultCapture = HotKeyDescriptor(keyCode: KeyCode.f1, modifiers: 0)
    /// 默认直接 OCR 识别快捷键：F2（kVK_F2 = 0x78）。
    public static let defaultCaptureOCR = HotKeyDescriptor(keyCode: KeyCode.f2, modifiers: 0)
    /// 默认贴图快捷键：F3（kVK_F3 = 0x63）。
    public static let defaultPin = HotKeyDescriptor(keyCode: KeyCode.f3, modifiers: 0)

    /// 返回指定全局快捷键动作的默认绑定（`nil` 表示默认未绑定，需由用户在设置页按需启用）。
    public static func defaultDescriptor(for action: HotKeyAction) -> HotKeyDescriptor? {
        switch action {
        case .capture: .defaultCapture
        case .captureOCR: .defaultCaptureOCR
        case .pinClipboard: .defaultPin
        case .capturePin, .captureAIRedact, .captureQuickSave, .captureAssistant, .captureFullscreen:
            nil
        }
    }

    /// 面向界面展示的快捷键文本（按 macOS 标准修饰键顺序 ⌃⌥⇧⌘ 拼接键名）。
    public var displayString: String {
        var result = ""
        if modifiers & Modifiers.control != 0 { result.append("⌃") }
        if modifiers & Modifiers.option != 0 { result.append("⌥") }
        if modifiers & Modifiers.shift != 0 { result.append("⇧") }
        if modifiers & Modifiers.command != 0 { result.append("⌘") }
        result.append(Self.keyDisplayName(for: keyCode))
        return result
    }

    private static func keyDisplayName(for keyCode: UInt32) -> String {
        switch keyCode {
        case KeyCode.a: "A"
        case KeyCode.b: "B"
        case KeyCode.c: "C"
        case KeyCode.d: "D"
        case KeyCode.e: "E"
        case KeyCode.f: "F"
        case KeyCode.g: "G"
        case KeyCode.h: "H"
        case KeyCode.i: "I"
        case KeyCode.j: "J"
        case KeyCode.k: "K"
        case KeyCode.l: "L"
        case KeyCode.m: "M"
        case KeyCode.n: "N"
        case KeyCode.o: "O"
        case KeyCode.p: "P"
        case KeyCode.q: "Q"
        case KeyCode.r: "R"
        case KeyCode.s: "S"
        case KeyCode.t: "T"
        case KeyCode.u: "U"
        case KeyCode.v: "V"
        case KeyCode.w: "W"
        case KeyCode.x: "X"
        case KeyCode.y: "Y"
        case KeyCode.z: "Z"
        case KeyCode.num0: "0"
        case KeyCode.num1: "1"
        case KeyCode.num2: "2"
        case KeyCode.num3: "3"
        case KeyCode.num4: "4"
        case KeyCode.num5: "5"
        case KeyCode.num6: "6"
        case KeyCode.num7: "7"
        case KeyCode.num8: "8"
        case KeyCode.num9: "9"
        case KeyCode.f1: "F1"
        case KeyCode.f2: "F2"
        case KeyCode.f3: "F3"
        case KeyCode.f4: "F4"
        case KeyCode.f5: "F5"
        case KeyCode.f6: "F6"
        case KeyCode.f7: "F7"
        case KeyCode.f8: "F8"
        case KeyCode.f9: "F9"
        case KeyCode.f10: "F10"
        case KeyCode.f11: "F11"
        case KeyCode.f12: "F12"
        case KeyCode.f13: "F13"
        case KeyCode.f14: "F14"
        case KeyCode.f15: "F15"
        case KeyCode.f16: "F16"
        case KeyCode.f17: "F17"
        case KeyCode.f18: "F18"
        case KeyCode.f19: "F19"
        case KeyCode.f20: "F20"
        case KeyCode.return: "↩"
        case KeyCode.tab: "⇥"
        case KeyCode.space: "Space"
        case KeyCode.delete: "⌫"
        case KeyCode.forwardDelete: "⌦"
        case KeyCode.escape: "⎋"
        case KeyCode.leftArrow: "←"
        case KeyCode.rightArrow: "→"
        case KeyCode.downArrow: "↓"
        case KeyCode.upArrow: "↑"
        case KeyCode.minus: "-"
        case KeyCode.equal: "="
        case KeyCode.leftBracket: "["
        case KeyCode.rightBracket: "]"
        case KeyCode.backslash: "\\"
        case KeyCode.semicolon: ";"
        case KeyCode.quote: "'"
        case KeyCode.comma: ","
        case KeyCode.period: "."
        case KeyCode.slash: "/"
        case KeyCode.grave: "`"
        default: String(format: "0x%02X", keyCode)
        }
    }
}

@MainActor
public protocol HotKeyRegistering: AnyObject {
    func register(
        action: HotKeyAction,
        descriptor: HotKeyDescriptor,
        handler: @escaping @MainActor @Sendable () -> Void
    ) throws
    /// 注册动作回调但不立即绑定全局热键，便于未启用动作后续在设置页随时录制生效。
    func setHandler(
        for action: HotKeyAction,
        handler: @escaping @MainActor @Sendable () -> Void
    )
    /// 运行时重绑或清空（传 `nil` 停用）已有动作的快捷键，保留其处理回调。
    func rebind(action: HotKeyAction, to descriptor: HotKeyDescriptor?) throws
    func unregister(action: HotKeyAction)
    func unregisterAll()
    /// 查询指定动作当前已成功注册的快捷键描述。
    func registeredDescriptor(for action: HotKeyAction) -> HotKeyDescriptor?
    /// 查询指定动作最近一次注册失败的错误（供设置页提示冲突）。
    func registrationError(for action: HotKeyAction) -> (any Error)?
}

@MainActor
public extension HotKeyRegistering {
    func setHandler(
        for action: HotKeyAction,
        handler: @escaping @MainActor @Sendable () -> Void
    ) {}

    func rebind(action: HotKeyAction, to descriptor: HotKeyDescriptor?) throws {}

    func registeredDescriptor(for action: HotKeyAction) -> HotKeyDescriptor? {
        nil
    }

    func registrationError(for action: HotKeyAction) -> (any Error)? {
        nil
    }
}
