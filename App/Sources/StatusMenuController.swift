import AppKit
import BlinkCore
import BlinkUI

/// 菜单栏状态图标与菜单控制器（纯 AppKit）。
@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let settingsStore: UserDefaultsSettingsStore
    private let hasLastDocument: () -> Bool
    private let onCapture: (CaptureMode) -> Void
    private let onCaptureFullscreen: () -> Void
    private let onPinClipboard: () -> Void
    private let onPinLastCapture: () -> Void
    private let onOpenAssistantLastCapture: () -> Void
    private let onOpenSettings: () -> Void
    private let onOpenOnboarding: () -> Void
    private let onQuit: () -> Void

    private var captureItem: NSMenuItem!
    private var captureOCRItem: NSMenuItem!
    private var pinClipboardItem: NSMenuItem!
    private var capturePinItem: NSMenuItem!
    private var captureAIRedactItem: NSMenuItem!
    private var captureQuickSaveItem: NSMenuItem!
    private var captureAssistantItem: NSMenuItem!
    private var captureFullscreenItem: NSMenuItem!
    private var pinLastItem: NSMenuItem!
    private var assistantLastItem: NSMenuItem!

    init(
        settingsStore: UserDefaultsSettingsStore,
        hasLastDocument: @escaping () -> Bool,
        onCapture: @escaping (CaptureMode) -> Void,
        onCaptureFullscreen: @escaping () -> Void,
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
        self.onCaptureFullscreen = onCaptureFullscreen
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
        captureOCRItem = makeItem(title: "直接 OCR 识别", action: #selector(handleCaptureOCR))
        pinClipboardItem = makeItem(title: "贴图剪贴板", action: #selector(handlePinClipboard))

        // 更多直达截图子菜单，保持顶层菜单栏简洁同时覆盖全部直达入口。
        let quickDirectMenu = NSMenu()
        quickDirectMenu.autoenablesItems = false
        capturePinItem = makeItem(title: "截屏并直接贴图", action: #selector(handleCapturePin))
        captureAIRedactItem = makeItem(title: "截屏并直接 AI 打码", action: #selector(handleCaptureAIRedact))
        captureQuickSaveItem = makeItem(title: "截屏并快速保存", action: #selector(handleCaptureQuickSave))
        captureAssistantItem = makeItem(title: "截屏并进辅助工作台", action: #selector(handleCaptureAssistant))
        captureFullscreenItem = makeItem(title: "截取当前屏幕并复制", action: #selector(handleCaptureFullscreen))
        quickDirectMenu.addItem(capturePinItem)
        quickDirectMenu.addItem(captureAIRedactItem)
        quickDirectMenu.addItem(captureQuickSaveItem)
        quickDirectMenu.addItem(captureAssistantItem)
        quickDirectMenu.addItem(.separator())
        quickDirectMenu.addItem(captureFullscreenItem)

        let quickDirectItem = NSMenuItem(title: "更多直达模式", action: nil, keyEquivalent: "")
        quickDirectItem.submenu = quickDirectMenu

        pinLastItem = makeItem(title: "贴图上次截图", action: #selector(handlePinLastCapture))
        assistantLastItem = makeItem(title: "在辅助窗口中打开上次截图", action: #selector(handleOpenAssistantLastCapture))

        menu.addItem(captureItem)
        menu.addItem(captureOCRItem)
        menu.addItem(pinClipboardItem)
        menu.addItem(quickDirectItem)
        menu.addItem(.separator())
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
        let settings = settingsStore.settings
        captureItem.title = Self.menuTitle("截图", hotKey: settings.captureHotKey)
        captureOCRItem.title = Self.menuTitle("直接 OCR 识别", hotKey: settings.captureOCRHotKey)
        pinClipboardItem.title = Self.menuTitle("贴图剪贴板", hotKey: settings.pinHotKey)
        capturePinItem.title = Self.menuTitle("截屏并直接贴图", hotKey: settings.capturePinHotKey)
        captureAIRedactItem.title = Self.menuTitle("截屏并直接 AI 打码", hotKey: settings.captureAIRedactHotKey)
        captureQuickSaveItem.title = Self.menuTitle("截屏并快速保存", hotKey: settings.captureQuickSaveHotKey)
        captureAssistantItem.title = Self.menuTitle("截屏并进辅助工作台", hotKey: settings.captureAssistantHotKey)
        captureFullscreenItem.title = Self.menuTitle("截取当前屏幕并复制", hotKey: settings.captureFullscreenHotKey)

        let available = hasLastDocument()
        pinLastItem.isEnabled = available
        assistantLastItem.isEnabled = available
    }

    private static func menuTitle(_ base: String, hotKey: HotKeyDescriptor?) -> String {
        guard let hotKey else { return base }
        return "\(base) (\(hotKey.displayString))"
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
        onCapture(.standard)
    }

    @objc private func handleCaptureOCR() {
        onCapture(.ocr)
    }

    @objc private func handleCapturePin() {
        onCapture(.pin)
    }

    @objc private func handleCaptureAIRedact() {
        onCapture(.aiRedact)
    }

    @objc private func handleCaptureQuickSave() {
        onCapture(.quickSave)
    }

    @objc private func handleCaptureAssistant() {
        onCapture(.assistant)
    }

    @objc private func handleCaptureFullscreen() {
        onCaptureFullscreen()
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
