import AppKit
import BlinkCore
import BlinkUI

/// 菜单栏状态图标与菜单控制器（纯 AppKit）。
@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let settingsStore: UserDefaultsSettingsStore
    private let hasLastDocument: () -> Bool
    private let onCapture: () -> Void
    private let onPinClipboard: () -> Void
    private let onPinLastCapture: () -> Void
    private let onOpenAssistantLastCapture: () -> Void
    private let onOpenSettings: () -> Void
    private let onOpenOnboarding: () -> Void
    private let onQuit: () -> Void

    private var captureItem: NSMenuItem!
    private var pinClipboardItem: NSMenuItem!
    private var pinLastItem: NSMenuItem!
    private var assistantLastItem: NSMenuItem!

    init(
        settingsStore: UserDefaultsSettingsStore,
        hasLastDocument: @escaping () -> Bool,
        onCapture: @escaping () -> Void,
        onPinClipboard: @escaping () -> Void,
        onPinLastCapture: @escaping () -> Void,
        onOpenAssistantLastCapture: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onOpenOnboarding: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.settingsStore = settingsStore
        self.hasLastDocument = hasLastDocument
        self.onCapture = onCapture
        self.onPinClipboard = onPinClipboard
        self.onPinLastCapture = onPinLastCapture
        self.onOpenAssistantLastCapture = onOpenAssistantLastCapture
        self.onOpenSettings = onOpenSettings
        self.onOpenOnboarding = onOpenOnboarding
        self.onQuit = onQuit
        super.init()
        configureStatusItem()
    }

    private func configureStatusItem() {
        if let button = statusItem.button {
            let icon = BlinkBrandIcon.makeMenuBarIcon()
            icon.accessibilityDescription = "Blink"
            button.image = icon
        }

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self

        captureItem = makeItem(title: "截图", action: #selector(handleCapture))
        pinClipboardItem = makeItem(title: "贴图剪贴板", action: #selector(handlePinClipboard))
        pinLastItem = makeItem(title: "贴图上次截图", action: #selector(handlePinLastCapture))
        assistantLastItem = makeItem(title: "在辅助窗口中打开上次截图", action: #selector(handleOpenAssistantLastCapture))

        menu.addItem(captureItem)
        menu.addItem(pinClipboardItem)
        menu.addItem(pinLastItem)
        menu.addItem(assistantLastItem)
        menu.addItem(.separator())
        menu.addItem(makeItem(title: "权限检查…", action: #selector(handleOnboarding)))
        menu.addItem(makeItem(title: "设置…", action: #selector(handleSettings), keyEquivalent: ","))
        menu.addItem(.separator())
        menu.addItem(makeItem(title: "退出 Blink", action: #selector(handleQuit), keyEquivalent: "q"))

        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        let captureKey = settingsStore.settings.captureHotKey.displayString
        let pinKey = settingsStore.settings.pinHotKey.displayString
        captureItem.title = "截图 (\(captureKey))"
        pinClipboardItem.title = "贴图剪贴板 (\(pinKey))"

        let available = hasLastDocument()
        pinLastItem.isEnabled = available
        assistantLastItem.isEnabled = available
    }

    private func makeItem(
        title: String,
        action: Selector,
        keyEquivalent: String = ""
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        return item
    }

    @objc private func handleCapture() {
        onCapture()
    }

    @objc private func handlePinClipboard() {
        onPinClipboard()
    }

    @objc private func handlePinLastCapture() {
        onPinLastCapture()
    }

    @objc private func handleOpenAssistantLastCapture() {
        onOpenAssistantLastCapture()
    }

    @objc private func handleSettings() {
        onOpenSettings()
    }

    @objc private func handleOnboarding() {
        onOpenOnboarding()
    }

    @objc private func handleQuit() {
        onQuit()
    }
}
