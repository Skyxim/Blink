import AppKit
import MosaCore
import SwiftUI

/// 权限引导窗口控制器（AppKit 窗口壳 + SwiftUI 表单内容）。
public final class PermissionOnboardingWindowController: NSWindowController {
    private let permissionChecker: PermissionChecking

    public init(permissionChecker: PermissionChecking) {
        self.permissionChecker = permissionChecker
        let rootView = PermissionOnboardingView(permissionChecker: permissionChecker)
        let hostingController = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Mosa 权限引导"
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 440, height: 280))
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

private struct PermissionOnboardingView: View {
    let permissionChecker: PermissionChecking
    @State private var screenStatus: PermissionStatus = .denied
    @State private var accessibilityStatus: PermissionStatus = .denied

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("开始使用 Mosa 前需要授予系统权限")
                .font(.headline)

            permissionRow(
                title: "屏幕录制（必需）",
                description: "用于极速定格截屏、OCR 与本地 AI 打码。",
                status: screenStatus
            ) {
                permissionChecker.requestScreenCaptureAccess()
                refreshStatus()
            }

            permissionRow(
                title: "辅助功能（可选）",
                description: "用于窗口内细粒度 UI 元素吸附；未授权时自动降级为窗口级吸附。",
                status: accessibilityStatus
            ) {
                permissionChecker.requestAccessibilityAccess(prompt: true)
                refreshStatus()
            }

            Spacer()

            HStack {
                Text("授予屏幕录制权限后可能需要重启 Mosa 生效。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("刷新状态") {
                    refreshStatus()
                }
            }
        }
        .padding(20)
        .onAppear {
            refreshStatus()
        }
    }

    private func permissionRow(
        title: String,
        description: String,
        status: PermissionStatus,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if status == .authorized {
                Label("已授权", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.caption.weight(.medium))
            } else {
                Button("前往授权", action: action)
            }
        }
    }

    private func refreshStatus() {
        screenStatus = permissionChecker.screenCaptureStatus()
        accessibilityStatus = permissionChecker.accessibilityStatus()
    }
}
