import AppKit
import MosaCore

/// AppKit 生命周期代理：装配依赖、挂载菜单栏与全局快捷键。
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let root = CompositionRoot()
    private var statusMenuController: StatusMenuController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusMenuController = StatusMenuController(
            onCapture: { [weak self] in
                self?.root.captureSession.triggerCapture()
            },
            onOpenSettings: { [weak self] in
                self?.root.settingsWindowController.present()
            },
            onOpenOnboarding: { [weak self] in
                self?.root.onboardingWindowController.present()
            },
            onQuit: {
                NSApp.terminate(nil)
            }
        )

        registerDefaultHotKeys()
        MosaLog.app.info("Mosa launched")
    }

    func applicationWillTerminate(_ notification: Notification) {
        root.captureSession.cancel()
        root.hotKeyRegister.unregisterAll()
    }

    private func registerDefaultHotKeys() {
        do {
            try root.hotKeyRegister.register(
                action: .capture,
                descriptor: .defaultCapture
            ) { [weak self] in
                self?.root.captureSession.triggerCapture()
            }
        } catch {
            MosaLog.app.error("failed to register default capture hotkey: \(error.localizedDescription)")
        }
    }
}
