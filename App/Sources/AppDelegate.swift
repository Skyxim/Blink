import AppKit
import BlinkCore

/// AppKit 生命周期代理：装配依赖、挂载菜单栏、注册全局快捷键、预热屏幕缓存与监听显示器变更。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let root = CompositionRoot()
    private var statusMenuController: StatusMenuController?
    private var screenParametersObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusMenuController = StatusMenuController(
            settingsStore: root.settingsStore,
            hasLastDocument: { [weak self] in
                self?.root.lastDocument != nil
            },
            onCapture: { [weak self] mode in
                self?.root.captureSession.triggerCapture(mode: mode)
            },
            onCaptureFullscreen: { [weak self] in
                self?.root.captureSession.triggerFullscreenCopy()
            },
            onPinClipboard: { [weak self] in
                self?.root.openPinFromClipboard()
            },
            onPinLastCapture: { [weak self] in
                self?.root.openPinLastDocument()
            },
            onOpenAssistantLastCapture: { [weak self] in
                self?.root.openAssistantLastDocument()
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

        registerHotKeys()
        observeScreenParameters()

        // 仅在已授予屏幕录制权限时预热 ScreenCaptureKit 显示器缓存，避免首次启动无故弹出系统权限提示。
        if root.permissionChecker.screenCaptureStatus() == .authorized {
            let capturer = root.screenCaptureService
            Task { await capturer.prewarm() }
        }

        BlinkLog.app.info("blink launched")
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            root.settingsWindowController.present()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
            self.screenParametersObserver = nil
        }
        root.captureSession.cancel()
        root.hotKeyCenter.unregisterAll()
    }

    private func registerHotKeys() {
        let settings = root.settingsStore.settings

        let handlers: [(HotKeyAction, @MainActor @Sendable () -> Void)] = [
            (.capture, { [weak self] in self?.root.captureSession.triggerCapture(mode: .standard) }),
            (.captureOCR, { [weak self] in self?.root.captureSession.triggerCapture(mode: .ocr) }),
            (.pinClipboard, { [weak self] in self?.root.openPinFromClipboard() }),
            (.capturePin, { [weak self] in self?.root.captureSession.triggerCapture(mode: .pin) }),
            (.captureAIRedact, { [weak self] in self?.root.captureSession.triggerCapture(mode: .aiRedact) }),
            (.captureQuickSave, { [weak self] in self?.root.captureSession.triggerCapture(mode: .quickSave) }),
            (.captureAssistant, { [weak self] in self?.root.captureSession.triggerCapture(mode: .assistant) }),
            (.captureFullscreen, { [weak self] in self?.root.captureSession.triggerFullscreenCopy() }),
        ]

        for (action, handler) in handlers {
            root.hotKeyCenter.setHandler(for: action, handler: handler)
            guard let descriptor = settings.hotKey(for: action) else { continue }
            do {
                try root.hotKeyCenter.register(action: action, descriptor: descriptor, handler: handler)
            } catch {
                BlinkLog.app.error("failed to register hotkey \(action.rawValue): \(error.localizedDescription)")
            }
        }
    }

    private func observeScreenParameters() {
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.root.captureSession.handleScreenParametersChanged()
                let capturer = self.root.screenCaptureService
                let authorized = (self.root.permissionChecker.screenCaptureStatus() == .authorized)
                await capturer.invalidateCache()
                if authorized {
                    await capturer.prewarm()
                }
            }
        }
    }
}
