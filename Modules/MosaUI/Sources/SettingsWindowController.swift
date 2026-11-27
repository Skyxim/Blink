import AppKit
import MosaCore
import SwiftUI

/// 设置窗口控制器（AppKit 窗口壳 + SwiftUI 设置页）。
public final class SettingsWindowController: NSWindowController {
    public init(permissionChecker: PermissionChecking) {
        let hostingController = NSHostingController(
            rootView: SettingsRootView(permissionChecker: permissionChecker)
        )
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Mosa 设置"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 520, height: 340))
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func present() {
        NSApp.activate()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct SettingsRootView: View {
    let permissionChecker: PermissionChecking

    var body: some View {
        TabView {
            Form {
                LabeledContent("截图快捷键", value: "F1")
                LabeledContent("贴图快捷键", value: "F3")
            }
            .formStyle(.grouped)
            .tabItem {
                Label("通用", systemImage: "gearshape")
            }

            Form {
                LabeledContent("本地 AI 引擎", value: "Apple Foundation Models")
                Text("结构化规则开关与自定义打码 Prompt 预设将在 Phase 2–3 接入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .tabItem {
                Label("打码与 AI", systemImage: "eye.slash")
            }

            Form {
                LabeledContent(
                    "屏幕录制",
                    value: permissionChecker.screenCaptureStatus() == .authorized ? "已授权" : "未授权"
                )
                LabeledContent(
                    "辅助功能",
                    value: permissionChecker.accessibilityStatus() == .authorized ? "已授权" : "未授权"
                )
            }
            .formStyle(.grouped)
            .tabItem {
                Label("权限", systemImage: "lock.shield")
            }
        }
        .padding(12)
    }
}
