# Blink 视觉重塑与界面工程规范（macOS 26/27 Liquid Glass）

本文定义 Blink 在 **macOS 26.0+**（兼容 **macOS 27+** 交互增强）下的原生 **Liquid Glass** 视觉体系、布局尺寸、色彩令牌、状态反馈与组件重构方案，直接指导 `Modules/BlinkUI` 与 `Modules/BlinkCanvas` 的工程落地。

---

## 0. 架构红线与设计准则

### 0.1 UI 技术栈边界（严禁越界）

| 界面模块 | 源码位置 | 强制技术栈 | 核心材质与渲染原语 |
|---------|---------|-----------|-------------------|
| 全屏定格遮罩与选区 | `Overlay/OverlayPanel.swift` | **纯 AppKit** | `CALayer` / `CAShapeLayer` + `NSGlassEffectView`（尺寸胶囊） |
| 实时像素放大镜 | `Overlay/PixelMagnifierView.swift` | **纯 AppKit** | `CGContext` 单遍自绘最近邻网格 + 深色高对比信息底座 |
| 截屏悬浮工具栏 | `Overlay/FloatingToolbarPanel.swift` | **纯 AppKit** | 独立 `GlassPillHostView`（外投影层 + `NSGlassEffectView`） |
| 浮动贴图窗口 | `Pin/PinWindowController.swift` | **纯 AppKit** | `NSPanel` + `CGContext` + `NSGlassEffectView` 瞬态徽章 |
| 辅助工作台窗口壳与画布 | `Assistant/AssistantWindowController.swift` | **纯 AppKit** | `.unified` `NSToolbar` + `NSSplitViewController` + 悬浮缩放胶囊 |
| 辅助工作台右侧检查器 | `Assistant/AssistantSidebarView.swift` | **SwiftUI**（`NSHostingController`） | `NSSplitViewItem(inspectorWithViewController:)` + 分区圆角卡片 |
| 设置窗口与权限引导 | `Settings/*.swift` | **SwiftUI**（`NSHostingController`） | `.fullSizeContentView` 透明标题栏 + `NavigationSplitView` |

### 0.2 设计气质标杆

1. **原生通透（macOS 26/27 Liquid Glass）**：悬浮控件与导航侧栏使用系统原生动态玻璃折射材质，遵循同心圆角几何（`R_outer = R_inner + Padding`），拒绝手糊 `NSVisualEffectView(.hudWindow)` 生硬灰片。
2. **精密仪器感（CleanShot X / Snipaste 级克制）**：屏幕取景区域保持高对比双层细锐边线、等宽数字对齐（零抖动）与极低视觉噪音；严禁廉价霓虹渐变、大面积彩色背景洗底或过度装饰动画。
3. **`NSGlassEffectView` 工程铁律**：
   - **必须**将内部子树挂载到 `glassView.contentView = contentStack`，**严禁**直接对 `NSGlassEffectView` 调用 `addSubview(_:)`（AppKit 仅保证 `contentView` 处于玻璃合成通道内，直接 `addSubview` 会导致层级错乱）。
   - **外投影隔离**：`NSGlassEffectView` 自身负责圆角裁切与高光边缘，外层浮起阴影统一加在包裹它的透明宿主 `NSView`（`wantsLayer = true, layer?.masksToBounds = false`）上，避免阴影被裁切或出现矩形窗口黑框。

---

## 1. 全局视觉令牌（Design Tokens）

建议在 `Modules/BlinkUI/Sources/Shared/BlinkDesignTokens.swift` 中集中定义为常量枚举，供 AppKit 与 SwiftUI 共享。

### 1.1 圆角体系（`BlinkRadius`）

所有非胶囊矩形均启用连续曲率圆角（AppKit：`layer.cornerCurve = .continuous`；SwiftUI：`RoundedRectangle(cornerRadius: r, style: .continuous)`）。

| 令牌名 | 数值 | 适用场景与同心几何推导 |
|--------|------|----------------------|
| `pill` | `height / 2` | 悬浮工具栏主条（`42pt → R21`）、二级属性条（`34pt → R17`）、Toast 状态条（`30pt → R15`）、选区尺寸胶囊（`24pt → R12`）、画布缩放胶囊（`30pt → R15`） |
| `toolbarItem` | `15pt` | 主工具栏内部按钮与胶囊（外高 `42pt` 减上下内边距 `6pt` = 高 `30pt`；`R21 - 6pt = R15` 严格同心） |
| `secondaryItem` | `13pt` | 二级属性条内部模式按钮（外高 `34pt` 减上下内边距 `4pt` = 高 `26pt`；`R17 - 4pt = R13` 严格同心） |
| `cardLarge` | `14pt` | `PixelMagnifierView` 整体外框、设置页分组卡片、权限引导卡片 |
| `cardMedium` | `12pt` | 辅助窗口右侧栏分区卡片、设置顶部状态摘要横幅 |
| `popover` | `10pt` | 临时 AI 指令输入浮层、建议列表单项卡片（`SuggestionCardRow`） |
| `control` | `8pt` | 侧栏导航选中行、多行文本编辑框（`TextEditor`）、内联告警横幅 |
| `badge` | `6pt` | 设置侧栏 `24×24pt` 彩色图标徽章、建议列表 `24×24pt` 敏感类别徽章、贴图窗口外框 |
| `swatch` | `4pt` | 放大镜 `14×14pt` 实时取色预览色块 |

### 1.2 玻璃材质选型与无障碍兜底（`BlinkGlass`）

| 场景 | 首选原生实现（macOS 26+） | macOS 27+ 增强 | 降低透明度兜底（Reduce Transparency） |
|------|--------------------------|---------------|--------------------------------------|
| 悬浮交互胶囊（主工具栏、二级条、画布缩放条） | `NSGlassEffectView`：`style = .regular`，`cornerRadius = height / 2` | `if #available(macOS 27.0, *) { effectIsInteractive = true }` | 监听 `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification`；当 `accessibilityDisplayShouldReduceTransparency == true` 时隐藏玻璃层，回退为不透明 `NSColor.windowBackgroundColor` + `1.0pt` `NSColor.separatorColor` 描边 |
| 悬浮只读徽章（尺寸胶囊、Toast 状态条、贴图缩放提示） | `NSGlassEffectView`：`style = .regular`，`effectIsInteractive = false` | 保持 `effectIsInteractive = false`（避免鼠标掠过触发多余折射反馈） | 回退为 `NSColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 0.96)` + `1.0pt` `white.withAlphaComponent(0.22)` 描边 |
| 多胶囊并列容器（`FloatingToolbarPanel` 垂直栈） | 各行各自使用独立 `GlassPillHostView`，行间距 `6pt`（**不使用** `NSGlassEffectContainerView` 粘连融合，保持清晰独立的胶囊边界） | — | 同上 |
| SwiftUI 侧栏与微徽章 | 窗口侧栏由 `NavigationSplitView` / `NSSplitViewItem(inspectorWithViewController:)` 原生托管；内部悬浮小胶囊用 `.glassEffect(.regular, in: .capsule)` | 可选交互芯片使用 `.glassEffect(.regular.interactive(), in: .capsule)` | 读取 `@Environment(\.accessibilityReduceTransparency)`，为 `true` 时卡片底色改用实色 `Color(nsColor: .controlBackgroundColor)` + `1.0pt` 边框 |

```swift
// AppKit 通用玻璃胶囊封装蓝图（供 FloatingToolbarPanel / OverlayDimensionPill / CanvasZoomBarView 复用）
@MainActor
final class GlassPillHostView: NSView {
    let glassView = NSGlassEffectView()
    private let fallbackSurface = NSView()
    private let radius: CGFloat
    private let interactive: Bool

    init(cornerRadius: CGFloat, interactive: Bool, shadowLevel: ShadowSpec = .floatingPill) {
        self.radius = cornerRadius
        self.interactive = interactive
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        shadowLevel.apply(to: layer)

        glassView.style = .regular
        glassView.cornerRadius = cornerRadius
        if #available(macOS 27.0, *) {
            glassView.effectIsInteractive = interactive
        }
        glassView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glassView)
        // 约束四边贴齐 bounds，业务子视图统一赋值给 glassView.contentView
    }
}
```

### 1.3 阴影层级（`BlinkShadow`）

注意 AppKit 默认左下原点下向下投影 `shadowOffset.height` 为负值；`isFlipped == true` 视图的 `CALayer` 若几何翻转则按实测视觉向下偏移统一校准。

| 层级 | 用途 | `color` | `opacity`（浅 / 深） | `radius` | `offset` | 附加边缘线 |
|------|------|---------|---------------------|----------|----------|-----------|
| `L1 · Card` | 设置分组卡片、侧栏分区卡片 | 无外投影 | `0` | `0` | `.zero` | `0.5pt` 内描边：`black 0.07`（浅）/ `white 0.10`（深） |
| `L2 · Canvas` | 辅助窗口画布内截图原图边界 | `.black` | `0.16` / `0.42` | `18pt` | `(0, -6)` | `0.5pt` `separatorColor.withAlphaComponent(0.45)` |
| `L3 · Pill` | 悬浮工具栏主条、二级条、Toast、缩放胶囊 | `.black` | `0.22` / `0.38` | `16pt` | `(0, -5)` | 由 `NSGlassEffectView` 自带光学高光边呈现 |
| `L4 · Loupe` | 像素放大镜、浮动贴图窗口 | `.black` | `0.36` / `0.50` | `20pt` | `(0, -8)` | 外环 `1.0pt` `white 0.28` + 内环 `0.5pt` `black 0.35` |

### 1.4 语义配色令牌（`BlinkColor`）

| 语义角色 | 浅色模式（Light） | 深色模式（Dark） | 适用范围与克制原则 |
|---------|------------------|-----------------|-------------------|
| 主强调色 `accent` | `NSColor.controlAccentColor` | `NSColor.controlAccentColor` | 工具栏「完成」主按钮、工具激活态文字与描边、表单主操作 |
| 选区吸附蓝 `snapBlue` | `#007AFF` | `#0A84FF` | 窗口/AX 元素吸附框描边（`1.5pt`）、填充（`alpha 0.06`）与柔和外发光（`alpha 0.32`） |
| AI 语义紫 `aiIndigo` | `#5E5CE6`（`systemIndigo`） | `#7D7AFF`（`systemIndigo`） | **仅点缀使用**：AI 打码按钮微底色（`alpha 0.10`）、`AI 语义` 来源胶囊（`alpha 0.14`）、设置 AI 徽章 |
| 就绪绿 `readyGreen` | `#28CD41`（`systemGreen`） | `#32D74B`（`systemGreen`） | 权限已授权徽章、本地模型就绪圆点、复制成功勾号 |
| 区域/信息蓝 `infoCalm` | `#007AFF`（底 `alpha 0.08`） | `#0A84FF`（底 `alpha 0.14`） | `.deviceNotEligible` 友好说明态、「快速通道守护中」状态胶囊 |
| 警示琥珀色 `warnAmber` | `#FF9500`（底 `alpha 0.10`） | `#FF9F0A`（底 `alpha 0.16`） | 安全策略跳过行、未定位敏感词、悬停高亮联动选框、模型未开启提醒 |
| 危险红 `dangerRed` | `#FF3B30` | `#FF453A` | 正则语法错误提示、快捷键冲突提示、工具栏取消按钮悬停微染红 |
| 画布工作台底色 `workbenchBg` | `#ECEEF2` | `#16171A` | 辅助窗口左侧 `NSScrollView` 背景，确保纯白网页截图与深色终端截图均边界分明 |
| 卡片表面色 `cardSurface` | `#FFFFFF`（`alpha 0.82`） | `#FFFFFF`（`alpha 0.05`） | 设置页与辅助侧栏内的圆角分组卡片底色 |

### 1.5 字体与排版阶梯（`BlinkTypography`）

| 层级 | 字族与 API | 字号 / 字重 | 用途 |
|------|-----------|------------|------|
| 页面大标题 | `.system(size: 18, weight: .semibold)` | `18pt Semibold` | 设置窗口右侧详情区顶部页面标题 |
| 卡片分组标题 | `.system(size: 13, weight: .semibold)` | `13pt Semibold` | 设置分组标题、辅助侧栏卡片标题 |
| 标准控件正文 | `.system(size: 13, weight: .regular)` | `13pt Regular` | 设置项主文案、侧栏导航项文字 |
| 紧凑列表标题 | `.system(size: 12.5, weight: .medium)` | `12.5pt Medium` | 打码建议类别标题、工具栏主动作文字 |
| 辅助说明文案 | `.system(size: 11.5, weight: .regular)` | `11.5pt Regular` | 设置项副标题、Toast 状态文本、打码理由说明 |
| 微型胶囊标签 | `.system(size: 10.5, weight: .semibold)` | `10.5pt Semibold` | `AI 语义` / `规则` / `内置` / `快速通道守护中` 状态胶囊 |
| 动态数值读数 | `NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)` | `11.5pt Medium` | **强制等宽数字**：选区尺寸胶囊、放大镜坐标/宽高、缩放百分比（拖拽时宽度恒定不跳动） |
| 代码与色值 | `NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)` | `11.5pt Semibold` | 放大镜 HEX/RGB 色值、正则表达式规则、OCR 校对编辑器（`12pt Regular`） |

---

## 2. 设置窗口重构（`SettingsWindowController`）

废弃旧版生硬的顶部 `TabView` 与局促 `Form`，升级为 macOS 26 系统设置同款的全高通透玻璃侧栏 + 右侧大圆角卡片流。

### 2.1 窗口壳与分栏规格

- **AppKit `NSWindow` 配置**：
  - `styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]`
  - `titlebarAppearsTransparent = true`
  - `titleVisibility = .hidden`
  - `toolbarStyle = .unified`
  - 默认内容尺寸：`760 × 540pt`，最小尺寸：`700 × 480pt`。
- **SwiftUI `NavigationSplitView` 结构**：
  - `NavigationSplitView(columnVisibility: .constant(.all))` 配合 `.toolbar(removing: .sidebarToggle)` 锁定双栏常驻。
  - **左侧导航栏**：固定宽度 `.navigationSplitViewColumnWidth(min: 200, ideal: 200, max: 200)`，顶部预留红黄绿窗口控制钮呼吸区（系统自动安全区 + `8pt` 顶部间距）。
  - **右侧详情区**：`minWidth: 520pt`，包裹于 `ScrollView` 内，内容容器 `VStack(alignment: .leading, spacing: 18)`，内边距 `EdgeInsets(top: 20, leading: 28, bottom: 28, trailing: 28)`，最大内容宽度约束 `maxWidth: 640pt`（大窗拉宽时保持阅读行宽克制）。

```
┌──────────────────────────────────────────────────────────────────────────┐
│ ● ● ●               │  AI 与预设                                         │
│                     │                                                    │
│  ┌────────────────┐ │  ┌──────────────────────────────────────────────┐  │
│  │ [⚙] 通用       │ │  │ [🛡] 本地语义打码引擎      [快速通道守护中] │  │
│  │ [🙈] 打码规则   │ │  │ 当前地区暂未开放端侧接口；视觉与规则通道正常 │  │
│  │ [✨] AI 与预设 ◀│ │  │ ──────────────────────────────────────────── │  │
│  │ [🔒] 权限       │ │  │ 启用本地 AI 语义打码（可用时自动增强）  [●]  │  │
│  └────────────────┘ │  └──────────────────────────────────────────────┘  │
│                     │                                                    │
│       200pt         │  Prompt 预设模板                   [+ 新建] [重置] │
│     固定通透侧栏     │  ┌──────────────┬───────────────────────────────┐  │
│                     │  │ ★ 通用隐私    │ 名称: [通用隐私      ] [默认] │  │
│                     │  │   开发者      │ 策略: [识别截图中的个人隐私…] │  │
│                     │  │   聊天记录    │ 关注: (人名) (手机) (密钥)... │  │
│                     │  │   财务票据    │                    [保存修改] │  │
│                     │  └──────────────┴───────────────────────────────┘  │
└─────────────────────┴────────────────────────────────────────────────────┘
```

### 2.2 左侧 4 项导航徽章规范

每个导航行高 `34pt`，水平内边距 `8pt`，行间距 `4pt`，圆角 `8pt`。左侧图标置于 **`24 × 24pt` 连续圆角矩形（`cornerRadius: 6pt`）** 内，填充柔和垂直线性渐变，中心绘制 `13pt Semibold` 纯白 SF Symbol：

| 导航枚举 | 标题 | SF Symbol | 徽章线性渐变（Top → Bottom） |
|---------|------|-----------|----------------------------|
| `.general` | 通用 | `gearshape.fill` | `#8E939E` → `#636873`（中性金属灰） |
| `.rules` | 打码规则 | `eye.slash.fill` | `#3B82F6` → `#1D4ED8`（光学湛蓝） |
| `.aiPresets` | AI 与预设 | `wand.and.sparkles` | `#7C6AF2` → `#5842D8`（克制靛紫） |
| `.permissions` | 权限 | `lock.shield.fill` | `#34C759` → `#1E9E44`（安全翠绿） |

### 2.3 右侧分组卡片通用组件（`SettingsCard`）

- 废弃默认局促的 `Form(.grouped)`，自定义 `SettingsCard` 与 `SettingsRow`：
  - 外框：`RoundedRectangle(cornerRadius: 14, style: .continuous)`，填充 `BlinkColor.cardSurface`，描边 `0.5pt` `Color.primary.opacity(0.08)`。
  - 行高与内边距：单行最小高度 `44pt`，内边距 `horizontal: 16pt, vertical: 10pt`；同行间分割线使用左侧缩进 `16pt` 的 `Divider().opacity(0.45)`。
- **各分页核心布局细则**：
  1. **通用页**：
     - **顶部状态摘要卡片**：左侧 `36×36pt` 应用徽标 + `"Blink 极速截屏与隐私打码"`，右侧以键帽胶囊展示当前生效快捷键（如 ``截屏 `F1` `` · ``贴图 `F3` ``）。
     - **卡片 1「启动与快捷键」**：开机自启开关（`Toggle(.switch)`）；快捷键录制按钮改造成**键帽胶囊样式**（高 `26pt`，等宽字体，录制态描边脉冲高亮 `Color.accentColor` 并显示 `"按下新快捷键 (Esc 取消)"`；冲突时在行内下方展示 `exclamationmark.circle.fill` 红色提示与右侧紧凑 `"恢复默认"` 按钮）。
     - **卡片 2「截图与导出」**：包含鼠标指针开关、默认保存格式（`PNG / JPEG / HEIC` 分段选择）、默认保存路径（`folder.fill` 图标 + 中间截断路径 + `"更改…"` 按钮）、默认文本打码样式选择。
  2. **打码规则页**：
     - **顶部状态摘要卡片**：动态统计已启用检测器数量（如 `"已启用 9/9 项本地快速通道检测 · 离线毫秒级响应"`），副标题注明 `"身份证、银行卡与密钥凭证强制采用不可逆纯色块遮挡"`。
     - **卡片 1「快速通道检测开关」**：双列网格（列间距 `16pt`，行高 `38pt`），每项带 `14pt` 灰阶类别 SF Symbol + 标题 + 右对齐小型 `Toggle(.switch)`（涵盖：人脸、二维码与条码、手机号、电子邮箱、身份证号、银行卡号、IP 地址、API Key 与凭证，以及若底层提供 `naturalLanguageNER` 时的「自然语言命名实体（人名/机构/地址）」开关）。
     - **卡片 2「自定义敏感词与正则」**：顶部内联添加栏（`[词|正则]` 分段 `108pt` + 圆角输入框 + 类别菜单 `104pt` + `"添加"` 按钮；正则非法时即时在输入框下方展示单行语法诊断）；下方规则列表行悬停时浮现右侧垃圾桶图标（`trash`），空态展示 `"尚未添加自定义规则，支持大小写不敏感词条或正则表达式"`。
  3. **AI 与预设页（重点重构 Apple AI 状态卡片与多后端引擎面板）**：
     - **顶部状态摘要卡片（`AIEngineStatusCard`）** 按 `DetailedEngineAvailability` 严格区分三种视觉语气，**严禁对地区/机型限制展示刺眼红叉或报错三角**：
       - **状态 A `.available`**：左侧 `32×32pt` 绿色柔光徽章（`checkmark.circle.fill`），右上角绿色胶囊 `"已就绪"`；主文案 `"Apple Foundation Models 本地语义引擎可用"`，副文案 `"截图上下文完全在本机内存推理，零网络传输"`；右侧附 `"刷新"` 图标按钮。
       - **状态 B `.unavailable(.deviceNotEligible)`（国行/地区或机型受限友好态）**：
         - 图标：`32×32pt` 静谧蓝底圆角徽章 + `checkmark.shield.fill`（`Color.blue`）。
         - 状态胶囊：右上角展示 **`"快速通道守护中"`**（背景 `Color.blue.opacity(0.12)`，前景 `Color.blue`，`10.5pt Semibold`）。
         - 主文案：**`"当前设备或地区暂未开放 Apple Intelligence 端侧接口"`**（`13pt Semibold`，`Color.primary`）。
         - 解释副文案：**`"常见于国行设备或地区限制，Apple 系统端侧接口暂不可调用。当前 Vision 视觉、NLTagger 实体与规则快速通道均正常工作；如需大模型深度语义审查，可在下方切换至「内嵌离线模型 (MLX)」或本地 Ollama / OpenAI 兼容端点。"`**（`11.5pt`，`Color.secondary`，行距 `3pt`）。
         - 操作区：仅保留轻量 `"重新检测"` 按钮（隐藏无意义的 `"系统设置…"` 跳转）。
       - **状态 C `.unavailable(.appleIntelligenceNotEnabled)` / `.modelNotReady`**：
         - 图标：`32×32pt` 琥珀色徽章（`sparkles` 或 `arrow.down.circle.fill`），右上角琥珀色胶囊 `"待开启"` / `"准备中"`；附带主操作 `"打开系统设置…"` 与 `"刷新"`。
     - **卡片 2「语义引擎路由与后端配置」（配合 `AIEnginePreference` 动态展开）**：
       - 首行总开关：`Toggle("启用 AI 语义打码（不可用时自动降级快速通道）")`；次行引擎路由选择：`Picker("推理后端")`（分段或菜单：`自动优先` / `Apple Intelligence` / `内嵌模型 (MLX)` / `OpenAI 兼容`）。
       - **选择「内嵌模型 (MLX)」或处于受限设备下的自动推荐折叠区**：展示精选 4-bit 量化模型列表行（行高 `48pt`，左模型名 + 体积与推荐内存徽章，右状态动作：未安装显示 `"下载"` 按钮，下载中显示线性 `ProgressView` + 百分比等宽读数 + `xmark.circle.fill` 取消钮，已安装显示绿色 `"已就绪"` 胶囊 + `trash` 清理钮），底部附紧凑的 `"下载源镜像"` 输入行（占位符 `https://hf-mirror.com`）与 `"空闲自动释放内存"` 选择。
       - **选择「OpenAI 兼容」时展开**：预设服务商快捷分段（`Ollama 本地` / `LM Studio` / `自定义`）、等宽 `Base URL` 输入框、`NSSecureTextField` / `SecureField` 密钥输入（标注 `"安全存储于系统钥匙串"`）、模型名称输入或下拉菜单，以及右侧带旋转菊花与绿色通过反馈的 `"测试连接并获取模型"` 按钮。
     - **卡片 3「Prompt 预设工作区」**：总高 `280pt`，内嵌左右双栏（左 `190pt` 圆角预设列表，默认项带金色 `star.fill` 与 `"默认"` 微标；右栏编辑卡片中，「重点关注类别」从局促复选框升级为**流式可点按胶囊芯片组 `CategoryChipGrid`**，选中态填充 `accentColor.opacity(0.16)` + `accentColor` 文字）。
  4. **权限页（同步对齐 `PermissionOnboardingWindowController`）**：
     - **顶部状态摘要卡片**：`screenStatus == .authorized` 时展示绿色盾牌 `"核心权限已就绪，可随时按快捷键截屏"`；未授权时展示琥珀色盾牌 `"请先授予屏幕录制权限以启用截屏与打码"`。
     - **分组权限卡片**：每项左侧配 `32×32pt` 浅底图标（`record.circle` / `cursorarrow.rays`），右侧已授权显示绿色 `"已授权"` 胶囊（`checkmark.circle.fill`），未授权显示 `"请求授权"`（`.borderedProminent`）与 `"系统设置…"`（`.bordered`），底部固定单行温和提示 `"授予屏幕录制权限后，macOS 可能需要重启 Blink 方可生效"`。

---

## 3. 截屏悬浮工具栏重构（`FloatingToolbarPanel`，纯 AppKit）

### 3.1 按钮精简与交互状态机简化（20 → 16 紧凑单元 / 13 核心功能键）

1. **移除独立「选择」按钮**：
   - 初始选区确认后 `selectedTool == nil`（工具栏无绘制按钮高亮），默认即为**智能选择与调整态**：
     - 在 `OverlayController` 中：当 `selectedTool == nil` 时，若鼠标点中已存在的矢量标注或打码建议框，直接交由 `CanvasView`（`.select` 模式）执行选中/拖动标注或切换打码框开关；若点击选区空白处则拖动整个选区，拖拽 8 控点则缩放选区。
   - **取消当前绘制工具**：再次点击当前已高亮的工具按钮，或按一次 `Esc` / 右键，立即切回 `selectedTool == nil` 默认选择态并收起二级属性条。
2. **三合一「打码笔」主按钮**：
   - 将原「马赛克 / 高斯模糊 / 纯色打码」3 个主栏按钮合并为 **1 个「打码笔」按钮**。
   - `FloatingToolbarPanel` 内部维护 `activeRedactionTool: CanvasTool`（初始值读取用户默认设置映射的 `.mosaic` / `.blur` / `.solidRedact`）。
   - 主按钮图标随当前选中的打码样式实时同步（马赛克 `checkerboard.rectangle`、高斯模糊 `drop.halffull`、纯色块 `rectangle.fill`），一眼可知当前画笔效果。
   - 激活「打码笔」后，下方二级属性胶囊展开 **3 档可视化打码样式切换器**。
3. **主工具栏完整分组序列**：

```
╭──────────────────────────────────────────────────────────────────────────────────────╮
│ [□] [○] [↗] [✎] │ [▦] [T] [①] │ [↶] [↷] │ [⊞] [✨│▾] │ [📌] [◫] │ [↓] [✓ 完成] [✕] │
╰──────────────────────────────────────────────────────────────────────────────────────╯
   几何与手绘(4)     打码与文字(3)   历史(2)    识别与AI(2)   流转(2)       终结动作(3)
```

| 分组 | 序号 | 控件功能 | SF Symbol | 尺寸（宽×高） | 快捷键提示（Tooltip） |
|------|------|---------|-----------|--------------|----------------------|
| 1. 几何手绘 | 1 | 矩形 | `rectangle` | `30 × 30pt` | `"矩形标注"` |
| | 2 | 椭圆 | `circle` | `30 × 30pt` | `"椭圆标注"` |
| | 3 | 箭头 | `arrow.up.right` | `30 × 30pt` | `"箭头标注"` |
| | 4 | 画笔 | `scribble.variable` | `30 × 30pt` | `"自由画笔"` |
| 2. 打码文字 | 5 | 打码笔（三合一） | 动态同步样式图标 | `30 × 30pt` | `"手动打码（在下方切换马赛克/模糊/纯色）"` |
| | 6 | 文字 | `textformat` | `30 × 30pt` | `"文字标注"` |
| | 7 | 序号 | `1.circle` | `30 × 30pt` | `"递增序号标注"` |
| 3. 历史栈 | 8 | 撤销 | `arrow.uturn.backward` | `30 × 30pt` | `"撤销 (⌘Z)"` |
| | 9 | 重做 | `arrow.uturn.forward` | `30 × 30pt` | `"重做 (⇧⌘Z)"` |
| 4. 智能能力 | 10 | OCR 复制 | `doc.text.viewfinder` | `30 × 30pt` | `"一键识别并复制文字"` |
| | 11 | AI 打码组合胶囊 | `wand.and.sparkles` + `chevron.down` | `48 × 30pt` | 左 `"一键 AI 隐私打码"` / 右 `"切换预设或输入临时指令"` |
| 5. 工作流转 | 12 | 贴图 | `pin` | `30 × 30pt` | `"贴图置顶"` |
| | 13 | 辅助精修 | `sidebar.right` | `30 × 30pt` | `"在辅助工作台中精细编辑"` |
| 6. 终结动作 | 14 | 保存 | `square.and.arrow.down` | `30 × 30pt` | `"保存截图 (⌘S，按住 ⌥ 快速保存)"` |
| | 15 | 完成复制（主强调） | `checkmark` + `"完成"` | `58 × 30pt` | `"复制到剪贴板并完成 (⌘C / Return)"` |
| | 16 | 取消 | `xmark` | `30 × 30pt` | `"退出截屏 (Esc)"` |

### 3.2 主工具栏精确几何与微胶囊视觉状态

- **外层胶囊尺寸**：固定高度 `42pt`，圆角 `21pt`（`NSGlassEffectView`，`style = .regular`）。
- **内边距与间距**：`edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)`；同组按钮间距 `2pt`；组间分割线为 `1pt × 16pt` 竖线（`NSColor.separatorColor.withAlphaComponent(0.45)`），左右各留 `5pt` 呼吸间距（可通过包裹宽度 `11pt` 的居中容器视图实现）。
- **普通图标微胶囊（`ToolbarIconButton`，`30 × 30pt`，`cornerRadius = 15pt`）**：
  - 图标配置：`NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)`。
  - 通过 `NSTrackingArea`（`.mouseEnteredAndExited, .activeAlways`）驱动四态：
    - **静止态**：背景透明，`contentTintColor = .labelColor`。
    - **悬停态（Hover）**：填充 `NSColor.labelColor.withAlphaComponent(0.09)`（取消按钮 `xmark` 悬停特化为 `NSColor.systemRed.withAlphaComponent(0.14)` + 图标染红 `.systemRed`）。
    - **按下态（Pressed）**：填充 `NSColor.labelColor.withAlphaComponent(0.16)`。
    - **激活选中态（Active Tool）**：填充 `NSColor.controlAccentColor.withAlphaComponent(0.18)`，描边 `1.0pt` `NSColor.controlAccentColor.withAlphaComponent(0.38)`，`contentTintColor = .controlAccentColor`。
    - **禁用态（Disabled）**：`alphaValue = 0.32`，忽略悬停高亮。
- **AI 打码精致组合微胶囊（`AISplitPillView`，`48 × 30pt`，`cornerRadius = 15pt`）**：
  - 整体外框：静止态带极克制的靛紫微底色 `NSColor.systemIndigo.withAlphaComponent(0.10)` 与 `0.8pt` `NSColor.systemIndigo.withAlphaComponent(0.26)` 描边，在工具栏中温和醒目但不刺眼。
  - 左半区（`30 × 30pt`）：绘制 `wand.and.sparkles`（`13pt medium`，`NSColor.systemIndigo`）；推理运行中（`isRedacting == true`）切换为 `14 × 14pt` `NSProgressIndicator` 旋转菊花或高亮脉冲态。
  - 中间分割线：`0.5pt × 14pt`，`NSColor.systemIndigo.withAlphaComponent(0.24)`。
  - 右半区（`17 × 30pt`）：绘制 `chevron.down`（`9pt bold`，`NSColor.systemIndigo`），点击在按钮正下方/正上方弹出预设 `NSMenu`（内置预设 + 自定义预设 + `"输入临时指令并立即打码…"`）。
- **「完成」主强调胶囊（`58 × 30pt`，`cornerRadius = 15pt`）**：
  - 填充实色 `NSColor.controlAccentColor`（悬停时叠加 `white 0.12` 提亮，按下时叠加 `black 0.12` 压暗）。
  - 内部水平居中排列 `checkmark`（`11.5pt bold`）+ `4pt` 间距 + `"完成"`（`12pt semibold`），纯白前景 `.white`。

### 3.3 二级属性胶囊与 Toast 状态胶囊

`rootStack` 采用垂直排列（`spacing = 6pt`，**右对齐或居中对齐主栏**：`rootStack.alignment = .trailing`，使展开二级条与状态条时与主工具栏右侧齐平且不超出选区边界；当工具栏靠左贴边时自动切 `.leading`）。

```
  模式 A（选中「打码笔」）：
  ╭───────────────────────────────────────╮
  │ [▦ 马赛克]  [◐ 高斯模糊]  [■ 纯色块]  │   ← 高 34pt，R17，NSGlassEffectView
  ╰───────────────────────────────────────╯

  模式 B（选中矩形/椭圆/箭头/画笔）：
  ╭─────────────────────────────────────────────────────╮
  │ (●) ● ● ● ● ● ● ○ │  [ · ]  [ • ]  [ ● ]  [ ⬤ ]    │   ← 8 色带白环 + 4 档实心线宽圆点
  ╰─────────────────────────────────────────────────────╯

  模式 C（选中文字/序号）：
  ╭─────────────────────────────────────────────────────╮
  │ (●) ● ● ● ● ● ● ○ │  [Aa]   [Aa]   [Aa]   [Aa]     │   ← 8 色带白环 + 4 档字号阶梯预览
  ╰─────────────────────────────────────────────────────╯
```

1. **二级属性胶囊（`secondaryGlassPill`）**：
   - 外观：高 `34pt`，圆角 `17pt`，`NSGlassEffectView`（`style = .regular`），内边距 `NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)`，内部间距 `5pt`。
   - **打码样式切换器（打码笔激活时）**：3 个图标+文字微胶囊（高 `26pt`，圆角 `13pt`，水平内边距 `10pt`，字号 `11.5pt medium`，图标 `12pt`），选中项填充 `controlAccentColor.withAlphaComponent(0.20)` + `controlAccentColor` 前景。
   - **颜色圆点选择器（`ColorSwatchButton`，`22 × 22pt` 点击热区）**：
     - 未选中：中心绘制 `14 × 14pt` 实心色圆 + `0.8pt` 对比细边（白色块用 `black.withAlphaComponent(0.25)` 描边，其余用 `white.withAlphaComponent(0.35)` 描边）。
     - **选中态（白环双层高亮）**：中心色圆缩至 `13 × 13pt`，紧贴绘制 `1.5pt` 纯白内环，外围再绘 `1.5pt` `NSColor.controlAccentColor` 外环（总外径 `19 × 19pt`），在深浅玻璃底与黑白双色上均清晰锐利。
   - **可视化线宽圆点按钮（`StrokeDotButton`，`26 × 26pt`，圆角 `13pt`）**：
     - 彻底废弃干瘪文字 `"细/标准/粗/特粗"`，在按钮中心自绘直径分别为 **`3pt / 5pt / 8pt / 11pt`** 的实心圆点（对应画布 `2 / 4 / 7 / 11 px`），选中态底部衬托 `26 × 26pt` `controlAccentColor.withAlphaComponent(0.18)` 圆背景，圆点染色 `.controlAccentColor`。
   - **可视化字号阶梯按钮（`FontSizeStepButton`，`28 × 26pt`，圆角 `13pt`）**：
     - 绘制 `"Aa"` 字样，按四档依次采用 `10pt / 11.5pt / 13.5pt / 15.5pt Semibold` 递增渲染（对应画布 `16 / 24 / 34 / 46 px`），直观传达字号比例。
2. **Toast 状态胶囊（`statusGlassPill`）**：
   - 外观：高 `30pt`，圆角 `15pt`，`NSGlassEffectView`（`style = .regular, effectIsInteractive = false`），内边距 `top: 5, left: 12, bottom: 5, right: 12`，间距 `6pt`。
   - 前置状态图标：进行中显示 `14×14pt` `NSProgressIndicator`；成功（已复制/已标记）显示 `checkmark.circle.fill`（`12.5pt`，`.systemGreen`）；降级/跳过提示显示 `info.circle.fill` 或 `exclamationmark.circle.fill`（`12.5pt`，`.systemOrange`）。
   - 平滑显隐过渡：调用 `showStatus` / `hideStatus` 时（若 `!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion`），通过 `NSAnimationContext.runAnimationGroup` 执行 `0.16s` `easeOut` 的 `alphaValue`（`0 ↔ 1`）渐变。
3. **临时 AI 指令输入浮层（`QuickDirectiveViewController`）**：
   - `NSPopover` 尺寸 `320 × 96pt`，内边距 `12pt`；首行左标题 `"临时 AI 打码指令"`（`12pt semibold`）+ 右侧浅灰胶囊 `"仅本次生效"`（`10pt`）；次行圆角 `NSTextField`（高 `26pt`，占位符 `"例如：隐藏所有客户名、项目代号与合同金额"`）；末行右对齐主强调按钮 `"立即打码 ⏎"`（`controlSize = .small`, `bezelColor = .controlAccentColor`）。

---

## 4. 截屏遮罩、选区与像素放大镜重构（`OverlayPanel`、`PixelMagnifierView`）

### 4.1 暗化层、吸附高亮框与选区双层边线（`OverlayView`）

| 图层元素 | 现状痛点 | 重构精确参数 |
|---------|---------|-------------|
| 暗化镂空层 `dimMaskLayer` | `black 0.42` 偏重，深色模式下遮盖底层窗口细节 | `NSColor.black.withAlphaComponent(0.35)`，`fillRule = .evenOdd`，通透感更自然且保持选区聚焦 |
| 窗口/AX 吸附框 `snapHighlightLayer` | `2pt systemCyan` 偏刺眼，无光晕层次 | 描边：`1.5pt` `NSColor.systemBlue`；填充：`NSColor.systemBlue.withAlphaComponent(0.06)`；柔和光晕：`shadowColor = NSColor.systemBlue.cgColor`，`shadowOpacity = 0.35`，`shadowRadius = 6pt`，`shadowOffset = .zero` |
| 选区边框（双层对比） | 单层白线配模糊黑阴影在纯白底上发虚发脏 | 拆分为上下紧贴的两层无阴影锐利 `CAShapeLayer`：底层 `selectionOuterStrokeLayer`（`strokeColor = NSColor.black.withAlphaComponent(0.48)`，`lineWidth = 2.5`）+ 顶层 `selectionInnerStrokeLayer`（`strokeColor = NSColor.white.withAlphaComponent(0.96)`，`lineWidth = 1.5`），亮暗背景下均呈现手术刀般锐利的 `1.5pt` 边界 |
| 8 个缩放控点 `handleLayers` | `8×8pt` 蓝边小方块生硬粗糙 | 改为 **`9 × 9pt` 纯白圆点**（`cornerRadius = 4.5pt`）：填充 `.white`，描边 `1.0pt` `NSColor.black.withAlphaComponent(0.26)`，外投影 `opacity = 0.28, radius = 2.5pt, offset = (0, -1)`；命中容差 `tolerance = 10pt`（`20×20pt` 隐形热区） |

### 4.2 选区尺寸胶囊（`OverlayDimensionPill`）

- 废弃原先黑灰死板方块（`cornerRadius: 5`），升级为 **`GlassPillHostView`（`NSGlassEffectView`，高 `24pt`，圆角 `12pt`，`effectIsInteractive = false`）**。
- 水平内边距 `10pt`，内部采用单一富文本 `NSAttributedString` 渲染：
  - 主尺寸读数：`"1280 × 800"`，`NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)`，颜色 `NSColor.labelColor`。
  - AX 层级附加提示（存在时）：`"  ·  元素 1/4 ⇧"`，`NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)`，颜色 `NSColor.secondaryLabelColor`。
- 定位规则：默认置于选区左上角上方 `8pt`（`x = rect.minX, y = rect.minY - 32`）；当上方空间不足时平滑内移至选区内部左上角 `8pt`（`x = rect.minX + 8, y = rect.minY + 8`），避免与底部悬浮工具栏冲突。

### 4.3 像素放大镜重构（`PixelMagnifierView`）

```
╭───────────────────────╮  ← 整体 150 × 216pt，统一大圆角 14pt (continuous)
│ ░░░░░░░│░░░░░░░       │
│ ░░░░░░░│░░░░░░░       │  15 × 15 像素最近邻网格 (150 × 150pt，单格 10pt)
│ ───────┼───────       │  黑白双环中心取色框 + 柔和半透明白色十字准线
│ ░░░░░░░│░░░░░░░       │
├───────────────────────┤  ← 1pt 顶部高光分割线 (white 0.14)
│ [■] #2F80ED      HEX  │  ← Row 1: 14×14pt 圆角(R4)色块 + 等宽色值 + 格式微标
│ XY  1420, 680         │  ← Row 2: 等宽对齐坐标（框选时切换为 WH  640 × 420）
│ C 复制色值 · ⇧ 切换   │  ← Row 3: 低调键位提示 (white 0.48)
╰───────────────────────╯
```

- **精确尺寸与圆角**：
  - 网格区：`gridDimension = 15`，`cellPoints = 10pt` → `150 × 150pt`（保持整数像素点长，杜绝亚像素模糊）。
  - 底部信息底座：`infoHeight = 66pt` → 整体固定尺寸 **`150 × 216pt`**。
  - 统一外轮廓圆角：**`14pt`**（`CGPath(roundedRect: bounds, cornerWidth: 14, cornerHeight: 14)`），外层 `layer.shadowOpacity = 0.36, shadowRadius = 20, shadowOffset = CGSize(width: 0, height: -8)`。
- **网格与准线细节**：
  - 网格细线：`0.5pt` `NSColor.black.withAlphaComponent(0.14)`。
  - 十字准线（避开中心格）：摒弃刺眼青色，改用 `1.0pt` `NSColor.white.withAlphaComponent(0.65)` 叠底 `2.0pt` `NSColor.black.withAlphaComponent(0.28)`，在任意色相底图上都不产生色彩干扰。
  - 中心像素框（`10 × 10pt`）：外扩 `0.5pt` 绘制 `1.8pt` 纯黑框，内缩 `0.5pt` 绘制 `1.2pt` 纯白框。
- **底部高对比信息区（`150 × 66pt`）**：
  - 背景填充深色高对比底座 `NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 0.92)`（确保取色色块与白色等宽文字在纯白桌面上依然恒定清晰），顶沿绘制 `1.0pt` `NSColor.white.withAlphaComponent(0.14)` 高光分割线。
  - **第 1 行（`y = 150 + 9`）**：
    - 左侧 `x = 10`：**`14 × 14pt` 圆角色块（`cornerRadius: 4pt`）**，填充 `sample.cgColor`，内描 `1.0pt` `white.withAlphaComponent(0.70)` + 外描 `0.5pt` `black.withAlphaComponent(0.45)`。
    - `x = 30`：色值文本（`#2F80ED` 或 `47, 128, 237`），字体 `monospacedSystemFont(ofSize: 11.5, weight: .semibold)`，纯白 `.white`；最右侧 `x = 118` 右对齐浅灰格式微标 `"HEX"` / `"RGB"`（`9.5pt semibold`，`white 0.45`）。
  - **第 2 行（`y = 150 + 28`）**：
    - 固定宽度标签 + 等宽数字排版（`monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)`）：
      - 存在选区/吸附尺寸时：左侧浅灰标签 `"WH"`（`white 0.48`）+ `x = 30` 对齐 `"640 × 420"`（`white 0.88`）。
      - 自由移动无吸附时：左侧浅灰标签 `"XY"`（`white 0.48`）+ `x = 30` 对齐 `"1420, 680"`（`white 0.88`）。
  - **第 3 行（`y = 150 + 46`）**：
    - `x = 10` 绘制精简快捷提示 `"C 复制 · ⇧ 切换格式"`（AX 多层吸附态显示 `"C 复制 · ⇧ 扩大父级"`），字体 `systemFont(ofSize: 9.5, weight: .regular)`，颜色 `white.withAlphaComponent(0.48)`。
- **双层精细外描边**：`restoreGState()` 后沿 `14pt` 圆角路径绘制外圈 `1.0pt` `NSColor.white.withAlphaComponent(0.28)` 与内缩 `1.0pt` 的 `0.5pt` `NSColor.black.withAlphaComponent(0.35)`。

---

## 5. 辅助编辑工作台重构（`AssistantWindowController` & `AssistantSidebarView`）

### 5.1 窗口框架与顶部 `NSToolbar` 重构

- **窗口壳配置**：
  - 默认尺寸 `1180 × 740pt`，最小尺寸 `900 × 560pt`，`toolbarStyle = .unified`。
  - 主标题 `window.title = "Blink 辅助编辑"`，副标题动态显示裁切像素尺寸 `window.subtitle = "\(Int(document.cropRect.rect.width)) × \(Int(document.cropRect.rect.height)) px"`（随裁切撤销自动更新）。
- **彻底重构 `NSToolbar`（告别 10 格拥挤分段与老旧 `NSPopUpButton`）**：

```
┌────────────────────────────────────────────────────────────────────────────────────────┐
│ ● ● ●  Blink 辅助编辑  │ [↖│□│○│↗│✎│▦│T│①]  (●) [•│●│⬤]  [↶│↷]     [✨ AI打码] [📌][↓][复制][◫] │
│        1280 × 800 px │                                                                │
├───────────────────────────────────────────────────────────┬────────────────────────────┤
│                                                           │  [ 隐私打码 (5) │ OCR 文本 ]│
│              中性工作台底色 (#ECEEF2 / #16171A)            │  ┌──────────────────────┐  │
│         ┌───────────────────────────────────────┐         │  │ AI 策略与自定义指令   │  │
│         │                                       │         │  │ [通用隐私 ▾]          │  │
│         │         截图画布（带柔和浮起投影）       │         │  │ [隐藏客户名与金额... ] │  │
│         │                                       │         │  │ [✨ 重跑 AI] [全量检测]│  │
│         └───────────────────────────────────────┘         │  └──────────────────────┘  │
│                                                           │  ┌──────────────────────┐  │
│                                                           │  │ 打码建议 (5/6 已启用) │  │
│                   ╭─────────────────────────╮             │  │ [✓] 🔑 密钥 [AI语义] │  │
│                   │ [−]  100% ▾  [+] │ [⤢]  │             │  │ [✓] 📱 手机 [规则]   │  │
│                   ╰─────────────────────────╯             │  └──────────────────────┘  │
└───────────────────────────────────────────────────────────┴────────────────────────────┘
```

| 工具栏项 ID | 控件形态 | 精确视觉与交互定义 |
|------------|---------|-------------------|
| `blink.assistant.tools` | 8 格 `NSSegmentedControl`（`.selectOne`） | 合并 3 个打码工具为第 6 格「打码笔」：`[cursorarrow, rectangle, circle, arrow.up.right, scribble.variable, checkerboard.rectangle, textformat, 1.circle]`，每格宽 `32pt`，告别 10 格挤压 |
| `blink.assistant.style` | 动态属性组（颜色圆点弹出钮 + 紧凑粗细/样式分段） | **非打码工具时**：显示 `28×28pt` 自定义 `ColorDotToolbarButton`（中心 `16×16pt` 当前颜色圆点，点击弹出 `204×42pt` `NSPopover` 横排 8 色圆点选择）+ 4 格紧凑 `NSSegmentedControl`（使用直径 `3/5/8/11pt` 实心圆点模板图标表示细/标准/粗/特粗）；**选中「打码笔」时**：自动切换为 3 格打码样式 `NSSegmentedControl`（`[马赛克 | 模糊 | 纯色]`）；**选中「选择」工具时**：禁用或弱化样式控件 |
| `blink.assistant.history` | 2 格 `NSToolbarItemGroup` | `arrow.uturn.backward` / `arrow.uturn.forward`，实时绑定 `undoManager.canUndo` / `canRedo` 更新 `isEnabled` |
| `.flexibleSpace` | 弹性间距 | 将绘制工具与右侧输出动作自然分离 |
| `blink.assistant.redact` | 强调动作按钮 | `NSMenuToolbarItem`（图标 `wand.and.sparkles` + 标题 `"AI 打码"`，主点击触发 `runRedaction(skipFastChannel: false)`，下拉箭头快速切换预设） |
| `blink.assistant.pin` | 图标按钮 | `pin`，将当前文档转为置顶贴图 |
| `blink.assistant.save` | 图标按钮 | `square.and.arrow.down`，弹出保存面板 |
| `blink.assistant.copy` | 主强调胶囊按钮 | `NSButton`（`bezelStyle = .toolbar`，`bezelColor = .controlAccentColor`，图标 `doc.on.doc` + `"复制"`），点击后图标短暂变为 `checkmark` `"已复制"`（`1.5s`）给予即时正向反馈 |
| `blink.assistant.inspector` | 侧栏折叠开关 | `sidebar.right`，调用 `splitViewController.toggleSidebar(nil)` 折叠/展开右侧检查器 |

### 5.2 左侧画布工作台与悬浮缩放胶囊（纯 AppKit）

1. **中性工作台背景与画布边界投影**：
   - `AssistantCanvasContainerViewController` 的根视图与 `scrollView.backgroundColor` 统一设为自适应动态颜色 `BlinkColor.workbenchBg`（浅色 `#ECEEF2`，深色 `#16171A`）。
   - 在 `CanvasView.draw(_:)`（当 `displayCropOnly == true` 时）：
     - 先填充 `BlinkColor.workbenchBg`（取代原先与纯白截图融为一体的 `windowBackgroundColor`）。
     - 在绘制 `imageToDraw` 前，在 `displayRect` 底部绘制柔和纸张投影（`context.setShadow(offset: CGSize(width: 0, height: 6), blur: 18, color: NSColor.black.withAlphaComponent(0.22).cgColor)` 填充等大底块），并在图像外沿绘制 `0.5pt` `NSColor.separatorColor.withAlphaComponent(0.45)` 细边框。
     - 若图像含透明通道，在 `displayRect` 内先铺绘 `8×8pt` 极浅棋盘格（浅色 `#FFFFFF / #F3F4F6`，深色 `#1F2024 / #26282D`）。
2. **底部悬浮缩放百分比胶囊（`CanvasZoomBarView`）**：
   - 使用 `GlassPillHostView`（`NSGlassEffectView`，高 `30pt`，圆角 `15pt`，`effectIsInteractive = true`），通过 Auto Layout 悬浮固定于左侧画布容器底部正中（距底边 `16pt`）。
   - 内部水平排列（内边距 `horizontal: 6pt, vertical: 4pt`，间距 `2pt`）：
     - **缩小按钮 `[−]`**（`22×22pt` 圆形按钮，SF Symbol `minus` `11pt medium`）：按档位阶梯缩小（`25% → 50% → 75% → 100% → 125% → 150% → 200% → 300% → 400%`）。
     - **百分比菜单按钮 `[100% ▾]`**（宽 `58pt`，高 `22pt`，字体 `monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)`）：实时显示有效缩放比例（基于 `fitScale * zoomScale` 换算真实像素百分比，或显示适配倍率），点击弹出菜单提供 `适配窗口 (⌘0)`、`实际像素 100% (⌘1)`、`50%`、`200%`、`400%`。
     - **放大按钮 `[+]`**（`22×22pt` 圆形按钮，SF Symbol `plus` `11pt medium`）：按档位阶梯放大。
     - `1pt × 12pt` 竖分割线。
     - **适配窗口按钮 `[⤢]`**（`22×22pt` 圆形按钮，SF Symbol `arrow.up.left.and.down.right.and.arrow.up.right.and.down.left` `10.5pt medium`，Tooltip `"适配窗口大小"`）：一键重置 `zoomScale = 1.0`。
   - 交互补充：开启触控板双指捏合手势（在 `CanvasView` 重写 `magnify(with:)` 累加更新 `zoomScale` 并回调 `updateCanvasFrameForScrollView()`）。

### 5.3 右侧 SwiftUI 检查器侧栏重构（`AssistantSidebarView`）

- **分栏挂载方式**：在 `AssistantWindowController` 中使用 `NSSplitViewItem(inspectorWithViewController: sidebarVC)`（创建后显式设置 `rightItem.minimumThickness = 320`，`rightItem.maximumThickness = 420`，`rightItem.canCollapse = true`），直接获得 macOS 26/27 原生全高通透检查器玻璃材质与细腻系统分割线，**彻底移除** `AssistantSidebarView` 根部生硬的 `.background(Color(nsColor: .controlBackgroundColor))` 与粗暴 `Divider()`。
- **顶部紧凑双模式分段切换（解决纵向挤压）**：
  - 侧栏顶部（`padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 6)`）放置双段 `Picker("", selection: $sidebarTab).pickerStyle(.segmented)`：
    - **段 1：`隐私打码`（带已启用数量后缀，如 `"隐私打码 (5)"`）** — 默认激活，承载「AI 策略卡片」+「打码建议清单卡片」，释放充裕纵向空间浏览建议列表。
    - **段 2：`OCR 文本`** — 独占全高卡片承载 OCR 文本校对与一键复制，告别原先仅 `110pt` 高的局促窄缝。

#### 5.3.1 「隐私打码」分段设计

外层 `VStack(spacing: 12)`，水平内边距 `12pt`，底部内边距 `12pt`：

1. **卡片 A：AI 打码策略卡片（`AIStrategyCard`）**
   - 容器：`RoundedRectangle(cornerRadius: 12, style: .continuous)`，填充 `BlinkColor.cardSurface`，描边 `0.5pt` `Color.primary.opacity(0.08)`，内边距 `12pt`，内部纵向间距 `8pt`。
   - 标题栏：左侧 `wand.and.sparkles`（`Color.indigo`）+ `"AI 打码策略"`（`13pt semibold`），右侧紧凑图标按钮 `bookmark`（Tooltip `"将当前指令另存为预设"`，点击弹出保存预设 `popover`）。
   - 预设选择行：`LabeledContent("预设")` + 右侧紧凑菜单 `Picker`。
   - 临时指令框：`TextField("补充临时要求，如：隐藏所有金额与内部代号", text: $session.customDirective, axis: .vertical)`，`lineLimit(2...3)`，自定义圆角背景（`cornerRadius: 8pt`，填充 `Color.primary.opacity(0.04)`，`0.5pt` 细描边，字号 `12pt`）。
   - 动作行：左侧主按钮 `Label("重跑 AI", systemImage: "sparkles")`（`.borderedProminent`，`.controlSize(.small)`）+ 次按钮 `"全量检测"`（`.bordered`，`.controlSize(.small)`）；运行中右侧展示取消按钮 `"停止"`（`xmark.circle`，调 `session.cancel()`）。
2. **卡片 B：打码建议清单卡片（`SuggestionsListCard`，弹性占满剩余高度）**
   - 容器：同款 `12pt` 圆角卡片，内边距 `12pt`。
   - 卡片头部：左侧 `"打码建议"`（`13pt semibold`）+ 计数微胶囊 `"\(enabledCount)/\(totalCount)"`（`10.5pt monospacedDigit`，`Color.primary.opacity(0.07)` 胶囊）；右侧当列表非空时提供轻量文字按钮 `"全选"` / `"全不选"`，运行中显示 `ProgressView().controlSize(.small)`。
   - **温和分级的内联横幅区**：
     - 若降级原因属于地区/机型不支持 Apple Intelligence：展示静谧蓝色信息条（`info.circle.fill` + `"当前仅运行视觉与规则快速通道"`），不渲染刺眼橙红警告。
     - 若存在 `skippedLineIndices`（安全护栏跳过行）：展示琥珀色提醒卡片（`hand.raised.fill` + `"安全策略跳过第 X 行，建议在画布手动框选打码"`，`cornerRadius: 8pt`）。
   - **打码建议行（`SuggestionCardRow`）排版与交互态**：
     - 外框：`RoundedRectangle(cornerRadius: 10, style: .continuous)`，内边距 `horizontal: 10pt, vertical: 8pt`，行间距 `6pt`。
     - 布局：`HStack(alignment: .center, spacing: 10)`：
       - 左：`Toggle("", isOn: ...).toggleStyle(.checkbox).labelsHidden()`。
       - 中左：**`24 × 24pt` 敏感类别圆角徽章（`cornerRadius: 6pt`）**，按敏感等级着色（高敏凭证/证件/卡号：`Color.red.opacity(0.12)` 底 + `.red` 图标；AI 语义项：`Color.indigo.opacity(0.12)` 底 + `.indigo` 图标；常规视觉/规则项：`Color.blue.opacity(0.12)` 底 + `.blue` 图标）。
       - 中间：`VStack(alignment: .leading, spacing: 2)`：
         - 首行：类别名（`12.5pt medium`，未勾选时降为 `.secondary`）+ 来源胶囊（`AI 语义` 靛紫 / `规则` 蓝 / `视觉` 青，`10pt semibold`，`Capsule`）。
         - 次行（有 `reason` 时）：判断理由（`11pt regular`，`.secondary`，`lineLimit(1)`，悬停完整 `help` 提示）。
       - 右侧：紧凑样式切换胶囊 `Menu`（显示图标 + `"马赛克"` / `"模糊"` / `"纯色"`，`11pt`，填充 `Color.primary.opacity(0.06)`，圆角 `Capsule`）。
     - **三态反馈**：
       - 常态（已勾选）：填充 `Color(nsColor: .windowBackgroundColor).opacity(0.65)`，描边 `0.5pt` `Color.primary.opacity(0.08)`。
       - 禁用态（未勾选）：整体 `opacity(0.62)`，底色透明，虚线或浅淡描边。
       - **悬停与画布联动高亮态（`isHighlighted`）**：填充 `Color.orange.opacity(0.12)`，描边 `1.2pt` `Color.orange.opacity(0.85)`；鼠标移入行时同步触发左侧 `CanvasView` 对应区域琥珀色高亮框，点击行平滑滚动定位到该区域。
   - **精致空态（Empty State）**：
     - 垂直居中展示 `28pt` `shield.lefthalf.filled`（`.tertiary`）+ 主文案 `"暂无自动打码建议"`（`12.5pt medium`，`.secondary`）+ 副文案 `"点击上方「全量检测」识别人脸、二维码与敏感文本"`（`11pt`，`.tertiary`）。

#### 5.3.2 「OCR 文本」分段设计

- 单张全高圆角卡片（`cornerRadius: 12pt`，内边距 `12pt`，外边距 `12pt`）：
  - 顶部工具行：左侧字符统计标签（如 `"共 18 行 · 426 字"`，`11.5pt monospacedDigit`，`.secondary`）；右侧 `"重新识别"`（`arrow.clockwise`，`.bordered`，`.small`）+ `"复制全文"`（`.borderedProminent`，`.small`，点击后 `1.8s` 内切换为绿色勾号 `"已复制"`）。
  - 文本编辑区：当 `editableOCRText.isEmpty && !session.isRunningOCR` 时展示居中空态卡片与 `"提取截图文字"` 主按钮；有内容时展示占满剩余高度的 `TextEditor`（字体 `.system(size: 12, design: .monospaced)`，行距 `.lineSpacing(3)`，内边距 `8pt`，背景 `Color(nsColor: .textBackgroundColor).opacity(0.75)`，圆角 `8pt`，描边 `0.5pt` `Color.primary.opacity(0.10)`）。

---

## 6. 施工核对清单（供编码 Worker 逐项验收）

1. **边界校验**：`Overlay/`、`Pin/`、`AssistantWindowController.swift` 中**零 `import SwiftUI`**；所有 `NSGlassEffectView` 均通过 `.contentView` 挂载内部栈，且具备 `accessibilityDisplayShouldReduceTransparency` 实色兜底。
2. **设置窗口**：`TabView` 已替换为 `.fullSizeContentView` + 透明标题栏 + `200pt` 固定侧栏（4 个 `24×24` 渐变圆角图标徽章）+ 右侧 `14pt` 大圆角分组卡片；`.deviceNotEligible` 展示静谧蓝色「快速通道守护中」友好卡片。
3. **悬浮工具栏**：主条高度 `42pt`（`R21`），无独立「选择」按钮，三合一「打码笔」随样式变图标并在二级条提供 3 档切换；8 色圆点具双层白环选中态，线宽/字号改为实心圆点与 `"Aa"` 阶梯预览；AI 打码带靛紫微强调组合胶囊，「完成」为主强调色胶囊。
4. **遮罩与放大镜**：暗化层 `0.35`，选区黑白双层 `1.5pt` 锐利边线，`9pt` 纯白圆控点；尺寸胶囊升级为 `24pt` 玻璃胶囊配等宽数字；放大镜 `150×216pt`、圆角 `14pt`、`14×14pt` 圆角色块、等宽 `HEX/XY/WH` 对齐排版。
5. **辅助工作台**：顶部 `NSToolbar` 压缩为 8 格工具分段 + 颜色圆点弹出器 + 可视化粗细分段；画布区采用 `#ECEEF2 / #16171A` 中性底色、原图柔和投影与底部 `30pt` 玻璃缩放胶囊；右侧检查器接入 `NSSplitViewItem(inspectorWithViewController:)` 通透材质与双分段 `12pt` 圆角卡片。
