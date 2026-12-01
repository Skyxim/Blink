import Foundation

// MARK: - 截图模式内快捷键解析模型

/// 截屏遮罩交互阶段（独立于 UI 层的纯值语义）。
public enum OverlayShortcutPhase: Sendable, Equatable {
    case selecting
    case adjusting
    case annotating
}

/// 截图模式内工具栏按数字键映射的绘图与打码工具。
public enum OverlayShortcutTool: String, Sendable, Equatable, CaseIterable {
    case rect
    case ellipse
    case arrow
    case pen
    case redactionBrush
    case text
    case counter
}

/// 参与截图内快捷键匹配的规范修饰键集合（忽略 CapsLock、NumPad、Function 等无关标志）。
public struct OverlayShortcutModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let command = OverlayShortcutModifiers(rawValue: 1 << 0)
    public static let shift = OverlayShortcutModifiers(rawValue: 1 << 1)
    public static let option = OverlayShortcutModifiers(rawValue: 1 << 2)
    public static let control = OverlayShortcutModifiers(rawValue: 1 << 3)
}

/// 截图模式内键盘事件解析出的可执行命令。
public enum OverlayShortcutCommand: Sendable, Equatable {
    case cancel
    case confirmCopy
    case save(quickSave: Bool)
    case selectFullScreen
    case undo
    case redo
    case copyPixelColor
    case deleteSelectedAnnotation
    case nudgeSelection(dx: Int, dy: Int)
    case toggleTool(OverlayShortcutTool)
    case activateOrCycleRedactionBrush
    case exitToolToSelect
    case adjustStyleSize(increase: Bool)
    case runOCRCopy
    case runAIRedaction
    case openCustomDirective
    case toggleOriginalPreview
    case pinSelection
    case openAssistant
}

/// 解析截图模式内键盘事件的只读上下文快照。
public struct OverlayShortcutContext: Sendable, Equatable {
    public let phase: OverlayShortcutPhase
    public let mode: CaptureMode
    public let isDragging: Bool
    public let hasSelectedAnnotation: Bool
    public let activeToolIsStyleAdjustable: Bool

    public init(
        phase: OverlayShortcutPhase,
        mode: CaptureMode = .standard,
        isDragging: Bool = false,
        hasSelectedAnnotation: Bool = false,
        activeToolIsStyleAdjustable: Bool = false
    ) {
        self.phase = phase
        self.mode = mode
        self.isDragging = isDragging
        self.hasSelectedAnnotation = hasSelectedAnnotation
        self.activeToolIsStyleAdjustable = activeToolIsStyleAdjustable
    }
}

public extension CaptureMode {
    /// 该模式在选区确认后是否进入完整工具栏编辑流程；为 `false` 时选区即刻执行直达收尾。
    var supportsFullOverlayActions: Bool {
        switch self {
        case .standard, .aiRedact:
            true
        case .ocr, .pin, .quickSave, .assistant:
            false
        }
    }
}

/// 截图模式内快捷键纯函数解析器（与设置页速查表共用单一键位定义）。
public enum OverlayShortcutResolver {
    public static func resolve(
        keyCode: UInt32,
        modifiers: OverlayShortcutModifiers,
        context: OverlayShortcutContext
    ) -> OverlayShortcutCommand? {
        // 1. Esc：随时触发分级取消
        if keyCode == HotKeyDescriptor.KeyCode.escape {
            return .cancel
        }

        // 2. Return / Keypad Enter：确认复制或执行当前直达模式动作
        if (keyCode == HotKeyDescriptor.KeyCode.return || keyCode == HotKeyDescriptor.KeyCode.keypadEnter),
           modifiers.isEmpty
        {
            if context.phase == .selecting, context.isDragging {
                return nil
            }
            return .confirmCopy
        }

        // 3. ⌘C：确认复制或执行当前直达模式动作
        if modifiers == .command, keyCode == HotKeyDescriptor.KeyCode.c {
            if context.phase == .selecting, context.isDragging {
                return nil
            }
            return .confirmCopy
        }

        // 4. ⌘A：选区前一键全选当前屏幕（直达模式会直接对整屏生效）
        if modifiers == .command,
           keyCode == HotKeyDescriptor.KeyCode.a,
           context.phase == .selecting,
           !context.isDragging
        {
            return .selectFullScreen
        }

        // 5. C（选区前或拖拽框选时）：复制当前放大镜像素色值
        if modifiers.isEmpty, keyCode == HotKeyDescriptor.KeyCode.c, context.phase == .selecting {
            return .copyPixelColor
        }

        // 6. 直达模式在选区前同样允许按对应动作键直接对当前吸附目标生效
        if !context.mode.supportsFullOverlayActions {
            guard context.phase == .selecting, !context.isDragging else { return nil }
            if modifiers.isEmpty {
                switch (context.mode, keyCode) {
                case (.ocr, HotKeyDescriptor.KeyCode.o),
                     (.pin, HotKeyDescriptor.KeyCode.p),
                     (.assistant, HotKeyDescriptor.KeyCode.e):
                    return .confirmCopy
                default:
                    break
                }
            }
            if context.mode == .quickSave,
               (modifiers == .command || modifiers == [.command, .option]),
               keyCode == HotKeyDescriptor.KeyCode.s
            {
                return .confirmCopy
            }
            return nil
        }

        // 以下快捷键作用于支持完整遮罩工具栏的模式（standard / aiRedact）。

        // 7. ⌘S / ⌥⌘S：保存截图 / 快速保存到默认目录
        if (modifiers == .command || modifiers == [.command, .option]),
           keyCode == HotKeyDescriptor.KeyCode.s
        {
            if context.phase == .selecting, context.isDragging {
                return nil
            }
            return .save(quickSave: modifiers.contains(.option))
        }

        // 8. ⌘Z / ⇧⌘Z：撤销与重做
        if context.phase != .selecting {
            if modifiers == .command, keyCode == HotKeyDescriptor.KeyCode.z {
                return .undo
            }
            if modifiers == [.command, .shift], keyCode == HotKeyDescriptor.KeyCode.z {
                return .redo
            }
        }

        // 9. ⌘K：打开临时 AI 打码指令输入框
        if modifiers == .command, keyCode == HotKeyDescriptor.KeyCode.k, !context.isDragging {
            return .openCustomDirective
        }

        // 10. Delete / Forward Delete：删除选中的标注
        if context.phase != .selecting,
           context.hasSelectedAnnotation,
           keyCode == HotKeyDescriptor.KeyCode.delete || keyCode == HotKeyDescriptor.KeyCode.forwardDelete
        {
            return .deleteSelectedAnnotation
        }

        // 11. 方向键：调整态按 1px（按住 Shift 为 10px）微调选区位置
        if context.phase == .adjusting,
           !context.isDragging,
           modifiers.isEmpty || modifiers == .shift
        {
            let step = modifiers.contains(.shift) ? 10 : 1
            switch keyCode {
            case HotKeyDescriptor.KeyCode.leftArrow:
                return .nudgeSelection(dx: -step, dy: 0)
            case HotKeyDescriptor.KeyCode.rightArrow:
                return .nudgeSelection(dx: step, dy: 0)
            case HotKeyDescriptor.KeyCode.downArrow:
                return .nudgeSelection(dx: 0, dy: step)
            case HotKeyDescriptor.KeyCode.upArrow:
                return .nudgeSelection(dx: 0, dy: -step)
            default:
                break
            }
        }

        // 12. 单键直达（无修饰键且非拖拽中）
        guard modifiers.isEmpty, !context.isDragging else { return nil }

        switch keyCode {
        // 数字 1–7：按悬浮工具栏顺序切换标注与打码工具
        case HotKeyDescriptor.KeyCode.num1:
            return .toggleTool(.rect)
        case HotKeyDescriptor.KeyCode.num2:
            return .toggleTool(.ellipse)
        case HotKeyDescriptor.KeyCode.num3:
            return .toggleTool(.arrow)
        case HotKeyDescriptor.KeyCode.num4:
            return .toggleTool(.pen)
        case HotKeyDescriptor.KeyCode.num5:
            return .toggleTool(.redactionBrush)
        case HotKeyDescriptor.KeyCode.num6:
            return .toggleTool(.text)
        case HotKeyDescriptor.KeyCode.num7:
            return .toggleTool(.counter)

        // M：快速激活打码笔；已在打码笔状态时循环切换马赛克 / 高斯模糊 / 纯色块
        case HotKeyDescriptor.KeyCode.m:
            return .activateOrCycleRedactionBrush

        // V：退出绘制工具回到智能选择与调整态
        case HotKeyDescriptor.KeyCode.v:
            return context.phase != .selecting ? .exitToolToSelect : nil

        // [ / ]：标注态调整线宽或字号
        case HotKeyDescriptor.KeyCode.leftBracket:
            return (context.phase == .annotating && context.activeToolIsStyleAdjustable)
                ? .adjustStyleSize(increase: false)
                : nil
        case HotKeyDescriptor.KeyCode.rightBracket:
            return (context.phase == .annotating && context.activeToolIsStyleAdjustable)
                ? .adjustStyleSize(increase: true)
                : nil

        // 高频智能与流转动作
        case HotKeyDescriptor.KeyCode.o:
            return .runOCRCopy
        case HotKeyDescriptor.KeyCode.d:
            return .runAIRedaction
        case HotKeyDescriptor.KeyCode.h:
            return context.phase != .selecting ? .toggleOriginalPreview : nil
        case HotKeyDescriptor.KeyCode.p:
            return .pinSelection
        case HotKeyDescriptor.KeyCode.e:
            return .openAssistant

        default:
            return nil
        }
    }
}

// MARK: - 截图模式内快捷键速查表目录（供设置页展示）

/// 速查表中的单条快捷键展示项。
public struct OverlayShortcutGuideItem: Sendable, Identifiable, Equatable {
    public let id: String
    public let keys: [String]
    public let title: String
    public let detail: String

    public init(id: String, keys: [String], title: String, detail: String) {
        self.id = id
        self.keys = keys
        self.title = title
        self.detail = detail
    }
}

/// 速查表分组。
public struct OverlayShortcutGuideSection: Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let items: [OverlayShortcutGuideItem]

    public init(id: String, title: String, items: [OverlayShortcutGuideItem]) {
        self.id = id
        self.title = title
        self.items = items
    }
}

/// 截图模式内快捷键速查表常量目录。
public enum OverlayShortcutCatalog {
    public static let sections: [OverlayShortcutGuideSection] = [
        OverlayShortcutGuideSection(
            id: "smart-actions",
            title: "智能打码、识别与流转",
            items: [
                OverlayShortcutGuideItem(
                    id: "ocr",
                    keys: ["O"],
                    title: "一键 OCR 提取文本",
                    detail: "识别选区文字并复制；选区前悬停按 O 可直接识别当前吸附窗口"
                ),
                OverlayShortcutGuideItem(
                    id: "ai-redact",
                    keys: ["D"],
                    title: "一键 AI 隐私打码",
                    detail: "按默认预设执行深度语义打码；选区前按 D 可直接锁定并打码"
                ),
                OverlayShortcutGuideItem(
                    id: "ai-directive",
                    keys: ["⌘K"],
                    title: "输入临时 AI 打码指令",
                    detail: "弹出自然语言指令框，仅本次生效并立即打码"
                ),
                OverlayShortcutGuideItem(
                    id: "mosaic-cycle",
                    keys: ["M"],
                    title: "快速手动打码 / 切换样式",
                    detail: "激活手动打码笔；激活后再次按 M 轮换马赛克、高斯模糊与纯色块"
                ),
                OverlayShortcutGuideItem(
                    id: "compare-original",
                    keys: ["H"],
                    title: "隐藏 / 显示打码对比原图",
                    detail: "仅切换预览便于核对，不影响导出时的隐私打码效果"
                ),
                OverlayShortcutGuideItem(
                    id: "pin",
                    keys: ["P"],
                    title: "贴图置顶",
                    detail: "生成浮动贴图窗口；选区前悬停按 P 可直接贴图当前吸附窗口"
                ),
                OverlayShortcutGuideItem(
                    id: "assistant",
                    keys: ["E"],
                    title: "在辅助工作台精细编辑",
                    detail: "移交当前文档至辅助窗口，继续勾选建议、改 Prompt 或校对 OCR"
                ),
            ]
        ),
        OverlayShortcutGuideSection(
            id: "tools",
            title: "标注工具与样式",
            items: [
                OverlayShortcutGuideItem(
                    id: "tool-1-4",
                    keys: ["1", "2", "3", "4"],
                    title: "矩形 / 椭圆 / 箭头 / 画笔",
                    detail: "按工具栏顺序切换，再按当前数字键取消"
                ),
                OverlayShortcutGuideItem(
                    id: "tool-5-7",
                    keys: ["5", "6", "7"],
                    title: "打码笔 / 文字 / 序号",
                    detail: "快速切换手动打码笔、文字标注与递增序号"
                ),
                OverlayShortcutGuideItem(
                    id: "select-tool",
                    keys: ["V"],
                    title: "回到选择与调整态",
                    detail: "退出当前绘制工具，可拖动选区、选中标注或点按打码框"
                ),
                OverlayShortcutGuideItem(
                    id: "size-step",
                    keys: ["[", "]"],
                    title: "减小 / 增大线宽或字号",
                    detail: "绘制标注工具激活时按四档调节粗细或字号"
                ),
            ]
        ),
        OverlayShortcutGuideSection(
            id: "selection-export",
            title: "选区、取色与导出",
            items: [
                OverlayShortcutGuideItem(
                    id: "select-all",
                    keys: ["⌘A"],
                    title: "全选当前屏幕",
                    detail: "选区前一键框选整屏（直达模式会直接对整屏执行）"
                ),
                OverlayShortcutGuideItem(
                    id: "color-pick",
                    keys: ["C", "⇧"],
                    title: "放大镜取色 / 扩大父级",
                    detail: "选区前按 C 复制色值；按 ⇧ 逐级扩大元素吸附或切换 HEX/RGB"
                ),
                OverlayShortcutGuideItem(
                    id: "nudge",
                    keys: ["←↑↓→", "⇧+方向键"],
                    title: "像素微调选区位置",
                    detail: "调整态按 1px 微调，配合 ⇧ 按 10px 快速移动"
                ),
                OverlayShortcutGuideItem(
                    id: "undo-delete",
                    keys: ["⌘Z", "⇧⌘Z", "⌫"],
                    title: "撤销 / 重做 / 删除选中标注",
                    detail: "编辑态支持完整撤销栈与删除当前选中的矢量标注"
                ),
                OverlayShortcutGuideItem(
                    id: "save-copy",
                    keys: ["⏎ / ⌘C", "⌘S", "⌥⌘S"],
                    title: "复制完成 / 保存 / 快速保存",
                    detail: "按 ⌥⌘S 直接保存到默认目录；按 Esc 分级取消或退出截屏"
                ),
            ]
        ),
    ]
}
