import AppKit
import BlinkCapture
import BlinkCore
import BlinkRedaction
import ServiceManagement
import SwiftUI

/// 设置窗口控制器（AppKit `.fullSizeContentView` 透明标题栏窗口壳 + SwiftUI `NavigationSplitView` 原生 Liquid Glass 布局）。
@MainActor
public final class SettingsWindowController: NSWindowController {
    public init(
        settingsStore: UserDefaultsSettingsStore,
        presetStore: PromptPresetStore,
        hotKeyRegister: HotKeyRegistering,
        permissionChecker: PermissionChecking,
        semanticRouter: SemanticEngineRouter = SemanticEngineRouter(),
        embeddedModelManager: (any EmbeddedModelManaging)? = nil,
        secretStore: any SecretStoring = KeychainSecretStore(),
        onRebindHotKey: @escaping (HotKeyAction, HotKeyDescriptor?) -> (any Error)?
    ) {
        let rootView = SettingsRootView(
            settingsStore: settingsStore,
            presetStore: presetStore,
            hotKeyRegister: hotKeyRegister,
            permissionChecker: permissionChecker,
            semanticRouter: semanticRouter,
            embeddedModelManager: embeddedModelManager,
            secretStore: secretStore,
            onRebindHotKey: onRebindHotKey
        )
        let hostingController = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Blink 设置"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 780, height: 560))
        window.minSize = NSSize(width: 700, height: 480)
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

// MARK: - 侧栏导航枚举

private enum SettingsPane: String, CaseIterable, Identifiable, Hashable {
    case general
    case shortcuts
    case rules
    case aiPresets
    case permissions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "通用"
        case .shortcuts: "快捷键"
        case .rules: "打码规则"
        case .aiPresets: "AI 与预设"
        case .permissions: "权限"
        }
    }

    var symbolName: String {
        switch self {
        case .general: "gearshape.fill"
        case .shortcuts: "keyboard.fill"
        case .rules: "eye.slash.fill"
        case .aiPresets: "wand.and.sparkles"
        case .permissions: "lock.shield.fill"
        }
    }

    var badgeGradient: LinearGradient {
        let colors: [Color] = switch self {
        case .general:
            [Color(hex: 0x8E939E), Color(hex: 0x636873)]
        case .shortcuts:
            [Color(hex: 0xF59E0B), Color(hex: 0xD97706)]
        case .rules:
            [Color(hex: 0x3B82F6), Color(hex: 0x1D4ED8)]
        case .aiPresets:
            [Color(hex: 0x7C6AF2), Color(hex: 0x5842D8)]
        case .permissions:
            [Color(hex: 0x34C759), Color(hex: 0x1E9E44)]
        }
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }
}

// MARK: - 主分栏根视图

private struct SettingsRootView: View {
    let settingsStore: UserDefaultsSettingsStore
    let presetStore: PromptPresetStore
    let hotKeyRegister: HotKeyRegistering
    let permissionChecker: PermissionChecking
    let semanticRouter: SemanticEngineRouter
    let embeddedModelManager: (any EmbeddedModelManaging)?
    let secretStore: any SecretStoring
    let onRebindHotKey: (HotKeyAction, HotKeyDescriptor?) -> (any Error)?

    @State private var selectedPane: SettingsPane? = .general

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(SettingsPane.allCases, selection: $selectedPane) { pane in
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: BlinkRadius.badge, style: .continuous)
                            .fill(pane.badgeGradient)
                            .frame(width: 24, height: 24)
                        Image(systemName: pane.symbolName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                    Text(pane.title)
                        .font(.system(size: 13, weight: .regular))
                }
                .padding(.vertical, 3)
                .tag(pane)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 200, ideal: 200, max: 200)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text((selectedPane ?? .general).title)
                        .font(.system(size: 18, weight: .semibold))

                    switch selectedPane ?? .general {
                    case .general:
                        GeneralSettingsPage(
                            settingsStore: settingsStore,
                            hotKeyRegister: hotKeyRegister,
                            onOpenShortcuts: { selectedPane = .shortcuts }
                        )
                    case .shortcuts:
                        ShortcutsSettingsPage(
                            settingsStore: settingsStore,
                            hotKeyRegister: hotKeyRegister,
                            onRebindHotKey: onRebindHotKey
                        )
                    case .rules:
                        RedactionRulesSettingsPage(settingsStore: settingsStore)
                    case .aiPresets:
                        AIPresetsSettingsPage(
                            settingsStore: settingsStore,
                            presetStore: presetStore,
                            semanticRouter: semanticRouter,
                            embeddedModelManager: embeddedModelManager,
                            secretStore: secretStore
                        )
                    case .permissions:
                        PermissionsSettingsPage(permissionChecker: permissionChecker)
                    }
                }
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(EdgeInsets(top: 20, leading: 28, bottom: 28, trailing: 28))
            }
            .frame(minWidth: 520)
        }
    }
}

// MARK: - 通用圆角卡片与排版组件

private struct SettingsCard<Content: View>: View {
    let title: String?
    let trailing: AnyView?
    @ViewBuilder let content: Content

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(
        title: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.trailing = nil
        self.content = content()
    }

    init<Trailing: View>(
        title: String,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.trailing = AnyView(trailing())
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    if let trailing {
                        trailing
                    }
                }
                .padding(.horizontal, 4)
            }

            VStack(alignment: .leading, spacing: 0) {
                content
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
        }
    }
}

private struct SettingsRowDivider: View {
    var body: some View {
        Divider()
            .opacity(0.45)
            .padding(.leading, 16)
    }
}

private struct SettingsStatusPill: View {
    let title: String
    let tint: Color

    var body: some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

private struct KeycapBadge: View {
    let label: String
    let shortcut: String?
    var isRecording: Bool = false
    var hasConflict: Bool = false
    var onTap: (() -> Void)?

    private var isUnassigned: Bool {
        !isRecording && shortcut == nil
    }

    var body: some View {
        let content = HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            HStack(spacing: 3) {
                if hasConflict {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Color(nsColor: BlinkColor.dangerRed))
                }
                Text(isRecording ? "录制中…" : (shortcut ?? "未设置"))
                    .font(.system(size: 11, weight: isUnassigned ? .regular : .semibold, design: (isRecording || isUnassigned) ? .default : .monospaced))
                    .foregroundStyle(
                        isRecording
                            ? Color.accentColor
                            : (hasConflict ? Color(nsColor: BlinkColor.dangerRed) : (isUnassigned ? Color.secondary : Color.primary))
                    )
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                isRecording
                    ? Color.accentColor.opacity(0.14)
                    : (hasConflict ? Color(nsColor: BlinkColor.dangerRed).opacity(0.12) : Color.primary.opacity(isUnassigned ? 0.04 : 0.08)),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(
                        isRecording
                            ? Color.accentColor.opacity(0.7)
                            : (hasConflict ? Color(nsColor: BlinkColor.dangerRed).opacity(0.55) : Color.clear),
                        lineWidth: 0.9
                    )
            )
        }

        if let onTap {
            Button(action: onTap) {
                content
            }
            .buttonStyle(.plain)
            .help("前往「快捷键」修改\(label)快捷键")
        } else {
            content
        }
    }
}

private extension HotKeyAction {
    static let coreActions: [HotKeyAction] = [.capture, .captureOCR, .pinClipboard]
    static let directActions: [HotKeyAction] = [
        .capturePin,
        .captureAIRedact,
        .captureQuickSave,
        .captureAssistant,
        .captureFullscreen,
    ]

    var settingsTitle: String {
        switch self {
        case .capture: "标准截屏"
        case .captureOCR: "直接 OCR 识别"
        case .pinClipboard: "贴图剪贴板"
        case .capturePin: "截屏并直接贴图"
        case .captureAIRedact: "截屏并直接 AI 打码"
        case .captureQuickSave: "截屏并快速保存"
        case .captureAssistant: "截屏并进辅助工作台"
        case .captureFullscreen: "截取当前屏幕并复制"
        }
    }

    var settingsSubtitle: String {
        switch self {
        case .capture: "全局呼出全屏定格选区与快速打码工具栏，支持组合键或功能键"
        case .captureOCR: "框选区域或单击吸附窗口后自动提取纯文本并复制到剪贴板"
        case .pinClipboard: "将当前剪贴板图像直接悬浮置顶显示，支持组合键或功能键"
        case .capturePin: "框选区域或单击吸附窗口后直接生成置顶贴图窗口"
        case .captureAIRedact: "框选区域或单击吸附窗口后立即运行完整 AI 隐私打码"
        case .captureQuickSave: "框选区域或单击吸附窗口后直接保存到默认保存目录"
        case .captureAssistant: "框选区域或单击吸附窗口后直接打开辅助精细编辑窗口"
        case .captureFullscreen: "免框选，立即捕获当前鼠标所在显示器完整画面到剪贴板"
        }
    }
}

/// 快捷键常用组合键预设项。
private struct HotKeyQuickPreset: Identifiable, Hashable {
    let descriptor: HotKeyDescriptor
    let note: String?

    var id: HotKeyDescriptor { descriptor }

    var menuTitle: String {
        if let note, !note.isEmpty {
            return "\(descriptor.displayString)（\(note)）"
        }
        return descriptor.displayString
    }

    static func presets(for action: HotKeyAction) -> [HotKeyQuickPreset] {
        switch action {
        case .capture:
            return [
                HotKeyQuickPreset(descriptor: .defaultCapture, note: "默认"),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(keyCode: HotKeyDescriptor.KeyCode.a, modifiers: HotKeyDescriptor.Modifiers.option),
                    note: "顺手单手"
                ),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.a,
                        modifiers: HotKeyDescriptor.Modifiers.command | HotKeyDescriptor.Modifiers.shift
                    ),
                    note: "常用组合"
                ),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.a,
                        modifiers: HotKeyDescriptor.Modifiers.control | HotKeyDescriptor.Modifiers.shift
                    ),
                    note: "低冲突"
                ),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(keyCode: HotKeyDescriptor.KeyCode.num1, modifiers: HotKeyDescriptor.Modifiers.option),
                    note: "数字组合"
                ),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.num2,
                        modifiers: HotKeyDescriptor.Modifiers.command | HotKeyDescriptor.Modifiers.shift
                    ),
                    note: "数字组合"
                ),
            ]

        case .captureOCR:
            return [
                HotKeyQuickPreset(descriptor: .defaultCaptureOCR, note: "默认"),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.o,
                        modifiers: HotKeyDescriptor.Modifiers.control | HotKeyDescriptor.Modifiers.shift
                    ),
                    note: "低冲突"
                ),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.o,
                        modifiers: HotKeyDescriptor.Modifiers.command | HotKeyDescriptor.Modifiers.shift
                    ),
                    note: "常用组合"
                ),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(keyCode: HotKeyDescriptor.KeyCode.num2, modifiers: HotKeyDescriptor.Modifiers.option),
                    note: "数字组合"
                ),
            ]

        case .pinClipboard:
            return [
                HotKeyQuickPreset(descriptor: .defaultPin, note: "默认"),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(keyCode: HotKeyDescriptor.KeyCode.s, modifiers: HotKeyDescriptor.Modifiers.option),
                    note: "顺手单手"
                ),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.t,
                        modifiers: HotKeyDescriptor.Modifiers.command | HotKeyDescriptor.Modifiers.shift
                    ),
                    note: "常用组合"
                ),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(keyCode: HotKeyDescriptor.KeyCode.num3, modifiers: HotKeyDescriptor.Modifiers.option),
                    note: "数字组合"
                ),
            ]

        case .capturePin:
            return [
                HotKeyQuickPreset(descriptor: HotKeyDescriptor(keyCode: HotKeyDescriptor.KeyCode.f4, modifiers: 0), note: "功能键"),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.p,
                        modifiers: HotKeyDescriptor.Modifiers.control | HotKeyDescriptor.Modifiers.shift
                    ),
                    note: "低冲突"
                ),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.p,
                        modifiers: HotKeyDescriptor.Modifiers.option | HotKeyDescriptor.Modifiers.command
                    ),
                    note: "组合键"
                ),
            ]

        case .captureAIRedact:
            return [
                HotKeyQuickPreset(descriptor: HotKeyDescriptor(keyCode: HotKeyDescriptor.KeyCode.f5, modifiers: 0), note: "功能键"),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.d,
                        modifiers: HotKeyDescriptor.Modifiers.control | HotKeyDescriptor.Modifiers.shift
                    ),
                    note: "低冲突"
                ),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.d,
                        modifiers: HotKeyDescriptor.Modifiers.option | HotKeyDescriptor.Modifiers.command
                    ),
                    note: "组合键"
                ),
            ]

        case .captureQuickSave:
            return [
                HotKeyQuickPreset(descriptor: HotKeyDescriptor(keyCode: HotKeyDescriptor.KeyCode.f6, modifiers: 0), note: "功能键"),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.s,
                        modifiers: HotKeyDescriptor.Modifiers.control | HotKeyDescriptor.Modifiers.shift
                    ),
                    note: "低冲突"
                ),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.s,
                        modifiers: HotKeyDescriptor.Modifiers.option | HotKeyDescriptor.Modifiers.command
                    ),
                    note: "组合键"
                ),
            ]

        case .captureAssistant:
            return [
                HotKeyQuickPreset(descriptor: HotKeyDescriptor(keyCode: HotKeyDescriptor.KeyCode.f7, modifiers: 0), note: "功能键"),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.e,
                        modifiers: HotKeyDescriptor.Modifiers.control | HotKeyDescriptor.Modifiers.shift
                    ),
                    note: "低冲突"
                ),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.e,
                        modifiers: HotKeyDescriptor.Modifiers.option | HotKeyDescriptor.Modifiers.command
                    ),
                    note: "组合键"
                ),
            ]

        case .captureFullscreen:
            return [
                HotKeyQuickPreset(descriptor: HotKeyDescriptor(keyCode: HotKeyDescriptor.KeyCode.f8, modifiers: 0), note: "功能键"),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.f,
                        modifiers: HotKeyDescriptor.Modifiers.control | HotKeyDescriptor.Modifiers.shift
                    ),
                    note: "低冲突"
                ),
                HotKeyQuickPreset(
                    descriptor: HotKeyDescriptor(
                        keyCode: HotKeyDescriptor.KeyCode.f,
                        modifiers: HotKeyDescriptor.Modifiers.option | HotKeyDescriptor.Modifiers.command
                    ),
                    note: "组合键"
                ),
            ]
        }
    }
}

// MARK: - 1. 通用设置页

private struct GeneralSettingsPage: View {
    let settingsStore: UserDefaultsSettingsStore
    let hotKeyRegister: HotKeyRegistering
    let onOpenShortcuts: () -> Void

    @State private var launchAtLoginError: String?

    private var enabledGlobalHotKeyCount: Int {
        HotKeyAction.allCases.filter { settingsStore.settings.hotKey(for: $0) != nil }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 顶部状态摘要卡片
            SettingsCard {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color(hex: 0x3B82F6), Color(hex: 0x5E5CE6)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 36, height: 36)
                        Image(systemName: "viewfinder.rectangular")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Blink 极速截屏与隐私打码")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text("离线本地检测与多后端 AI 语义审查")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    HStack(spacing: 8) {
                        KeycapBadge(
                            label: "截屏",
                            shortcut: settingsStore.settings.captureHotKey?.displayString,
                            hasConflict: hotKeyRegister.registrationError(for: .capture) != nil,
                            onTap: onOpenShortcuts
                        )
                        KeycapBadge(
                            label: "OCR",
                            shortcut: settingsStore.settings.captureOCRHotKey?.displayString,
                            hasConflict: hotKeyRegister.registrationError(for: .captureOCR) != nil,
                            onTap: onOpenShortcuts
                        )
                        KeycapBadge(
                            label: "贴图",
                            shortcut: settingsStore.settings.pinHotKey?.displayString,
                            hasConflict: hotKeyRegister.registrationError(for: .pinClipboard) != nil,
                            onTap: onOpenShortcuts
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }

            // 卡片 1：启动与快捷键入口
            SettingsCard(title: "启动与呼出") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("开机自动启动 Blink")
                                .font(.system(size: 13))
                            Text("登录后常驻菜单栏，随时通过全局快捷键呼出")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { settingsStore.settings.launchAtLogin },
                                set: { toggleLaunchAtLogin($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                    }

                    if let launchAtLoginError {
                        Label(launchAtLoginError, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(nsColor: BlinkColor.warnAmber))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                SettingsRowDivider()

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("全局与截图内快捷键")
                            .font(.system(size: 13))
                        Text("已启用 \(enabledGlobalHotKeyCount)/\(HotKeyAction.allCases.count) 项全局热键，支持自定义录制、停用与速查表")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("管理快捷键…") {
                        onOpenShortcuts()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
            }

            // 卡片 2：截图与打码
            SettingsCard(title: "截图与打码") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("选区后自动快速打码")
                            .font(.system(size: 13))
                        Text("框选后自动毫秒级遮蔽人脸、二维码、手机号、密钥与常见实体，点击可取消")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { settingsStore.settings.autoFastRedactOnSelection },
                            set: { value in settingsStore.update { $0.autoFastRedactOnSelection = value } }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                SettingsRowDivider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("默认打码风格")
                            .font(.system(size: 13))
                        Text("作用于自动打码与手动打码笔")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker(
                        "默认打码风格",
                        selection: Binding(
                            get: { settingsStore.settings.defaultRedactionStyle },
                            set: { value in settingsStore.update { $0.defaultRedactionStyle = value } }
                        )
                    ) {
                        ForEach(RedactionStyle.allDisplayCases, id: \.self) { style in
                            Text(style.localizedDisplayName).tag(style)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                SettingsRowDivider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("所有类型统一使用默认风格")
                            .font(.system(size: 13))
                        Text("开启后人脸、二维码、文本与 AI 打码统一风格；关闭后按敏感类型自动区分")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { settingsStore.settings.unifyRedactionStyle },
                            set: { value in settingsStore.update { $0.unifyRedactionStyle = value } }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                SettingsRowDivider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("截屏时包含鼠标指针")
                            .font(.system(size: 13))
                        Text("适用于录制操作指引与界面演示截图")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { settingsStore.settings.showsCursorInCapture },
                            set: { value in settingsStore.update { $0.showsCursorInCapture = value } }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                SettingsRowDivider()

                HStack {
                    Text("默认保存格式")
                        .font(.system(size: 13))
                    Spacer()
                    Picker(
                        "默认保存格式",
                        selection: Binding(
                            get: { settingsStore.settings.defaultExportFormat },
                            set: { value in settingsStore.update { $0.defaultExportFormat = value } }
                        )
                    ) {
                        ForEach(ExportImageFormat.allCases, id: \.self) { format in
                            Text(format.displayName).tag(format)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                SettingsRowDivider()

                HStack(spacing: 10) {
                    Text("默认保存路径")
                        .font(.system(size: 13))
                    Spacer(minLength: 16)
                    Image(systemName: "folder.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text(settingsStore.settings.defaultSaveDirectoryPath)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 260, alignment: .trailing)
                    Button("更改…") {
                        chooseSaveDirectory()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
            }
        }
        .onAppear {
            syncLaunchAtLoginStatus()
        }
    }

    private func syncLaunchAtLoginStatus() {
        let isEnabled = (SMAppService.mainApp.status == .enabled)
        if settingsStore.settings.launchAtLogin != isEnabled {
            settingsStore.update { $0.launchAtLogin = isEnabled }
        }
    }

    private func toggleLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            settingsStore.update { $0.launchAtLogin = enabled }
        } catch {
            BlinkLog.ui.error("failed to update launch at login: \(error.localizedDescription)")
            launchAtLoginError = "更新开机启动失败：\(error.localizedDescription)"
            settingsStore.update { $0.launchAtLogin = (SMAppService.mainApp.status == .enabled) }
        }
    }

    private func chooseSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = settingsStore.settings.defaultSaveDirectoryURL
        if panel.runModal() == .OK, let url = panel.url {
            settingsStore.update { $0.defaultSaveDirectoryPath = url.path(percentEncoded: false) }
        }
    }
}

// MARK: - 1.5 快捷键管理与速查表页

private struct ShortcutsSettingsPage: View {
    let settingsStore: UserDefaultsSettingsStore
    let hotKeyRegister: HotKeyRegistering
    let onRebindHotKey: (HotKeyAction, HotKeyDescriptor?) -> (any Error)?

    @State private var hotKeyErrors: [HotKeyAction: String] = [:]
    @State private var recordingAction: HotKeyAction?

    private var enabledCount: Int {
        HotKeyAction.allCases.filter { settingsStore.settings.hotKey(for: $0) != nil }.count
    }

    private var hasAnyNonDefaultHotKey: Bool {
        HotKeyAction.allCases.contains { action in
            settingsStore.settings.hotKey(for: action) != HotKeyDescriptor.defaultDescriptor(for: action)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 顶部状态摘要卡片
            SettingsCard {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                            .fill(Color(nsColor: BlinkColor.warnAmber).opacity(0.16))
                            .frame(width: 34, height: 34)
                        Image(systemName: "keyboard.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color(nsColor: BlinkColor.warnAmber))
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("已启用 \(enabledCount)/\(HotKeyAction.allCases.count) 项全局直达热键")
                            .font(.system(size: 13, weight: .semibold))
                        Text("点击任意键帽即可录制，录制时按 ⌫ 或点击右侧清除可停用该热键")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if hasAnyNonDefaultHotKey {
                        Button("全部恢复默认") {
                            recordingAction = nil
                            restoreAllDefaults()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }

            // 卡片 1：核心全局快捷键（预置低冲突默认值）
            SettingsCard(title: "核心全局快捷键") {
                ForEach(Array(HotKeyAction.coreActions.enumerated()), id: \.element) { index, action in
                    if index > 0 {
                        SettingsRowDivider()
                    }
                    HotKeySettingRow(
                        action: action,
                        title: action.settingsTitle,
                        subtitle: action.settingsSubtitle,
                        descriptor: settingsStore.settings.hotKey(for: action),
                        defaultDescriptor: HotKeyDescriptor.defaultDescriptor(for: action),
                        quickPresets: HotKeyQuickPreset.presets(for: action),
                        errorMessage: effectiveError(for: action),
                        recordingAction: $recordingAction
                    ) { newDescriptor in
                        rebind(action: action, descriptor: newDescriptor)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }

            // 卡片 2：更多直达模式（默认未绑定，按需启用）
            SettingsCard(title: "更多直达模式（按需启用）") {
                ForEach(Array(HotKeyAction.directActions.enumerated()), id: \.element) { index, action in
                    if index > 0 {
                        SettingsRowDivider()
                    }
                    HotKeySettingRow(
                        action: action,
                        title: action.settingsTitle,
                        subtitle: action.settingsSubtitle,
                        descriptor: settingsStore.settings.hotKey(for: action),
                        defaultDescriptor: HotKeyDescriptor.defaultDescriptor(for: action),
                        quickPresets: HotKeyQuickPreset.presets(for: action),
                        errorMessage: effectiveError(for: action),
                        recordingAction: $recordingAction
                    ) { newDescriptor in
                        rebind(action: action, descriptor: newDescriptor)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                }
            }

            // 卡片 3：截图模式内快捷键速查表（固定键位）
            SettingsCard(title: "截图模式内快捷键速查表") {
                ForEach(Array(OverlayShortcutCatalog.sections.enumerated()), id: \.element.id) { sectionIdx, section in
                    if sectionIdx > 0 {
                        Divider()
                            .opacity(0.55)
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        Text(section.title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                            .padding(.top, 11)
                            .padding(.bottom, 5)

                        ForEach(Array(section.items.enumerated()), id: \.element.id) { itemIdx, item in
                            if itemIdx > 0 {
                                SettingsRowDivider()
                            }
                            HStack(alignment: .center, spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.system(size: 12.5, weight: .medium))
                                    Text(item.detail)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }

                                Spacer(minLength: 8)

                                HStack(spacing: 4) {
                                    ForEach(item.keys, id: \.self) { key in
                                        Text(key)
                                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(.primary)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(
                                                Color.primary.opacity(0.07),
                                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                    .strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.6)
                                            )
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                        }
                    }
                }
            }
        }
        .onAppear {
            refreshHotKeyErrors()
        }
        .onDisappear {
            recordingAction = nil
        }
    }

    private func effectiveError(for action: HotKeyAction) -> String? {
        hotKeyErrors[action] ?? Self.localizedHotKeyError(hotKeyRegister.registrationError(for: action))
    }

    private func rebind(action: HotKeyAction, descriptor: HotKeyDescriptor?) {
        let error = onRebindHotKey(action, descriptor)
        if let localized = Self.localizedHotKeyError(error) {
            hotKeyErrors[action] = localized
        } else {
            hotKeyErrors.removeValue(forKey: action)
        }
        for other in HotKeyAction.allCases where other != action {
            if let existingError = Self.localizedHotKeyError(hotKeyRegister.registrationError(for: other)) {
                hotKeyErrors[other] = existingError
            } else {
                hotKeyErrors.removeValue(forKey: other)
            }
        }
    }

    private func restoreAllDefaults() {
        // 先清空非默认项避免互相抢占，再恢复全部默认值。
        for action in HotKeyAction.allCases {
            _ = onRebindHotKey(action, nil)
        }
        for action in HotKeyAction.allCases {
            let defaultDesc = HotKeyDescriptor.defaultDescriptor(for: action)
            rebind(action: action, descriptor: defaultDesc)
        }
    }

    private func refreshHotKeyErrors() {
        var next: [HotKeyAction: String] = [:]
        for action in HotKeyAction.allCases {
            if let message = Self.localizedHotKeyError(hotKeyRegister.registrationError(for: action)) {
                next[action] = message
            }
        }
        hotKeyErrors = next
    }

    private static func localizedHotKeyError(_ error: (any Error)?) -> String? {
        guard let error else { return nil }
        if let hotKeyError = error as? HotKeyError {
            switch hotKeyError {
            case let .conflict(existingAction):
                return "该组合键已被「\(existingAction.settingsTitle)」占用，请换用其他组合"
            case .registerFailed:
                return "该组合键可能已被系统或其他应用占用，请换用其他组合"
            case .installHandlerFailed:
                return "全局快捷键监听初始化失败，请重试"
            case .handlerNotFound:
                return "快捷键动作尚未就绪，请重启应用后重试"
            }
        }
        return "该快捷键无法注册或存在冲突，请换用其他组合"
    }
}

/// 轻量只读锚点容器，用于检测鼠标点击是否落在快捷键录制胶囊外部（点击外部自动取消录制）。
@MainActor
private final class HotKeyAnchorBox {
    weak var view: NSView?
}

private struct HotKeyAnchorProbe: NSViewRepresentable {
    let box: HotKeyAnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = PassThroughAnchorView()
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}

private final class PassThroughAnchorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private struct HotKeySettingRow: View {
    let action: HotKeyAction
    let title: String
    let subtitle: String
    let descriptor: HotKeyDescriptor?
    let defaultDescriptor: HotKeyDescriptor?
    let quickPresets: [HotKeyQuickPreset]
    let errorMessage: String?
    @Binding var recordingAction: HotKeyAction?
    let onCommit: (HotKeyDescriptor?) -> Void

    @State private var activeModifiers: UInt32 = 0
    @State private var validationHint: String?
    @State private var eventMonitor: Any?
    @State private var anchorBox = HotKeyAnchorBox()

    private var isRecording: Bool {
        recordingAction == action
    }

    private var capsuleTitle: String {
        if isRecording {
            return Self.modifierPreviewText(for: activeModifiers)
        }
        return descriptor?.displayString ?? "未设置"
    }

    private var isUnassigned: Bool {
        !isRecording && descriptor == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13))
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 10)

                Button {
                    if isRecording {
                        stopRecording()
                    } else {
                        recordingAction = action
                    }
                } label: {
                    Text(capsuleTitle)
                        .font(.system(
                            size: 12,
                            weight: isUnassigned ? .regular : .semibold,
                            design: ((isRecording && activeModifiers == 0) || isUnassigned) ? .default : .monospaced
                        ))
                        .foregroundStyle(
                            isRecording
                                ? Color.accentColor
                                : (errorMessage != nil
                                    ? Color(nsColor: BlinkColor.dangerRed)
                                    : (isUnassigned ? Color.secondary : Color.primary))
                        )
                        .padding(.horizontal, 12)
                        .frame(minWidth: 68, minHeight: 26, maxHeight: 26)
                        .background(
                            Capsule()
                                .fill(
                                    isRecording
                                        ? Color.accentColor.opacity(0.12)
                                        : Color.primary.opacity(isUnassigned ? 0.035 : 0.06)
                                )
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    isRecording
                                        ? Color.accentColor
                                        : (errorMessage != nil
                                            ? Color(nsColor: BlinkColor.dangerRed).opacity(0.7)
                                            : Color.primary.opacity(isUnassigned ? 0.10 : 0.14)),
                                    lineWidth: isRecording ? 1.4 : 0.8
                                )
                        )
                        .background(HotKeyAnchorProbe(box: anchorBox))
                }
                .buttonStyle(.plain)
                .help("点击后按下新组合键（Esc 取消，⌫ 停用）")

                if descriptor != nil {
                    Button {
                        stopRecording()
                        onCommit(nil)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 26)
                    }
                    .buttonStyle(.plain)
                    .help("清空并停用此快捷键")
                }

                Menu {
                    Section("常用组合键快选") {
                        ForEach(quickPresets) { preset in
                            Button {
                                stopRecording()
                                onCommit(preset.descriptor)
                            } label: {
                                if preset.descriptor == descriptor {
                                    Label(preset.menuTitle, systemImage: "checkmark")
                                } else {
                                    Text(preset.menuTitle)
                                }
                            }
                        }
                    }

                    if descriptor != nil {
                        Divider()
                        Button("停用（清空快捷键）") {
                            stopRecording()
                            onCommit(nil)
                        }
                    }

                    if descriptor != defaultDescriptor {
                        if descriptor == nil {
                            Divider()
                        }
                        if let defaultDescriptor {
                            Button("恢复默认（\(defaultDescriptor.displayString)）") {
                                stopRecording()
                                onCommit(defaultDescriptor)
                            }
                        } else {
                            Button("恢复默认（未设置）") {
                                stopRecording()
                                onCommit(nil)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text("快选")
                            .font(.system(size: 11.5, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(
                        Capsule()
                            .fill(Color.primary.opacity(0.05))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.7)
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("快速选择常用组合键或停用")
            }

            if let validationHint, !validationHint.isEmpty {
                Label(validationHint, systemImage: "info.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(nsColor: BlinkColor.infoCalm))
            } else if let errorMessage, !errorMessage.isEmpty {
                Label(errorMessage, systemImage: "exclamationmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(nsColor: BlinkColor.dangerRed))
            }
        }
        .onChange(of: recordingAction) { _, newAction in
            if newAction == action {
                installMonitor()
            } else {
                removeMonitor()
            }
        }
        .onDisappear {
            removeMonitor()
            if recordingAction == action {
                recordingAction = nil
            }
        }
    }

    private func installMonitor() {
        removeMonitor()
        activeModifiers = carbonModifiers(from: NSEvent.modifierFlags)
        validationHint = nil
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown]
        ) { event in
            switch event.type {
            case .leftMouseDown, .rightMouseDown:
                if let anchor = anchorBox.view,
                   let anchorWindow = anchor.window,
                   event.window === anchorWindow
                {
                    let localPoint = anchor.convert(event.locationInWindow, from: nil)
                    if anchor.bounds.contains(localPoint) {
                        // 点击录制胶囊自身交由按钮 action 退出录制，避免重入重启。
                        return event
                    }
                }
                stopRecording()
                return event

            case .flagsChanged:
                activeModifiers = carbonModifiers(from: event.modifierFlags)
                if activeModifiers != 0 {
                    validationHint = nil
                }
                return nil

            case .keyDown:
                let keyCode = UInt32(event.keyCode)
                if keyCode == HotKeyDescriptor.KeyCode.escape {
                    stopRecording()
                    return nil
                }
                // 屏蔽单独修饰键（Command / Shift / Option / Control / CapsLock / Fn）触发的 keyDown。
                if Self.modifierOnlyKeyCodes.contains(keyCode) {
                    return nil
                }
                let modifiers = carbonModifiers(from: event.modifierFlags)
                // 无修饰键按下 Delete / Forward Delete 直接清空停用该快捷键。
                if modifiers == 0,
                   keyCode == HotKeyDescriptor.KeyCode.delete || keyCode == HotKeyDescriptor.KeyCode.forwardDelete
                {
                    stopRecording()
                    onCommit(nil)
                    return nil
                }
                let isFunctionKey = Self.functionKeyCodes.contains(keyCode)
                guard isFunctionKey || modifiers != 0 else {
                    validationHint = "请配合 ⌘ / ⇧ / ⌥ / ⌃ 组成组合键，或直接使用 F1–F20（按 ⌫ 清空停用）"
                    return nil
                }
                let next = HotKeyDescriptor(keyCode: keyCode, modifiers: modifiers)
                stopRecording()
                onCommit(next)
                return nil

            default:
                return event
            }
        }
    }

    private func stopRecording() {
        removeMonitor()
        if recordingAction == action {
            recordingAction = nil
        }
    }

    private func removeMonitor() {
        activeModifiers = 0
        validationHint = nil
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    private func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.command) { mask |= HotKeyDescriptor.Modifiers.command }
        if flags.contains(.shift) { mask |= HotKeyDescriptor.Modifiers.shift }
        if flags.contains(.option) { mask |= HotKeyDescriptor.Modifiers.option }
        if flags.contains(.control) { mask |= HotKeyDescriptor.Modifiers.control }
        return mask
    }

    private static func modifierPreviewText(for modifiers: UInt32) -> String {
        var parts: [String] = []
        if modifiers & HotKeyDescriptor.Modifiers.control != 0 { parts.append("⌃") }
        if modifiers & HotKeyDescriptor.Modifiers.option != 0 { parts.append("⌥") }
        if modifiers & HotKeyDescriptor.Modifiers.shift != 0 { parts.append("⇧") }
        if modifiers & HotKeyDescriptor.Modifiers.command != 0 { parts.append("⌘") }
        return parts.isEmpty ? "按下快捷键 (Esc 取消)" : "\(parts.joined(separator: " ")) …"
    }

    /// 修饰键本身的虚拟键码（Right/Left Command、Shift、Option、Control、CapsLock、Fn）。
    private static let modifierOnlyKeyCodes: Set<UInt32> = [
        0x36, 0x37, 0x38, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x3F,
    ]

    private static let functionKeyCodes: Set<UInt32> = [
        HotKeyDescriptor.KeyCode.f1, HotKeyDescriptor.KeyCode.f2, HotKeyDescriptor.KeyCode.f3,
        HotKeyDescriptor.KeyCode.f4, HotKeyDescriptor.KeyCode.f5, HotKeyDescriptor.KeyCode.f6,
        HotKeyDescriptor.KeyCode.f7, HotKeyDescriptor.KeyCode.f8, HotKeyDescriptor.KeyCode.f9,
        HotKeyDescriptor.KeyCode.f10, HotKeyDescriptor.KeyCode.f11, HotKeyDescriptor.KeyCode.f12,
        HotKeyDescriptor.KeyCode.f13, HotKeyDescriptor.KeyCode.f14, HotKeyDescriptor.KeyCode.f15,
        HotKeyDescriptor.KeyCode.f16, HotKeyDescriptor.KeyCode.f17, HotKeyDescriptor.KeyCode.f18,
        HotKeyDescriptor.KeyCode.f19, HotKeyDescriptor.KeyCode.f20,
    ]
}

// MARK: - 2. 打码规则页

private struct RedactionRulesSettingsPage: View {
    let settingsStore: UserDefaultsSettingsStore

    @State private var newPattern: String = ""
    @State private var newKind: CustomRuleKind = .keyword
    @State private var newCategory: SensitiveCategory = .custom
    @State private var hoveredRuleID: UUID?

    private var enabledFastDetectorCount: Int {
        settingsStore.settings.fastRedaction.enabledCount
    }

    private var regexValidationError: String? {
        guard newKind == .regex else { return nil }
        let trimmed = newPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            _ = try NSRegularExpression(pattern: trimmed)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 顶部摘要卡片
            SettingsCard {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                            .fill(Color(nsColor: BlinkColor.infoCalmBackground))
                            .frame(width: 32, height: 32)
                        Image(systemName: "bolt.shield.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color(nsColor: BlinkColor.infoCalm))
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("已启用 \(enabledFastDetectorCount)/\(FastRedactionPreferences.totalDetectorCount) 项本地检测 · 离线毫秒级响应")
                            .font(.system(size: 13, weight: .semibold))
                        Text(
                            settingsStore.settings.unifyRedactionStyle
                                ? "当前所有类型统一使用「\(settingsStore.settings.defaultRedactionStyle.localizedDisplayName)」风格（可在「通用」页调整）"
                                : "身份证、银行卡与密钥凭证采用不可逆纯色块，其余类型使用默认风格"
                        )
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    SettingsStatusPill(
                        title: settingsStore.settings.autoFastRedactOnSelection ? "选区自动打码已开" : "选区自动打码已关",
                        tint: settingsStore.settings.autoFastRedactOnSelection
                            ? Color(nsColor: BlinkColor.readyGreen)
                            : .secondary
                    )
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }

            // 卡片 1：网络与开发（公网 / 内网 IP 独立分离 + MAC / URL / 凭证）
            SettingsCard(title: "网络与开发") {
                VStack(spacing: 0) {
                    fastDetailedToggleRow(
                        title: "公网 IP 地址",
                        subtitle: "仅打码可公网路由的 IPv4 / IPv6，自动豁免回环、子网掩码与常见公共 DNS",
                        symbol: "globe",
                        keyPath: \.publicIP
                    )
                    SettingsRowDivider()
                    fastDetailedToggleRow(
                        title: "内网 / 私有 IP 地址",
                        subtitle: "10.x / 172.16–31.x / 192.168.x / 100.64.x / ULA 与链路本地地址（默认关闭）",
                        symbol: "network",
                        keyPath: \.privateIP
                    )
                    SettingsRowDivider()

                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 16),
                            GridItem(.flexible(), spacing: 16),
                        ],
                        alignment: .leading,
                        spacing: 4
                    ) {
                        fastToggleRow(title: "API Key 与凭证", symbol: "key.fill", keyPath: \.credential)
                        fastToggleRow(title: "MAC 地址", symbol: "cpu", keyPath: \.macAddress)
                        fastToggleRow(title: "网址与链接", symbol: "link", keyPath: \.url)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
            }

            // 卡片 2：个人身份与联系（独立开关，含离线实体识别）
            SettingsCard(title: "个人身份与联系") {
                VStack(alignment: .leading, spacing: 0) {
                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 16),
                            GridItem(.flexible(), spacing: 16),
                        ],
                        alignment: .leading,
                        spacing: 4
                    ) {
                        fastToggleRow(title: "手机号与固定电话", symbol: "phone", keyPath: \.phone)
                        fastToggleRow(title: "电子邮箱", symbol: "envelope", keyPath: \.email)
                        fastToggleRow(title: "身份证与证件号", symbol: "person.badge.shield.checkmark", keyPath: \.idNumber)
                        fastToggleRow(title: "人名", symbol: "person.text.rectangle", keyPath: \.personName)
                        fastToggleRow(title: "详细地址", symbol: "mappin.and.ellipse", keyPath: \.address)
                        fastToggleRow(title: "组织与公司名", symbol: "building.2", keyPath: \.organization)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    SettingsRowDivider()

                    HStack(spacing: 8) {
                        Image(systemName: "text.magnifyingglass")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(nsColor: BlinkColor.aiIndigo))
                        Text("人名、详细地址与组织识别采用本机空间图与 macOS 内置 NLTagger，国行离线可用；自动保留孤立国家/省/城市与知名公共品牌")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
            }

            // 卡片 3：财务、日常与视觉图像
            SettingsCard(title: "财务、日常与视觉") {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 16),
                        GridItem(.flexible(), spacing: 16),
                    ],
                    alignment: .leading,
                    spacing: 4
                ) {
                    fastToggleRow(title: "银行卡号", symbol: "creditcard", keyPath: \.bankCard)
                    fastToggleRow(title: "薪资与账户金额", symbol: "yensign.circle", keyPath: \.financialAmount)
                    fastToggleRow(title: "车牌号", symbol: "car", keyPath: \.licensePlate)
                    fastToggleRow(title: "人脸", symbol: "person.crop.circle", keyPath: \.face)
                    fastToggleRow(title: "二维码与条码", symbol: "qrcode", keyPath: \.barcode)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }

            // 卡片 2：自定义敏感词与正则
            SettingsCard(title: "自定义敏感词与正则表达式") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Picker("类型", selection: $newKind) {
                            Text("关键词").tag(CustomRuleKind.keyword)
                            Text("正则").tag(CustomRuleKind.regex)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 108)

                        TextField(
                            newKind == .keyword ? "输入敏感词（不区分大小写与全半角）" : "输入正则，如 ORDER-\\d{8}",
                            text: $newPattern
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: newKind == .regex ? .monospaced : .default))
                        .onSubmit {
                            addRule()
                        }

                        Picker("类别", selection: $newCategory) {
                            ForEach(SensitiveCategory.allCases, id: \.self) { category in
                                Text(category.localizedDisplayName).tag(category)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 104)

                        Button("添加") {
                            addRule()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(newPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || regexValidationError != nil)
                    }

                    if let regexValidationError {
                        Label("正则表达式语法无效：\(regexValidationError)", systemImage: "xmark.octagon.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(nsColor: BlinkColor.dangerRed))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                SettingsRowDivider()

                if settingsStore.settings.customRules.isEmpty {
                    HStack {
                        Spacer()
                        Text("尚未添加自定义规则，支持大小写不敏感词条或正则表达式")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 20)
                        Spacer()
                    }
                } else {
                    ForEach(Array(settingsStore.settings.customRules.enumerated()), id: \.element.id) { index, rule in
                        if index > 0 {
                            SettingsRowDivider()
                        }
                        HStack(spacing: 10) {
                            Toggle(
                                "",
                                isOn: Binding(
                                    get: { rule.isEnabled },
                                    set: { enabled in toggleRule(id: rule.id, enabled: enabled) }
                                )
                            )
                            .labelsHidden()
                            .toggleStyle(.checkbox)

                            SettingsStatusPill(
                                title: rule.kind == .keyword ? "词" : "正则",
                                tint: rule.kind == .regex ? Color(nsColor: BlinkColor.aiIndigo) : Color.accentColor
                            )

                            Text(rule.pattern)
                                .font(.system(size: 12.5, design: rule.kind == .regex ? .monospaced : .default))
                                .foregroundStyle(rule.isEnabled ? .primary : .secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer()

                            Text(rule.category.localizedDisplayName)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)

                            Button(role: .destructive) {
                                deleteRule(id: rule.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color(nsColor: BlinkColor.dangerRed))
                            }
                            .buttonStyle(.borderless)
                            .opacity(hoveredRuleID == rule.id ? 1.0 : 0.35)
                            .help("删除规则")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            hoveredRuleID = hovering ? rule.id : (hoveredRuleID == rule.id ? nil : hoveredRuleID)
                        }
                    }
                }
            }
        }
    }

    private func fastDetailedToggleRow(
        title: String,
        subtitle: String,
        symbol: String,
        keyPath: WritableKeyPath<FastRedactionPreferences, Bool>
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13))
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle(
                "",
                isOn: Binding(
                    get: { settingsStore.settings.fastRedaction[keyPath: keyPath] },
                    set: { value in settingsStore.update { $0.fastRedaction[keyPath: keyPath] = value } }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func fastToggleRow(
        title: String,
        symbol: String,
        keyPath: WritableKeyPath<FastRedactionPreferences, Bool>
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .frame(width: 20)
            Text(title)
                .font(.system(size: 13))
            Spacer()
            Toggle(
                "",
                isOn: Binding(
                    get: { settingsStore.settings.fastRedaction[keyPath: keyPath] },
                    set: { value in settingsStore.update { $0.fastRedaction[keyPath: keyPath] = value } }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .frame(height: 36)
    }

    private func addRule() {
        let trimmed = newPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, regexValidationError == nil else { return }
        let rule = CustomTextRule(pattern: trimmed, kind: newKind, category: newCategory, isEnabled: true)
        settingsStore.update { $0.customRules.append(rule) }
        newPattern = ""
    }

    private func toggleRule(id: UUID, enabled: Bool) {
        settingsStore.update { settings in
            if let idx = settings.customRules.firstIndex(where: { $0.id == id }) {
                settings.customRules[idx].isEnabled = enabled
            }
        }
    }

    private func deleteRule(id: UUID) {
        settingsStore.update { settings in
            settings.customRules.removeAll { $0.id == id }
        }
    }
}

// MARK: - 3. AI 与 Prompt 预设页（含多后端路由、内嵌 MLX 下载管理与 OpenAI 兼容配置）

private struct AIPresetsSettingsPage: View {
    private enum ActiveEngineResolution {
        case resolved(EngineID)
        case unavailable(DegradeReason)
    }

    let settingsStore: UserDefaultsSettingsStore
    let presetStore: PromptPresetStore
    let semanticRouter: SemanticEngineRouter
    let embeddedModelManager: (any EmbeddedModelManaging)?
    let secretStore: any SecretStoring

    // 后端探测状态
    @State private var backendAvailabilities: [AIEnginePreference: DetailedEngineAvailability] = [:]
    @State private var activeResolution: ActiveEngineResolution?
    @State private var isCheckingAvailability = false

    // 内嵌模型实时状态
    @State private var modelStatuses: [String: EmbeddedModelStatus] = [:]
    @State private var modelActionError: String?
    @State private var mirrorURLInput: String = ""

    // OpenAI 兼容配置状态（API Key 仅读写系统 Keychain）
    @State private var openAIAPIKeyInput: String = ""
    @State private var apiKeySavedNotice: String?
    @State private var isTestingOpenAI = false
    @State private var openAITestResult: (isSuccess: Bool, message: String)?
    @State private var fetchedOpenAIModels: [String] = []
    @State private var showOpenAIInAuto = false

    // 可选云端 Decisions API 配置状态（API Key 仅读写系统 Keychain）
    @State private var decisionsAPIKeyInput: String = ""
    @State private var decisionsAPIKeySavedNotice: String?
    @State private var isTestingDecisions = false
    @State private var decisionsTestResult: (isSuccess: Bool, message: String)?

    // Prompt 预设编辑状态
    @State private var selectedPresetID: UUID?
    @State private var editingName: String = ""
    @State private var editingBody: String = ""
    @State private var editingCategories: Set<SensitiveCategory> = []
    @State private var editingIsBuiltIn: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 卡片 1：顶部多后端状态摘要卡片（对 .deviceNotEligible 展示静谧蓝友好态）
            statusSummaryCard

            // 卡片 2：语义引擎路由与后端配置
            engineRoutingCard

            // 卡片 3：Prompt 预设工作区
            presetsWorkspaceCard
        }
        .onAppear {
            mirrorURLInput = settingsStore.settings.embeddedModel.mirrorBaseURL ?? ""
            loadOpenAIAPIKeyFromKeychain()
            loadDecisionsAPIKeyFromKeychain()
            refreshAvailability()
            ensureValidSelection()
        }
        .onChange(of: selectedPresetID) { _, newID in
            loadEditor(for: newID)
        }
        .onChange(of: settingsStore.settings.aiEnginePreference) { _, _ in
            refreshAvailability()
        }
        .onChange(of: settingsStore.settings.embeddedModel.selectedModelID) { _, _ in
            refreshAvailability()
        }
        .onChange(of: settingsStore.settings.openAICompatible) { _, _ in
            refreshAvailability()
        }
        .onChange(of: settingsStore.settings.decisionsAPI) { _, _ in
            refreshAvailability()
        }
        .task {
            await subscribeToEmbeddedModelStatuses()
        }
    }

    // MARK: 顶部多后端状态摘要卡片

    private var statusSummaryCard: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: 12) {
                if isCheckingAvailability, activeResolution == nil {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("正在检测本地与自定义 AI 后端状态…")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                } else {
                    resolvedStatusHeader
                }

                Divider().opacity(0.45)

                // 四后端状态概览微条
                HStack(spacing: 12) {
                    backendDotSummary(
                        title: "Apple 智能",
                        availability: backendAvailabilities[.appleIntelligence]
                    )
                    backendDotSummary(
                        title: "内嵌 MLX",
                        availability: backendAvailabilities[.embeddedMLX]
                    )
                    backendDotSummary(
                        title: "OpenAI 兼容",
                        availability: backendAvailabilities[.openAICompatible]
                    )
                    backendDotSummary(
                        title: "云端决策",
                        availability: backendAvailabilities[.decisionsAPI]
                    )
                    Spacer()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
    }

    @ViewBuilder
    private var resolvedStatusHeader: some View {
        if let resolution = activeResolution {
            switch resolution {
            case let .resolved(engineID):
                HStack(alignment: .top, spacing: 12) {
                    statusIconBadge(symbol: "checkmark.circle.fill", tint: Color(nsColor: BlinkColor.readyGreen))

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("当前生效引擎：\(engineID.localizedDisplayName)")
                                .font(.system(size: 13, weight: .semibold))
                            Spacer()
                            SettingsStatusPill(title: "已就绪", tint: Color(nsColor: BlinkColor.readyGreen))
                        }
                        Text(activeBackendSubtitle(for: engineID))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineSpacing(2)
                    }

                    Button {
                        refreshAvailability()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("刷新状态")
                }

            case let .unavailable(reason):
                unavailableStatusHeader(for: reason)
            }
        } else {
            HStack {
                Text("点击刷新检测本地语义打码后端可用性")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("重新检测") {
                    refreshAvailability()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private func unavailableStatusHeader(for reason: DegradeReason) -> some View {
        switch reason {
        case .deviceNotEligible:
            // 国行/地区受限静谧蓝友好态（严禁刺眼红叉或无意义系统设置跳转）
            HStack(alignment: .top, spacing: 12) {
                statusIconBadge(symbol: "checkmark.shield.fill", tint: Color(nsColor: BlinkColor.infoCalm))

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("当前设备或地区暂未开放 Apple Intelligence 端侧接口")
                            .font(.system(size: 13, weight: .semibold))
                        Spacer()
                        SettingsStatusPill(title: "快速通道守护中", tint: Color(nsColor: BlinkColor.infoCalm))
                    }

                    Text("常见于国行设备或地区限制，Apple 系统端侧接口暂不可调用。当前 Vision 视觉、NLTagger 实体与规则快速通道均正常工作；如需大模型深度语义审查，可在下方一键下载「内嵌离线模型 (MLX)」或配置本地 Ollama / OpenAI 兼容端点。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button("重新检测") {
                            refreshAvailability()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.top, 2)
                }
            }

        case .appleIntelligenceNotEnabled, .modelNotReady:
            let badgeTitle = (reason == .modelNotReady) ? "准备中" : "待开启"
            let symbol = (reason == .modelNotReady) ? "arrow.down.circle.fill" : "sparkles"
            HStack(alignment: .top, spacing: 12) {
                statusIconBadge(symbol: symbol, tint: Color(nsColor: BlinkColor.warnAmber))

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(reason == .modelNotReady ? "Apple 端侧模型准备中" : "系统尚未开启 Apple Intelligence")
                            .font(.system(size: 13, weight: .semibold))
                        Spacer()
                        SettingsStatusPill(title: badgeTitle, tint: Color(nsColor: BlinkColor.warnAmber))
                    }
                    Text(reason.localizedMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button("打开系统设置…") {
                            BlinkSystemSettingsHelper.openAppleIntelligenceSettings()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        Button("刷新") {
                            refreshAvailability()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.top, 2)
                }
            }

        default:
            HStack(alignment: .top, spacing: 12) {
                statusIconBadge(symbol: "info.circle.fill", tint: Color(nsColor: BlinkColor.infoCalm))

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("当前选定后端尚未就绪")
                            .font(.system(size: 13, weight: .semibold))
                        Spacer()
                        SettingsStatusPill(title: "快速通道守护中", tint: Color(nsColor: BlinkColor.infoCalm))
                    }
                    Text(reason.localizedMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("重新检测") {
                        refreshAvailability()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 2)
                }
            }
        }
    }

    private func statusIconBadge(symbol: String, tint: Color) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                .fill(tint.opacity(0.14))
                .frame(width: 32, height: 32)
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
        }
    }

    private func backendDotSummary(title: String, availability: DetailedEngineAvailability?) -> some View {
        let dotColor: Color
        let stateText: String
        switch availability {
        case .available:
            dotColor = Color(nsColor: BlinkColor.readyGreen)
            stateText = "可用"
        case let .unavailable(reason):
            if case .deviceNotEligible = reason {
                dotColor = Color(nsColor: BlinkColor.infoCalm)
                stateText = "地区受限"
            } else {
                dotColor = Color.secondary.opacity(0.55)
                stateText = "未就绪"
            }
        case nil:
            dotColor = Color.secondary.opacity(0.4)
            stateText = "检测中"
        }

        return HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
            Text("\(title)：\(stateText)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func activeBackendSubtitle(for engineID: EngineID) -> String {
        switch engineID {
        case .foundationModels:
            "截图上下文完全在本机 Apple Silicon 内存推理，零网络传输。"
        case .mlxText:
            "已启用离线 4-bit 量化模型（\(settingsStore.settings.embeddedModel.selectedModelID)），完全离线运行，空闲自动释放内存。"
        case .openAICompatible:
            "将内容发送至已配置的 OpenAI 兼容 API（\(settingsStore.settings.openAICompatible.modelName)），请自行甄别目标服务安全性。"
        case .openAIDecisions:
            "将内容发送至已配置的 OpenAI 决策 API（\(settingsStore.settings.decisionsAPI.modelName)），请自行甄别目标服务安全性。"
        case .geminiDecisions:
            "将内容发送至已配置的 Gemini 决策 API（\(settingsStore.settings.decisionsAPI.modelName)），请自行甄别目标服务安全性。"
        default:
            "按优先级自动调度可用语义引擎。"
        }
    }

    // MARK: 语义引擎路由与后端配置卡片

    private var engineRoutingCard: some View {
        let preference = settingsStore.settings.aiEnginePreference

        return SettingsCard(title: "语义引擎路由与后端配置") {
            // 总开关
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("启用 AI 语义打码")
                        .font(.system(size: 13))
                    Text("开启后结合下方选定后端与 Prompt 预设深度审查上下文；不可用时自动降级为快速通道")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle(
                    "",
                    isOn: Binding(
                        get: { settingsStore.settings.aiRedactionEnabled },
                        set: { value in settingsStore.update { $0.aiRedactionEnabled = value } }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            SettingsRowDivider()

            // 推理后端路由选择器
            HStack {
                Text("推理后端")
                    .font(.system(size: 13))
                Spacer()
                Picker(
                    "推理后端",
                    selection: Binding(
                        get: { settingsStore.settings.aiEnginePreference },
                        set: { value in settingsStore.update { $0.aiEnginePreference = value } }
                    )
                ) {
                    ForEach(AIEnginePreference.allCases, id: \.self) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 210)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)

            // 动态展示内嵌 MLX 模型管理区
            if preference == .embeddedMLX || preference == .auto {
                SettingsRowDivider()
                embeddedModelSection
            }

            // 动态展示 OpenAI 兼容端点配置区
            if preference == .openAICompatible {
                SettingsRowDivider()
                openAICompatibleSection
            } else if preference == .auto {
                SettingsRowDivider()
                DisclosureGroup(
                    isExpanded: $showOpenAIInAuto,
                    content: {
                        openAICompatibleSection
                            .padding(.top, 8)
                    },
                    label: {
                        HStack(spacing: 6) {
                            Image(systemName: "server.rack")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Text("OpenAI 兼容 API")
                                .font(.system(size: 12.5, weight: .medium))
                            Spacer()
                            if settingsStore.settings.openAICompatible.isConfigured {
                                SettingsStatusPill(title: "已配置", tint: Color(nsColor: BlinkColor.readyGreen))
                            }
                        }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
            }

            // 动态展示可选云端 Decisions API 配置区（仅显式选择时展开）
            if preference == .decisionsAPI {
                SettingsRowDivider()
                decisionsAPISection
            }
        }
    }

    // MARK: 内嵌离线模型管理区（仅通过 EmbeddedModelManaging 协议，零 MLX 依赖）

    private var embeddedModelSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("内嵌离线模型（Apple Silicon MLX 4-bit）")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("下载后完全离线推理，国行与无 Apple Intelligence 设备可直接启用")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let manager = embeddedModelManager {
                    Button("释放内存") {
                        Task { await manager.unloadLoadedModel() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("立即从内存释放当前模型权重（不删除本地已下载文件）")
                }
            }

            if let manager = embeddedModelManager {
                VStack(spacing: 6) {
                    ForEach(manager.availableModels) { model in
                        embeddedModelRow(model: model, manager: manager)
                    }
                }

                if let modelActionError {
                    Label(modelActionError, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(nsColor: BlinkColor.warnAmber))
                }

                // 镜像源与空闲内存释放配置
                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 10) {
                        Text("下载源镜像")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        TextField("可选，如 https://hf-mirror.com（留空直连官方）", text: $mirrorURLInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                            .onChange(of: mirrorURLInput) { _, newValue in
                                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                                settingsStore.update {
                                    $0.embeddedModel.mirrorBaseURL = trimmed.isEmpty ? nil : trimmed
                                }
                            }

                        Picker(
                            "空闲释放内存",
                            selection: Binding(
                                get: { settingsStore.settings.embeddedModel.idleUnloadMinutes },
                                set: { minutes in
                                    settingsStore.update { $0.embeddedModel.idleUnloadMinutes = minutes }
                                }
                            )
                        ) {
                            Text("空闲 1 分钟释放内存").tag(1)
                            Text("空闲 3 分钟释放内存").tag(3)
                            Text("空闲 5 分钟释放内存").tag(5)
                            Text("空闲 15 分钟释放内存").tag(15)
                            Text("空闲 30 分钟释放内存").tag(30)
                        }
                        .labelsHidden()
                        .frame(width: 168)
                    }

                    Text("仅从内存释放，保留本地已下载模型文件")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            } else {
                Text("当前运行环境未注入内嵌模型管理器。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func embeddedModelRow(
        model: EmbeddedModelDescriptor,
        manager: any EmbeddedModelManaging
    ) -> some View {
        let isSelected = settingsStore.settings.embeddedModel.selectedModelID == model.id
        let status = modelStatuses[model.id] ?? .notInstalled

        return HStack(spacing: 10) {
            Button {
                settingsStore.update { $0.embeddedModel.selectedModelID = model.id }
            } label: {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("设为当前使用的内嵌模型")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(model.displayName)
                        .font(.system(size: 12.5, weight: .semibold))
                    if model.isRecommended {
                        SettingsStatusPill(title: "推荐", tint: Color(nsColor: BlinkColor.aiIndigo))
                    }
                    Text("\(model.estimatedSizeBytes.formattedByteSize) · 建议 ≥ \(model.recommendedMemoryGB)GB")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Text(model.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            switch status {
            case .notInstalled:
                Button("下载") {
                    startModelDownload(modelID: model.id, manager: manager)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

            case let .downloading(progress):
                HStack(spacing: 6) {
                    ProgressView(value: progress, total: 1.0)
                        .progressViewStyle(.linear)
                        .frame(width: 84)
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 32, alignment: .trailing)
                    Button {
                        Task { await manager.cancelDownload(modelID: model.id) }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("取消下载")
                }

            case let .installed(sizeBytes):
                HStack(spacing: 8) {
                    SettingsStatusPill(
                        title: "已就绪 · \(sizeBytes.formattedByteSize)",
                        tint: Color(nsColor: BlinkColor.readyGreen)
                    )
                    Button(role: .destructive) {
                        deleteInstalledModel(modelID: model.id, manager: manager)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(nsColor: BlinkColor.dangerRed))
                    }
                    .buttonStyle(.borderless)
                    .help("删除本地模型权重")
                }

            case let .failed(message):
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: BlinkColor.warnAmber))
                        .help(message)
                    Button("重试下载") {
                        startModelDownload(modelID: model.id, manager: manager)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                .strokeBorder(
                    isSelected ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06),
                    lineWidth: isSelected ? 1.0 : 0.5
                )
        )
    }

    private func apiPrivacyNoticeBanner(text: String, isWarning: Bool) -> some View {
        let iconName = isWarning ? "exclamationmark.shield.fill" : "lock.shield.fill"
        let tintColor = Color(nsColor: isWarning ? BlinkColor.warnAmber : BlinkColor.infoCalm)
        let bgColor = Color(nsColor: isWarning ? BlinkColor.warnAmberBackground : BlinkColor.infoCalmBackground)

        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconName)
                .font(.system(size: 13))
                .foregroundStyle(tintColor)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary.opacity(0.88))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                .fill(bgColor)
        )
    }

    private static func isLoopbackEndpoint(_ rawURL: String) -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let host = URL(string: trimmed)?.host?.lowercased() else {
            return false
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    // MARK: OpenAI 兼容端点配置区（Keychain 独立存密钥）

    private var openAICompatibleSection: some View {
        let isLocalEndpoint = Self.isLoopbackEndpoint(settingsStore.settings.openAICompatible.baseURL)
        return VStack(alignment: .leading, spacing: 10) {
            apiPrivacyNoticeBanner(
                text: isLocalEndpoint
                    ? "使用该后端会将截图内容发送至所配置的 API（当前为本机地址）；如改为外部接口，请自行甄别目标服务的安全性。"
                    : "使用该后端会将截图内容发送至所配置的 API，请自行甄别目标服务的安全性；切换为本地后端可恢复完全离线。",
                isWarning: !isLocalEndpoint
            )

            Text("支持 Ollama、LM Studio 及任意 OpenAI 兼容 /v1 接口")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Text("Base URL")
                    .font(.system(size: 12.5))
                    .frame(width: 72, alignment: .leading)
                TextField(
                    "http://127.0.0.1:11434/v1",
                    text: Binding(
                        get: { settingsStore.settings.openAICompatible.baseURL },
                        set: { value in settingsStore.update { $0.openAICompatible.baseURL = value } }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
            }

            HStack(spacing: 10) {
                Text("模型名称")
                    .font(.system(size: 12.5))
                    .frame(width: 72, alignment: .leading)
                TextField(
                    "例如 qwen2.5:7b 或 gpt-4o-mini",
                    text: Binding(
                        get: { settingsStore.settings.openAICompatible.modelName },
                        set: { value in settingsStore.update { $0.openAICompatible.modelName = value } }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))

                if !fetchedOpenAIModels.isEmpty {
                    Menu("选择模型") {
                        ForEach(fetchedOpenAIModels, id: \.self) { modelID in
                            Button(modelID) {
                                settingsStore.update { $0.openAICompatible.modelName = modelID }
                            }
                        }
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            HStack(spacing: 10) {
                Text("API Key")
                    .font(.system(size: 12.5))
                    .frame(width: 72, alignment: .leading)
                SecureField("安全存储于系统钥匙串（本地 Ollama / LM Studio 可留空）", text: $openAIAPIKeyInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit {
                        persistOpenAIAPIKeyToKeychain()
                    }
                Button("存入钥匙串") {
                    persistOpenAIAPIKeyToKeychain()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if let apiKeySavedNotice {
                Text(apiKeySavedNotice)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 82)
            }

            HStack(spacing: 10) {
                Button {
                    testOpenAIConnection()
                } label: {
                    HStack(spacing: 5) {
                        if isTestingOpenAI {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                        }
                        Text("测试连接")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isTestingOpenAI || settingsStore.settings.openAICompatible.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let result = openAITestResult {
                    Label(
                        result.message,
                        systemImage: result.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(
                        result.isSuccess
                            ? Color(nsColor: BlinkColor.readyGreen)
                            : Color(nsColor: BlinkColor.warnAmber)
                    )
                    .lineLimit(2)
                }

                Spacer()
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: 可选云端 Decisions API 配置区（仅显式选择时展开，Keychain 独立存密钥）

    private var decisionsAPISection: some View {
        let decisions = settingsStore.settings.decisionsAPI
        let thresholdPercentage = Int((Double(decisions.autoRedactThreshold) * 100).rounded())

        return VStack(alignment: .leading, spacing: 10) {
            // 隐私边界提示横幅
            apiPrivacyNoticeBanner(
                text: "使用云端决策 API 会将截图内容发送至所配置的外部 API，请自行甄别目标服务的安全性；切换为本地后端可恢复完全离线。",
                isWarning: true
            )

            // 决策接口服务商选择
            HStack(spacing: 10) {
                Text("决策接口")
                    .font(.system(size: 12.5))
                    .frame(width: 72, alignment: .leading)
                Picker(
                    "决策接口",
                    selection: Binding(
                        get: { settingsStore.settings.decisionsAPI.provider },
                        set: { newProvider in updateDecisionsProvider(newProvider) }
                    )
                ) {
                    ForEach(DecisionsAPIProvider.allCases, id: \.self) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            HStack(spacing: 10) {
                Text("Base URL")
                    .font(.system(size: 12.5))
                    .frame(width: 72, alignment: .leading)
                TextField(
                    decisions.provider.defaultBaseURL,
                    text: Binding(
                        get: { settingsStore.settings.decisionsAPI.baseURL },
                        set: { value in settingsStore.update { $0.decisionsAPI.baseURL = value } }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
            }

            HStack(spacing: 10) {
                Text("模型名称")
                    .font(.system(size: 12.5))
                    .frame(width: 72, alignment: .leading)
                TextField(
                    decisions.provider.defaultModelName,
                    text: Binding(
                        get: { settingsStore.settings.decisionsAPI.modelName },
                        set: { value in settingsStore.update { $0.decisionsAPI.modelName = value } }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
            }

            HStack(spacing: 10) {
                Text("API Key")
                    .font(.system(size: 12.5))
                    .frame(width: 72, alignment: .leading)
                SecureField("安全存储于系统钥匙串（云端服务必填）", text: $decisionsAPIKeyInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit {
                        persistDecisionsAPIKeyToKeychain()
                    }
                Button("存入钥匙串") {
                    persistDecisionsAPIKeyToKeychain()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if let decisionsAPIKeySavedNotice {
                Text(decisionsAPIKeySavedNotice)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 82)
            }

            // 自动打码置信度阈值调节
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("自动打码置信度阈值")
                        .font(.system(size: 12.5))
                    Spacer()
                    Text("\(thresholdPercentage)%")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }

                Slider(
                    value: Binding(
                        get: {
                            min(max(Double(settingsStore.settings.decisionsAPI.autoRedactThreshold), 0.40), 0.90)
                        },
                        set: { newValue in
                            let clamped = Float(min(max(newValue, 0.40), 0.90))
                            settingsStore.update { settings in
                                settings.decisionsAPI.autoRedactThreshold = clamped
                                if settings.decisionsAPI.candidateSuggestionThreshold > clamped {
                                    settings.decisionsAPI.candidateSuggestionThreshold = clamped
                                }
                            }
                        }
                    ),
                    in: 0.40 ... 0.90,
                    step: 0.01
                )

                Text("高于阈值自动打码，低于阈值但 ≥ 35% 进入辅助窗口待人工确认")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 2)

            HStack(spacing: 10) {
                Button {
                    testDecisionsConnection()
                } label: {
                    HStack(spacing: 5) {
                        if isTestingDecisions {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                        }
                        Text("测试连接")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(
                    isTestingDecisions
                        || decisions.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || decisions.modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )

                if let result = decisionsTestResult {
                    Label(
                        result.message,
                        systemImage: result.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(
                        result.isSuccess
                            ? Color(nsColor: BlinkColor.readyGreen)
                            : Color(nsColor: BlinkColor.warnAmber)
                    )
                    .lineLimit(2)
                }

                Spacer()
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: Prompt 预设工作区卡片

    private var presetsWorkspaceCard: some View {
        SettingsCard(
            title: "Prompt 预设模板",
            trailing: {
                HStack(spacing: 6) {
                    Button {
                        createNewPreset()
                    } label: {
                        Label("新建", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("重置内置") {
                        presetStore.resetBuiltInPresets()
                        ensureValidSelection()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        ) {
            HStack(alignment: .top, spacing: 0) {
                // 左栏：190pt 预设列表
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(presetStore.presets) { preset in
                            let isSelected = selectedPresetID == preset.id
                            let isDefault = settingsStore.settings.selectedPresetID == preset.id
                            Button {
                                selectedPresetID = preset.id
                            } label: {
                                HStack(spacing: 6) {
                                    if isDefault {
                                        Image(systemName: "star.fill")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.yellow)
                                    }
                                    Text(preset.name)
                                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    if isDefault {
                                        Text("默认")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(Color.accentColor)
                                    } else if preset.isBuiltIn {
                                        Text("内置")
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                                        .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                }
                .frame(width: 190)

                Divider().opacity(0.45)

                // 右栏：预设编辑器 + 可点按胶囊芯片组
                VStack(alignment: .leading, spacing: 10) {
                    if let currentID = selectedPresetID,
                       presetStore.preset(withID: currentID) != nil
                    {
                        HStack(spacing: 8) {
                            TextField("预设名称", text: $editingName)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12.5))

                            Button(settingsStore.settings.selectedPresetID == currentID ? "已是默认" : "设为默认") {
                                settingsStore.update { $0.selectedPresetID = currentID }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(settingsStore.settings.selectedPresetID == currentID)

                            if !editingIsBuiltIn {
                                Button(role: .destructive) {
                                    deleteSelectedPreset()
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(Color(nsColor: BlinkColor.dangerRed))
                                }
                                .buttonStyle(.borderless)
                                .help("删除自定义预设")
                            }
                        }

                        Text("审查策略说明")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)

                        TextEditor(text: $editingBody)
                            .font(.system(size: 12))
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .frame(height: 76)
                            .background(
                                RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                                    .fill(Color.primary.opacity(0.04))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                            )

                        Text("重点关注类别")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)

                        // 流式自适应可点按胶囊芯片组
                        ScrollView {
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 74), spacing: 6)],
                                alignment: .leading,
                                spacing: 6
                            ) {
                                ForEach(SensitiveCategory.allCases, id: \.self) { category in
                                    let checked = editingCategories.contains(category)
                                    Button {
                                        if checked {
                                            editingCategories.remove(category)
                                        } else {
                                            editingCategories.insert(category)
                                        }
                                    } label: {
                                        Text(category.localizedDisplayName)
                                            .font(.system(size: 11, weight: checked ? .semibold : .regular))
                                            .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 4)
                                            .frame(maxWidth: .infinity)
                                            .background(
                                                Capsule()
                                                    .fill(checked ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
                                            )
                                            .overlay(
                                                Capsule()
                                                    .strokeBorder(
                                                        checked ? Color.accentColor.opacity(0.45) : Color.clear,
                                                        lineWidth: 0.8
                                                    )
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        HStack {
                            Spacer()
                            Button("保存修改") {
                                saveEditingPreset()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(editingName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    } else {
                        Text("请选择左侧预设进行查看或编辑。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .padding(14)
            }
            .frame(height: 296)
        }
    }

    // MARK: 异步动作与数据同步

    private func refreshAvailability() {
        isCheckingAvailability = true
        let currentPreference = settingsStore.settings.aiEnginePreference
        Task {
            async let all = semanticRouter.allBackendAvailabilities()
            async let decisionResolved = semanticRouter.resolveDecisionEngine(for: nil)
            async let legacyResolved = semanticRouter.resolveEngine(for: nil)

            backendAvailabilities = await all
            let decision = await decisionResolved
            let legacy = await legacyResolved

            switch decision {
            case let .resolved(engine):
                activeResolution = .resolved(engine.id)
            case let .unavailable(decisionReason):
                if currentPreference != .decisionsAPI,
                   case let .resolved(legacyEngine) = legacy
                {
                    activeResolution = .resolved(legacyEngine.id)
                } else {
                    activeResolution = .unavailable(decisionReason)
                }
            }
            isCheckingAvailability = false
        }
    }

    private func subscribeToEmbeddedModelStatuses() async {
        guard let manager = embeddedModelManager else { return }
        await withTaskGroup(of: Void.self) { group in
            for model in manager.availableModels {
                group.addTask {
                    for await status in manager.statusStream(for: model.id) {
                        await MainActor.run {
                            modelStatuses[model.id] = status
                            if case .installed = status {
                                refreshAvailability()
                            } else if case .notInstalled = status {
                                refreshAvailability()
                            }
                        }
                    }
                }
            }
        }
    }

    private func startModelDownload(modelID: String, manager: any EmbeddedModelManaging) {
        modelActionError = nil
        let mirror = settingsStore.settings.embeddedModel.mirrorBaseURL
        Task {
            do {
                try await manager.download(modelID: modelID, mirrorBaseURL: mirror)
                settingsStore.update { $0.embeddedModel.selectedModelID = modelID }
                refreshAvailability()
            } catch is CancellationError {
                return
            } catch {
                modelActionError = "下载失败：\(error.localizedDescription)"
            }
        }
    }

    private func deleteInstalledModel(modelID: String, manager: any EmbeddedModelManaging) {
        modelActionError = nil
        Task {
            do {
                try await manager.deleteModel(modelID: modelID)
                refreshAvailability()
            } catch {
                modelActionError = "删除模型失败：\(error.localizedDescription)"
            }
        }
    }

    private func loadOpenAIAPIKeyFromKeychain() {
        do {
            openAIAPIKeyInput = try secretStore.loadAPIKey(account: KeychainSecretStore.openAIAPIKeyAccount) ?? ""
        } catch {
            openAIAPIKeyInput = ""
        }
    }

    private func persistOpenAIAPIKeyToKeychain() {
        do {
            try secretStore.saveAPIKey(openAIAPIKeyInput, account: KeychainSecretStore.openAIAPIKeyAccount)
            let trimmed = openAIAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            apiKeySavedNotice = trimmed.isEmpty ? "已从系统钥匙串清除 API Key" : "API Key 已安全更新至系统钥匙串"
        } catch {
            apiKeySavedNotice = "写入钥匙串失败：\(error.localizedDescription)"
        }
    }

    private func testOpenAIConnection() {
        persistOpenAIAPIKeyToKeychain()
        isTestingOpenAI = true
        openAITestResult = nil
        let config = settingsStore.settings.openAICompatible
        let key = openAIAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)

        Task {
            defer { isTestingOpenAI = false }
            do {
                let models = try await OpenAICompatibleEngine.testConnection(
                    config: config,
                    apiKey: key.isEmpty ? nil : key
                )
                fetchedOpenAIModels = models
                if settingsStore.settings.openAICompatible.modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let firstModel = models.first
                {
                    settingsStore.update { $0.openAICompatible.modelName = firstModel }
                }
                if models.isEmpty {
                    openAITestResult = (true, "连接成功（未返回模型列表，请手动填写模型名）")
                } else {
                    openAITestResult = (true, "连接成功，发现 \(models.count) 个可用模型")
                }
                refreshAvailability()
            } catch {
                openAITestResult = (false, error.localizedDescription)
            }
        }
    }

    private func updateDecisionsProvider(_ newProvider: DecisionsAPIProvider) {
        settingsStore.update { settings in
            let oldProvider = settings.decisionsAPI.provider
            let currentURL = settings.decisionsAPI.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let currentModel = settings.decisionsAPI.modelName.trimmingCharacters(in: .whitespacesAndNewlines)

            settings.decisionsAPI.provider = newProvider

            let isDefaultOrEmptyURL = currentURL.isEmpty
                || currentURL == oldProvider.defaultBaseURL
                || DecisionsAPIProvider.allCases.contains(where: { $0.defaultBaseURL == currentURL })
            if isDefaultOrEmptyURL {
                settings.decisionsAPI.baseURL = newProvider.defaultBaseURL
            }

            let isDefaultOrEmptyModel = currentModel.isEmpty
                || currentModel == oldProvider.defaultModelName
                || DecisionsAPIProvider.allCases.contains(where: { $0.defaultModelName == currentModel })
            if isDefaultOrEmptyModel {
                settings.decisionsAPI.modelName = newProvider.defaultModelName
            }
        }
        decisionsTestResult = nil
    }

    private func loadDecisionsAPIKeyFromKeychain() {
        do {
            decisionsAPIKeyInput = try secretStore.loadAPIKey(account: KeychainSecretStore.decisionsAPIKeyAccount) ?? ""
        } catch {
            decisionsAPIKeyInput = ""
        }
    }

    private func persistDecisionsAPIKeyToKeychain() {
        do {
            try secretStore.saveAPIKey(decisionsAPIKeyInput, account: KeychainSecretStore.decisionsAPIKeyAccount)
            let trimmed = decisionsAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            decisionsAPIKeySavedNotice = trimmed.isEmpty ? "已从系统钥匙串清除 API Key" : "API Key 已安全更新至系统钥匙串"
            refreshAvailability()
        } catch {
            decisionsAPIKeySavedNotice = "写入钥匙串失败：\(error.localizedDescription)"
        }
    }

    private func testDecisionsConnection() {
        persistDecisionsAPIKeyToKeychain()
        isTestingDecisions = true
        decisionsTestResult = nil
        let config = settingsStore.settings.decisionsAPI
        let key = decisionsAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveKey = key.isEmpty ? nil : key

        Task {
            defer { isTestingDecisions = false }
            do {
                let message: String
                switch config.provider {
                case .openAI:
                    message = try await OpenAIDecisionsEngine.testConnection(
                        config: config,
                        apiKey: effectiveKey
                    )
                case .gemini:
                    message = try await GeminiDecisionsEngine.testConnection(
                        config: config,
                        apiKey: effectiveKey
                    )
                }
                decisionsTestResult = (true, message)
                refreshAvailability()
            } catch {
                decisionsTestResult = (false, error.localizedDescription)
            }
        }
    }

    private func ensureValidSelection() {
        if let current = selectedPresetID, presetStore.preset(withID: current) != nil {
            loadEditor(for: current)
            return
        }
        let target = settingsStore.settings.selectedPresetID ?? presetStore.presets.first?.id
        selectedPresetID = target
        loadEditor(for: target)
    }

    private func loadEditor(for id: UUID?) {
        guard let id, let preset = presetStore.preset(withID: id) else { return }
        editingName = preset.name
        editingBody = preset.body
        editingCategories = Set(preset.categories)
        editingIsBuiltIn = preset.isBuiltIn
    }

    private func createNewPreset() {
        let created = PromptPreset(
            name: "自定义预设",
            body: "识别并打码需要保密的个人或业务敏感信息。",
            categories: [.personName, .phone, .email, .credential, .custom],
            isBuiltIn: false
        )
        presetStore.add(created)
        selectedPresetID = created.id
        loadEditor(for: created.id)
    }

    private func saveEditingPreset() {
        guard let id = selectedPresetID, let original = presetStore.preset(withID: id) else { return }
        let updated = PromptPreset(
            id: original.id,
            name: editingName.trimmingCharacters(in: .whitespacesAndNewlines),
            body: editingBody.trimmingCharacters(in: .whitespacesAndNewlines),
            categories: SensitiveCategory.allCases.filter { editingCategories.contains($0) },
            isBuiltIn: original.isBuiltIn
        )
        presetStore.update(updated)
    }

    private func deleteSelectedPreset() {
        guard let id = selectedPresetID else { return }
        if settingsStore.settings.selectedPresetID == id {
            settingsStore.update { $0.selectedPresetID = presetStore.presets.first(where: { $0.id != id })?.id }
        }
        presetStore.delete(id: id)
        selectedPresetID = presetStore.presets.first?.id
        loadEditor(for: selectedPresetID)
    }
}

// MARK: - 4. 权限管理页

private struct PermissionsSettingsPage: View {
    let permissionChecker: PermissionChecking

    @State private var screenStatus: PermissionStatus = .denied
    @State private var accessibilityStatus: PermissionStatus = .denied

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 顶部状态摘要卡片
            SettingsCard {
                HStack(spacing: 12) {
                    let isReady = (screenStatus == .authorized)
                    let tint = isReady ? Color(nsColor: BlinkColor.readyGreen) : Color(nsColor: BlinkColor.warnAmber)
                    ZStack {
                        RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                            .fill(tint.opacity(0.14))
                            .frame(width: 32, height: 32)
                        Image(systemName: isReady ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(tint)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isReady ? "核心权限已就绪，可随时按快捷键截屏" : "请先授予屏幕录制权限以启用截屏与打码")
                            .font(.system(size: 13, weight: .semibold))
                        Text("所有画面与文本处理均在您的 Mac 本地执行")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("刷新") {
                        refresh()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }

            // 分组权限卡片
            SettingsCard(title: "系统权限管理") {
                permissionItem(
                    symbol: "record.circle",
                    symbolTint: Color(nsColor: BlinkColor.infoCalm),
                    title: "屏幕录制（必需）",
                    subtitle: "用于定格全屏画面、OCR 识别与本地 AI 打码。",
                    status: screenStatus,
                    onRequest: {
                        permissionChecker.requestScreenCaptureAccess()
                        refresh()
                    },
                    onOpenSettings: {
                        BlinkSystemSettingsHelper.openScreenCapturePrivacy()
                    }
                )

                SettingsRowDivider()

                permissionItem(
                    symbol: "cursorarrow.rays",
                    symbolTint: Color(nsColor: BlinkColor.aiIndigo),
                    title: "辅助功能（可选增强）",
                    subtitle: "用于窗口内 UI 元素吸附与 Shift 逐级扩大选区；未授权时自动降级为窗口级吸附。",
                    status: accessibilityStatus,
                    onRequest: {
                        permissionChecker.requestAccessibilityAccess(prompt: true)
                        refresh()
                    },
                    onOpenSettings: {
                        BlinkSystemSettingsHelper.openAccessibilityPrivacy()
                    }
                )

                SettingsRowDivider()

                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Text("授予屏幕录制权限后，macOS 可能需要重启 Blink 方可生效")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        .onAppear {
            refresh()
        }
    }

    private func permissionItem(
        symbol: String,
        symbolTint: Color,
        title: String,
        subtitle: String,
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
                Text(subtitle)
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
        .padding(.vertical, 13)
    }

    private func refresh() {
        screenStatus = permissionChecker.screenCaptureStatus()
        accessibilityStatus = permissionChecker.accessibilityStatus()
    }
}

// MARK: - 十六进制颜色辅助

private extension Color {
    init(hex: UInt32) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}
