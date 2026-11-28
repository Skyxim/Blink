import AppKit
import BlinkCore
import SwiftUI

/// 权限引导窗口控制器（AppKit `.fullSizeContentView` 窗口壳 + SwiftUI 现代圆角卡片内容）。
@MainActor
public final class PermissionOnboardingWindowController: NSWindowController {
    private let permissionChecker: PermissionChecking

    public init(permissionChecker: PermissionChecking) {
        self.permissionChecker = permissionChecker
        let rootView = PermissionOnboardingView(permissionChecker: permissionChecker)
        let hostingController = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Blink 权限引导"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.setContentSize(NSSize(width: 500, height: 360))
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

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var screenStatus: PermissionStatus = .denied
    @State private var accessibilityStatus: PermissionStatus = .denied

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 顶部引导标头
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0x34 / 255.0, green: 0xC7 / 255.0, blue: 0x59 / 255.0),
                                    Color(red: 0x1E / 255.0, green: 0x9E / 255.0, blue: 0x44 / 255.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(width: 38, height: 38)
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("授予系统权限以启用 Blink")
                        .font(.system(size: 16, weight: .semibold))
                    Text(
                        screenStatus == .authorized
                            ? "核心屏幕录制权限已就绪，可随时使用快捷键截屏。"
                            : "截屏与本地隐私打码全部在设备离线运行，仅需授予屏幕录制权限。"
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 14)

            // 14pt 连续圆角分组卡片
            VStack(spacing: 0) {
                permissionRow(
                    symbol: "record.circle",
                    symbolTint: Color(nsColor: BlinkColor.infoCalm),
                    title: "屏幕录制（必需）",
                    description: "用于极速多屏定格截屏、Vision OCR 与本地 AI 隐私打码。",
                    status: screenStatus,
                    onRequest: {
                        permissionChecker.requestScreenCaptureAccess()
                        BlinkSystemSettingsHelper.openScreenCapturePrivacy()
                        refreshStatus()
                    },
                    onOpenSettings: {
                        BlinkSystemSettingsHelper.openScreenCapturePrivacy()
                    }
                )

                Divider()
                    .opacity(0.45)
                    .padding(.leading, 16)

                permissionRow(
                    symbol: "cursorarrow.rays",
                    symbolTint: Color(nsColor: BlinkColor.aiIndigo),
                    title: "辅助功能（可选增强）",
                    description: "用于窗口内细粒度 UI 元素吸附；未授权时自动降级为窗口级吸附。",
                    status: accessibilityStatus,
                    onRequest: {
                        permissionChecker.requestAccessibilityAccess(prompt: true)
                        refreshStatus()
                    },
                    onOpenSettings: {
                        BlinkSystemSettingsHelper.openAccessibilityPrivacy()
                    }
                )
            }
            .background(
                RoundedRectangle(cornerRadius: BlinkRadius.cardLarge, style: .continuous)
                    .fill(
                        reduceTransparency
                            ? Color(nsColor: .controlBackgroundColor)
                            : Color(nsColor: BlinkColor.cardSurface)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: BlinkRadius.cardLarge, style: .continuous)
                    .strokeBorder(
                        reduceTransparency
                            ? Color(nsColor: .separatorColor)
                            : Color(nsColor: BlinkColor.cardBorder),
                        lineWidth: reduceTransparency ? 1.0 : 0.5
                    )
            )

            Spacer(minLength: 0)

            HStack(spacing: 12) {
                Label("授予屏幕录制权限后，macOS 可能需要重启 Blink 方可生效", systemImage: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("刷新状态") {
                    refreshStatus()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 20)
        .padding(.top, 16)
        .onAppear {
            refreshStatus()
        }
    }

    private func permissionRow(
        symbol: String,
        symbolTint: Color,
        title: String,
        description: String,
        status: PermissionStatus,
        onRequest: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                    .fill(symbolTint.opacity(0.12))
                    .frame(width: 32, height: 32)
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(symbolTint)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(description)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if status == .authorized {
                Label("已授权", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(nsColor: BlinkColor.readyGreen))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color(nsColor: BlinkColor.readyGreen).opacity(0.14), in: Capsule())
            } else {
                HStack(spacing: 6) {
                    Button("请求授权", action: onRequest)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button("系统设置…", action: onOpenSettings)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func refreshStatus() {
        screenStatus = permissionChecker.screenCaptureStatus()
        accessibilityStatus = permissionChecker.accessibilityStatus()
    }
}
