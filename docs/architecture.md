# Blink 架构与模块设计

Blink 是原生 macOS 截图工具：全局快捷键触发的极速定格截屏、窗口/元素吸附、像素放大镜、轻量标注与贴图，以及基于 Apple Vision 与本地大模型的一键隐私打码。本文是工程落地的总览设计；OCR 与 AI 打码管线细节见 [redaction-pipeline.md](redaction-pipeline.md)。

## 1. 目标与约束

| 维度 | 约束 |
|------|------|
| 平台 | macOS 26+，仅 Apple Silicon（arm64） |
| 语言 | Swift 6 语言模式，严格并发检查（`SWIFT_STRICT_CONCURRENCY = complete`） |
| 分发 | 非沙盒、Hardened Runtime、Developer ID 签名 + 公证 |
| App 形态 | 菜单栏常驻（`NSStatusItem`），`LSUIElement = YES`，无 Dock 图标 |
| UI 边界 | 核心交互全部 AppKit；SwiftUI 仅用于设置窗口、权限引导、辅助窗口侧栏等低频表单，经 `NSHostingController` 嵌入 |
| 隐私 | 截图、OCR、AI 推理全部在本机完成；唯一网络行为是用户显式触发的 MLX 模型下载 |
| 工程 | Tuist 管理工程与 SPM 依赖，工程文件不入库、不手改 |

性能预算（M1 基线，单 5K 屏 + 1 外接屏）：

| 环节 | 预算 |
|------|------|
| 快捷键按下 → 遮罩可见（已定格） | ≤ 150 ms |
| 鼠标移动 → 吸附框更新 | 单帧内（≤ 16 ms，AX 查询异步不阻塞） |
| 一键打码：快速通道（视觉 + 规则）结果上屏 | OCR 完成后 ≤ 100 ms |
| 一键打码：语义通道（Foundation Models）结果追加 | 1–4 s，可取消，不阻塞交互 |
| 复制到剪贴板 | ≤ 100 ms（5K 全屏 PNG） |

## 2. 系统全景

```mermaid
flowchart LR
    subgraph System["macOS 系统能力"]
        HK["Carbon HotKey"]
        SCK["ScreenCaptureKit"]
        CGW["CGWindowList"]
        AX["AXUIElement"]
        VIS["Vision"]
        FM["Foundation Models"]
        CI["Core Image + Metal"]
    end

    subgraph App["Blink.app（LSUIElement）"]
        Menu["菜单栏 / 快捷键"]
        Session["CaptureSession 协调器"]
        Overlay["定格遮罩 + 放大镜 + 悬浮工具栏"]
        Doc["CaptureDocument（共享文档）"]
        Assist["辅助窗口"]
        Pin["贴图窗口"]
        Redact["打码管线"]
    end

    HK --> Menu --> Session
    SCK --> Session
    CGW --> Overlay
    AX --> Overlay
    Session --> Overlay --> Doc
    Doc --> Assist
    Doc --> Pin
    Doc <--> Redact
    VIS --> Redact
    FM --> Redact
    CI --> Doc
```

核心决策：

1. **单文档多宿主**：一次截图产生唯一的 `CaptureDocument`（底图 + 矢量标注层 + 打码层 + 撤销栈）。悬浮工具栏、辅助窗口、贴图窗口都只是它的宿主视图，转场时移交同一实例，不做序列化拷贝，标注与打码状态天然一致。
2. **非破坏编辑、导出时扁平化**：标注与打码都以矢量/参数形式保存，屏幕绘制与导出走同一个 `DocumentRenderer`，保证所见即所得；导出产物一律像素级扁平化，不携带可还原的打码前数据与元数据。
3. **语义判断与坐标定位解耦**：大模型只回答"哪一行、哪段原文、为什么"，坐标永远来自 Vision 的词级包围盒反查，杜绝坐标幻觉。
4. **可插拔检测引擎 + 渐进式结果**：所有检测器实现统一协议；快速通道先上屏，语义通道结果流式追加；AI 不可用时自动降级为快速通道，不阻断流程。
5. **AppKit 主导、SwiftUI 局部嵌入**：高频交互（遮罩、放大镜、画布、工具栏）全部 AppKit 自绘，避免 SwiftUI 布局与动画开销；SwiftUI 只承载表单类界面。

## 3. Tuist 工程与模块拆分

### 3.1 目标清单

| 目标 | 产物类型 | 依赖 | 职责 |
|------|----------|------|------|
| `Blink` | `.app` | `BlinkUI`、`BlinkCapture`、`BlinkCanvas`、`BlinkRedaction`、`BlinkCore` | 入口、组合根（依赖装配）、菜单栏、快捷键注册、`CaptureSession` 协调、窗口生命周期 |
| `BlinkUI` | `.staticFramework` | `BlinkCanvas`、`BlinkCapture`、`BlinkRedaction`、`BlinkCore` | 定格遮罩、放大镜、悬浮工具栏、贴图窗口、辅助窗口壳；SwiftUI 设置/引导/侧栏 |
| `BlinkCanvas` | `.staticFramework` | `BlinkCore` | `CaptureDocument`、标注模型、编辑命令与撤销、工具控制器、`CanvasView`、`DocumentRenderer`（Core Image Metal）、导出 |
| `BlinkCapture` | `.staticFramework` | `BlinkCore` | ScreenCaptureKit 多屏定格、窗口列表与 Z 序、AX 元素吸附、权限检测、Carbon 快捷键封装 |
| `BlinkRedaction` | `.staticFramework` | `BlinkCore` | OCR、视觉检测、规则引擎、Foundation Models 语义引擎、定位反查、合并与降级编排 |
| `BlinkRedactionMLX` | `.staticFramework` | `BlinkRedaction`、`BlinkCore`、MLX Swift（SPM） | MLX 语义引擎与模型管理（Phase 4 引入，隔离重型依赖） |
| `BlinkCore` | `.staticFramework` | 无 | 领域模型、坐标空间与几何、检测协议、设置模型与持久化协议、日志 |
| `BlinkCoreTests` | `.unitTests` | `BlinkCore` | 几何换算、设置编解码 |
| `BlinkCanvasTests` | `.unitTests` | `BlinkCanvas` | 编辑命令/撤销、命中测试、渲染尺寸与扁平化 |
| `BlinkRedactionTests` | `.unitTests` | `BlinkRedaction` | 规则校验器、定位反查、合并去重；基于真实图片夹具的 OCR→打码端到端用例 |

约束：

- `BlinkCanvas`、`BlinkCapture`、`BlinkRedaction` 三者互不依赖，只通过 `BlinkCore` 中的类型交换数据，由 `BlinkUI` 与 App 编排。
- 只有 `BlinkUI` 与 `Blink` 可以 `import SwiftUI`；`BlinkCanvas` 只依赖 AppKit/Core Image/Metal；`BlinkRedaction` 与 `BlinkCapture` 不依赖任何 UI 框架（`BlinkCapture` 的权限引导 UI 位于 `BlinkUI`）。
- `BlinkRedactionMLX` 只被 App 组合根引用并注册到引擎注册表，其余模块对其无感知。

### 3.2 模块依赖拓扑

```mermaid
flowchart TD
    App["Blink (.app)"] --> UI["BlinkUI"]
    App --> MLX["BlinkRedactionMLX（Phase 4）"]
    UI --> Canvas["BlinkCanvas"]
    UI --> Capture["BlinkCapture"]
    UI --> Redaction["BlinkRedaction"]
    MLX --> Redaction
    MLX --> MLXPkg["MLX Swift（SPM）"]
    Canvas --> Core["BlinkCore"]
    Capture --> Core
    Redaction --> Core
    UI --> Core
```

### 3.3 目录结构

```
Blink/
├── Tuist.swift                      # Tuist 全局配置
├── Project.swift                    # 全部目标定义
├── Tuist/
│   ├── Package.swift                # SPM 外部依赖（Phase 4 前为空）
│   └── ProjectDescriptionHelpers/
│       └── Module.swift             # 统一的框架/测试目标模板
├── App/
│   ├── Sources/
│   │   ├── BlinkApp.swift            # @main，NSApplication 启动
│   │   ├── AppDelegate.swift
│   │   ├── CompositionRoot.swift    # 依赖装配
│   │   ├── StatusMenuController.swift
│   │   └── CaptureSession.swift     # 单次截图会话状态机
│   ├── Resources/                   # Assets、Localizable.xcstrings、内置 Prompt 预设
│   └── Blink.entitlements
├── Modules/
│   ├── BlinkCore/{Sources,Tests}
│   ├── BlinkCapture/Sources
│   ├── BlinkCanvas/{Sources,Tests}
│   ├── BlinkRedaction/{Sources,Tests,TestResources}
│   ├── BlinkRedactionMLX/Sources
│   └── BlinkUI/Sources
└── docs/
```

### 3.4 工程配置要点

| 项 | 值 |
|----|----|
| `MACOSX_DEPLOYMENT_TARGET` | `26.0` |
| `ARCHS` | `arm64` |
| `SWIFT_VERSION` | `6.0` |
| `SWIFT_STRICT_CONCURRENCY` | `complete` |
| `SWIFT_DEFAULT_ACTOR_ISOLATION` | `BlinkUI`、`BlinkCanvas`、App 设为 `MainActor`；`BlinkCore`、`BlinkCapture`、`BlinkRedaction` 保持 `nonisolated` |
| `ENABLE_HARDENED_RUNTIME` | `YES` |
| Info.plist | `LSUIElement = YES`，`LSMinimumSystemVersion = 26.0` |
| Entitlements | 关闭 App Sandbox；无需额外 entitlement（屏幕录制与辅助功能走 TCC 用户授权） |

外部依赖策略：Phase 0–3 零第三方依赖（快捷键用 Carbon `RegisterEventHotKey` 自行薄封装）；Phase 4 仅引入 MLX Swift 系列包，且限定在 `BlinkRedactionMLX`。

## 4. 核心类型与协议边界

### 4.1 坐标空间（BlinkCore）

截图涉及四套坐标系，统一在 `BlinkCore/Geometry` 中以强类型区分，禁止裸 `CGRect` 跨模块传递：

| 类型 | 原点与单位 | 来源 |
|------|-----------|------|
| `GlobalScreenRect` | 主屏左上角，点（points），Y 向下 | `CGWindowList`、ScreenCaptureKit、AX |
| `AppKitScreenRect` | 主屏左下角，点，Y 向上 | `NSScreen.frame`、`NSWindow` |
| `PixelRect` | 截图图像左上角，像素，Y 向下 | **文档规范坐标**：标注、打码、导出全部使用 |
| `NormalizedRect`（Vision） | 图像左下角，0–1 | Vision 观测结果，入库前立即转换为 `PixelRect` |

`DisplayGeometry` 记录每块屏的 `displayID`、全局点坐标 frame 与 `backingScaleFactor`，提供上述坐标之间的纯函数换算，是单测重点覆盖对象。

### 4.2 关键类型

```swift
// BlinkCore
public struct CapturedFrame: Sendable {            // 单屏定格结果，不可变
    public let displayID: CGDirectDisplayID
    public let image: CGImage                       // 原生像素分辨率
    public let geometry: DisplayGeometry
    public let windows: [WindowSnapshot]           // 定格瞬间的窗口列表（前→后）
}

public struct WindowSnapshot: Sendable, Hashable {
    public let windowID: CGWindowID
    public let pid: pid_t
    public let frame: GlobalScreenRect
    public let title: String?
}

public struct RedactionSuggestion: Sendable, Identifiable, Hashable {
    public let id: SuggestionID                    // 由来源锚点稳定派生，重跑后保持
    public var regions: [PixelRect]
    public let category: SensitiveCategory
    public let source: DetectionSource             // .face / .barcode / .rule / .keyword / .semantic(engineID)
    public let reason: String?
    public var isEnabled: Bool
}

// BlinkCanvas
@MainActor @Observable
public final class CaptureDocument {
    public let frame: CapturedFrame
    public var cropRect: PixelRect
    public private(set) var annotations: [Annotation]
    public private(set) var redactions: [RedactionItem]   // 手动打码 + 建议打码
    public let undoManager: UndoManager
    public func apply(_ edit: DocumentEdit)               // 唯一写入口，自动登记撤销
}
```

### 4.3 模块对外协议

| 模块 | 协议 / 门面 | 说明 |
|------|------------|------|
| BlinkCapture | `ScreenCapturing` | `func captureAllDisplays() async throws -> [CapturedFrame]` |
| BlinkCapture | `ElementHitTesting` | `func element(at: GlobalScreenRect.Point, in: WindowSnapshot) async -> GlobalScreenRect?`，带超时 |
| BlinkCapture | `PermissionChecking` | 屏幕录制 / 辅助功能授权状态查询与请求 |
| BlinkCapture | `HotKeyRegistering` | 注册、注销、冲突回报 |
| BlinkCanvas | `CanvasView` / `DocumentRenderer` | 宿主视图与渲染器，`render(document:scale:) -> CGImage` |
| BlinkCanvas | `DocumentExporter` | 剪贴板、文件（PNG/JPEG/HEIC）、贴图用扁平图 |
| BlinkRedaction | `RedactionPipeline` | `func run(_ request: RedactionRequest) -> AsyncThrowingStream<RedactionEvent, Error>` |
| BlinkRedaction | `SensitiveContentDetector` / `SemanticRedactionEngine` | 可插拔检测器与语义引擎，详见 [redaction-pipeline.md](redaction-pipeline.md) |
| BlinkCore | `SettingsStore` | 设置读取/写入与变更流 |

### 4.4 并发模型

```
MainActor ─ AppDelegate / CaptureSession / 全部 NSWindow、NSView / CaptureDocument
   │
   ├─ await ─▶ ScreenCaptureService (actor)      多屏并行截图、窗口列表
   ├─ await ─▶ AXHitTester (actor)               AX 查询，50 ms 消息超时，节流 30 Hz
   └─ for await ─▶ RedactionPipeline (actor)     OCR / 检测 / 语义推理，结果以事件流回主线程
```

- 跨隔离域传递的只有 `Sendable` 值类型；`CGImage` 不可变，`CapturedFrame` 作为值类型持有。
- 长任务全部绑定到 `Task` 并由会话持有句柄；会话结束、文档关闭或用户重跑时统一取消。
- `CaptureDocument` 只在主线程变更；后台结果通过 `DocumentEdit` 在主线程合入，保证撤销栈一致。

## 5. 截屏到辅助窗口的状态流

### 5.1 CaptureSession 状态机

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> CheckingPermission: 快捷键 / 菜单
    CheckingPermission --> Onboarding: 屏幕录制未授权
    Onboarding --> Idle: 引导完成或关闭
    CheckingPermission --> Freezing: 已授权
    Freezing --> Selecting: 全部屏幕定格完成，遮罩显示
    Freezing --> Idle: 截图失败（提示后退出）
    Selecting --> Selecting: 悬停吸附窗口/元素
    Selecting --> Adjusting: 单击确认吸附 / 拖拽选区
    Selecting --> Idle: Esc / 右键
    Adjusting --> Annotating: 选择标注工具或一键打码
    Adjusting --> Selecting: 右键（重选）
    Annotating --> Adjusting: 取消当前工具
    Adjusting --> Finishing: 复制 / 保存 / 贴图
    Annotating --> Finishing: 复制 / 保存 / 贴图
    Adjusting --> Assistant: 转入辅助窗口
    Annotating --> Assistant: 转入辅助窗口
    Finishing --> Idle: 导出完成，关闭遮罩
    Assistant --> [*]: 文档移交，会话结束
```

规则：

- 同一时刻只有一个活动会话；会话期间再次按快捷键视为取消并重新开始。
- `Assistant` 与 `Finishing(贴图)` 会把 `CaptureDocument` 移交给独立窗口，会话本身随之结束，遮罩立即释放，内存中仅保留被移交的文档。
- 辅助窗口与贴图窗口可同时存在多个，各自持有自己的文档。

### 5.2 定格时序

```mermaid
sequenceDiagram
    participant HK as HotKey
    participant S as CaptureSession
    participant P as PermissionChecking
    participant C as ScreenCaptureService
    participant O as OverlayController
    HK->>S: trigger
    S->>P: screenCaptureStatus()
    alt 未授权
        P-->>S: denied
        S->>O: 显示权限引导（SwiftUI）
    else 已授权
        par 每块屏并行
            S->>C: captureImage(display, excluding Blink)
        and
            S->>C: CGWindowListCopyWindowInfo(onScreenOnly)
        end
        C-->>S: [CapturedFrame]
        S->>O: 每屏创建遮罩 NSPanel 并贴定格图
        O-->>S: 用户选区 / 动作
    end
```

截图实现要点：

- 使用 `SCScreenshotManager.captureImage(contentFilter:configuration:)`，每块屏一个 `SCContentFilter(display:excludingApplications:exceptingWindows:)`，排除 Blink 自身窗口（贴图窗口按设置可选择保留）；`SCStreamConfiguration` 宽高设为屏幕点尺寸 × `backingScaleFactor`，`showsCursor` 按设置。
- `SCShareableContent` 在 App 启动与屏幕配置变化（`NSApplication.didChangeScreenParametersNotification`）时预取并缓存显示器对象，避免每次触发付出枚举开销。
- 窗口列表用 `CGWindowListCopyWindowInfo(.optionOnScreenOnly)`：天然前→后 Z 序，过滤 `kCGWindowLayer != 0`、透明度为 0 与尺寸过小的窗口。
- 选区限定在单块屏内；跨屏拼接不在当前范围。

## 6. 交互组件设计（AppKit）

### 6.1 菜单栏与快捷键

- `NSStatusItem` 菜单：截图、贴图上次截图、打开辅助窗口、设置、退出。
- `HotKeyCenter`：Carbon `RegisterEventHotKey` + `InstallEventHandler`，回调中切回 MainActor；注册失败（与其他 App 冲突）回报给设置页标红提示。
- 默认快捷键：截图 `F1`，贴图剪贴板 `F3`（与 Snipaste 习惯一致，可修改）。

### 6.2 定格遮罩 `OverlayPanel`

- 每块屏一个无边框 `NSPanel`：`styleMask = [.borderless, .nonactivatingPanel]`，`level = .screenSaver`，`collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]`，覆盖 `canBecomeKey = true` 以接收键盘（Esc、方向键微调、文字输入）。
- 显示前调用 `NSApp.activate()`；所有遮罩共享一个 `OverlayController`，鼠标跨屏时切换 key 窗口。
- 绘制分层（`CALayer`，避免整屏 `draw(_:)`）：定格底图层 → 半透明暗化层（选区处镂空）→ 选区边框与控制点层 → 吸附高亮层 → 放大镜层。

### 6.3 吸附

```
鼠标移动 ─▶ 命中 WindowSnapshot（前→后第一个包含点的窗口，O(n) 纯计算，同步）
          └▶ 节流 30 Hz ─▶ AXHitTester.element(at:in:)（异步，50 ms 超时）
                            ├─ 成功：高亮最内层可见元素（按 Shift 逐级向父元素扩大）
                            └─ 超时 / 未授权辅助功能：保持窗口级吸附
```

- AX 查询对窗口所属进程的 `AXUIElementCreateApplication(pid)` 执行 `AXUIElementCopyElementAtPosition`，避免命中 Blink 自身遮罩。
- 辅助功能权限是可选增强：未授权时仅提供窗口级吸附，设置页提示可开启。

### 6.4 像素放大镜

- 定格后一次性将 `CGImage` 解码为 BGRA 连续缓冲（`vImage`），取色 O(1)。
- 以光标为中心取 N×N 像素，最近邻放大绘制网格与十字准线，显示坐标、选区尺寸、HEX/RGB；按 `C` 复制颜色值，按 `Shift` 切换颜色格式。
- 靠近屏幕边缘时自动翻转到光标另一侧。

### 6.5 悬浮工具栏

- 选区确定后吸附在选区下沿（空间不足时翻到上沿或内部），随选区移动；独立子 `NSPanel`，避免与遮罩事件冲突。
- 工具：矩形、椭圆、箭头、画笔、马赛克/模糊刷、文字、序号；撤销/重做；OCR 复制；一键打码（右键/长按弹出 Prompt 预设菜单）；贴图；保存；复制；转入辅助窗口。
- 二级属性条（颜色、粗细、字号）在选中工具时展开。

### 6.6 画布与渲染（BlinkCanvas）

- `Annotation` 为值类型枚举：`rect`、`ellipse`、`arrow`、`pen(path)`、`text`、`counter`，含样式与 `PixelRect` 几何。
- `RedactionItem`：区域列表 + 样式（像素化 / 高斯模糊 / 纯色块）+ 来源（手动或 `SuggestionID`）+ 启用状态。
- 渲染管线：底图与打码层由 Core Image 合成（`CIPixellate`、`CIGaussianBlur`、`CIConstantColorGenerator` 按区域 mask 合成），使用 `CIContext(mtlDevice:)`，结果缓存为纹理，仅在打码层变化时重算；矢量标注用 Core Graphics 绘制于上层。
- `CanvasView` 读取 `@Observable` 文档属性，依赖 macOS 26 AppKit 对 Observation 的自动追踪（`draw`/`layout`/`updateLayer` 中读取即注册失效）。
- 导出：同一 `DocumentRenderer` 以 1× 像素比例离屏渲染并裁切 `cropRect`。
- 安全默认值：凭证类与证件类建议默认使用纯色块；模糊仅用于人脸等非文字区域，避免文字被反卷积还原。

### 6.7 贴图窗口

- 无边框 `NSPanel`，`level = .floating`，可拖动、滚轮缩放、`⌘+滚轮` 调透明度、双击关闭、右键菜单（复制、保存、编辑）。
- 持有 `CaptureDocument` 引用，"编辑"即以同一文档打开辅助窗口。

### 6.8 辅助窗口

```
┌────────────────────────── NSToolbar（工具 / 撤销重做 / 导出）─────────────────────────┐
│                                                        │  打码建议（SwiftUI）         │
│                                                        │  ☑ 手机号  138****0000       │
│            CanvasView（同一 CaptureDocument）           │  ☑ 人脸 #1                   │
│                                                        │  ☐ 人名  张三（语义）         │
│                                                        ├──────────────────────────────┤
│                                                        │  Prompt 预设 ▾  [指令输入] ⟳  │
│                                                        ├──────────────────────────────┤
│                                                        │  OCR 文本（可校对 / 复制）    │
└────────────────────────────────────────────────────────┴──────────────────────────────┘
```

- `NSWindow` + `NSSplitViewController`：左侧 `CanvasView`，右侧 `NSHostingController` 承载 SwiftUI 侧栏。
- 侧栏与画布共享 `CaptureDocument` 与 `RedactionSessionModel`（`@MainActor @Observable`，持有建议列表、运行状态、当前 Prompt）。
- 窗口代理 `windowWillReturnUndoManager` 返回文档自身的 `UndoManager`，快捷截图阶段的撤销历史在辅助窗口中可继续撤销。
- 列表项悬停高亮画布区域，点击定位；勾选状态变化通过 `DocumentEdit` 写入，可撤销。

### 6.9 设置与权限引导（SwiftUI）

- 设置窗口：通用（快捷键、开机启动 `SMAppService.mainApp`）、截图（光标、保存路径与文件名模板、格式）、打码（快速通道各项开关、自定义关键词/正则、Prompt 预设管理、AI 引擎选择与状态）、权限状态。
- 权限引导：屏幕录制（`CGPreflightScreenCaptureAccess` / `CGRequestScreenCaptureAccess`，授权后提示重启 App）、辅助功能（`AXIsProcessTrustedWithOptions`，可跳过）。

## 7. 数据持久化

| 数据 | 存储 |
|------|------|
| 简单偏好（快捷键、开关、路径） | `UserDefaults` |
| Prompt 预设、自定义规则 | `~/Library/Application Support/Blink/*.json`（`Codable`，带 `schemaVersion`） |
| MLX 模型 | `~/Library/Application Support/Blink/Models/` |
| 截图历史 | 不持久化；仅内存保留最近一次文档供"贴图上次截图" |

## 8. 异常与降级总表

| 场景 | 处理 |
|------|------|
| 屏幕录制未授权 | 不进入遮罩，打开权限引导；授权后提示重启 |
| 辅助功能未授权 | 降级为窗口级吸附，设置页提示 |
| 快捷键注册冲突 | 设置页标红，菜单栏入口仍可用 |
| 某块屏截图失败 | 其余屏正常进入遮罩，失败屏不显示遮罩并记录日志；全部失败则提示后回到 Idle |
| 屏幕配置在会话中变化 | 取消会话，回到 Idle |
| OCR 失败 / 无文本 | 规则与语义通道跳过，视觉检测照常；工具栏提示"未识别到文字" |
| AI 不可用 / 护栏拦截 / 超时 | 保留快速通道结果，提示原因，详见 [redaction-pipeline.md](redaction-pipeline.md) |
| 无任何命中 | 工具栏短暂提示"未发现敏感内容"，不修改文档 |
| 保存失败（路径不可写） | 回退到剪贴板并提示 |

## 9. 测试策略

- **纯逻辑单测**：坐标换算、规则校验器（Luhn、身份证校验位、IP 解析）、定位反查与归一化映射、建议合并去重、编辑命令与撤销。
- **端到端用例**：`BlinkRedactionTests/TestResources` 放置真实截图夹具（聊天、终端、表单、网页），用真实 Vision 跑 OCR → 快速通道 → 定位，断言打码区域覆盖期望文本；语义通道用例在 `SystemLanguageModel.default.availability != .available` 时跳过。
- **不做 UI 自动化**：遮罩、工具栏、辅助窗口通过手动运行验证。

## 10. 分阶段实施路线

```mermaid
flowchart LR
    P0["Phase 0 最小骨架"] --> P1["Phase 1 极速截屏与标注"] --> P2["Phase 2 OCR 与一键打码"] --> P3["Phase 3 辅助窗口与自定义 Prompt"] --> P4["Phase 4 MLX 扩展"]
```

| 阶段 | 范围 | 验收标准 |
|------|------|----------|
| **Phase 0 最小骨架** | Tuist 工程与全部目标空壳、模块依赖、`LSUIElement` 菜单栏 App、Carbon 快捷键、权限检测与 SwiftUI 引导页、设置窗口占位、单屏 `captureImage` 写入剪贴板 | `tuist generate` 后一次编译通过；快捷键触发后剪贴板得到当前主屏截图；未授权时出现引导 |
| **Phase 1 极速截屏与标注** | 多屏并行定格、遮罩、选区调整、窗口吸附 + AX 元素吸附、放大镜取色、悬浮工具栏、`CaptureDocument` 与撤销、全部标注工具、手动马赛克/模糊、复制/保存/贴图窗口 | 满足第 1 节性能预算；导出图像与屏幕所见一致；混合 DPI 多屏选区坐标准确 |
| **Phase 2 OCR 与一键打码** | Vision OCR 与 OCR 复制、人脸/二维码检测、结构化规则与自定义关键词/正则、Foundation Models 语义引擎（默认预设）、定位反查、合并、可用性与护栏降级、渐进式结果上屏 | 夹具端到端用例通过；AI 不可用设备上一键打码仍输出快速通道结果；语义结果无坐标漂移 |
| **Phase 3 辅助窗口与自定义 Prompt** | 辅助窗口壳、同文档移交、建议清单勾选、Prompt 预设管理与临时指令重跑（复用 OCR 缓存、保留手动勾选）、OCR 文本校对复制、设置页完善 | 快捷流 → 辅助窗口无状态丢失且撤销连续；重跑只触发语义通道 |
| **Phase 4 MLX 扩展** | `BlinkRedactionMLX`：模型下载与校验、MLX 文本语义引擎、引擎选择与自动回退；预留 VLM 视觉打码接口 | 未开启 Apple Intelligence 的设备可通过 MLX 获得语义打码；引擎切换无需改动其他模块 |
