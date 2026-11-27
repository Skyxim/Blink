import AppKit

/// 菜单栏状态图标与菜单控制器。
final class StatusMenuController: NSObject {
    private let statusItem: NSStatusItem
    private let onCapture: () -> Void
    private let onOpenSettings: () -> Void
    private let onOpenOnboarding: () -> Void
    private let onQuit: () -> Void

    init(
        onCapture: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onOpenOnboarding: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.onCapture = onCapture
        self.onOpenSettings = onOpenSettings
        self.onOpenOnboarding = onOpenOnboarding
        self.onQuit = onQuit
        super.init()
        configureStatusItem()
    }

    private func configureStatusItem() {
        if let button = statusItem.button {
            button.image = NSImage(
                systemSymbolName: "viewfinder.rectangular",
                accessibilityDescription: "Mosa"
            )
        }

        let menu = NSMenu()
        menu.addItem(makeItem(title: "截图 (F1)", action: #selector(handleCapture)))
        menu.addItem(.separator())
        menu.addItem(makeItem(title: "权限检查…", action: #selector(handleOnboarding)))
        menu.addItem(makeItem(title: "设置…", action: #selector(handleSettings), keyEquivalent: ","))
        menu.addItem(.separator())
        menu.addItem(makeItem(title: "退出 Mosa", action: #selector(handleQuit), keyEquivalent: "q"))

        statusItem.menu = menu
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
