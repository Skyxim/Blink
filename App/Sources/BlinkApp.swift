import AppKit

/// Blink 主入口（纯 AppKit 驱动，LSUIElement 菜单栏常驻模式）。
@main
enum BlinkEntry {
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        application.run()
    }
}
