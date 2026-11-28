# OCR 与本地 AI 打码管线

本文定义 `BlinkRedaction` 模块：Vision OCR、快速通道（视觉检测 + 结构化规则 + 自定义关键词）、语义通道（Foundation Models 自定义 Prompt，预留 MLX）、坐标反查、合并与降级。模块边界与总体架构见 [architecture.md](architecture.md)。

## 1. 设计原则

1. **快速通道保底**：视觉检测与规则匹配不依赖 Apple Intelligence，毫秒级完成并立即上屏；语义通道只做增量补充。
2. **模型不碰坐标**：语义引擎只接收带行号的纯文本，输出 `lineIndex + exactText + category + reason`；所有像素区域由 Vision 词级包围盒反查得到，无法定位的结果直接丢弃。
3. **最小化暴露**：已被规则命中的高敏凭证在送入模型前替换为占位符，既降低护栏触发概率，也减少送入模型的敏感原文。
4. **引擎可插拔**：检测器与语义引擎面向协议注册，运行时按可用性选择，失败逐级回退。
5. **结果可解释、可撤回**：每条建议带来源、类别与理由，以非破坏方式写入打码层，用户可逐项取消。

## 2. 总体流水线

```mermaid
flowchart TD
    In["RedactionRequest（定格图 + 选区 + 配置 + Prompt）"] --> Crop["裁切到选区"]
    Crop --> Vis["视觉检测：人脸 / 二维码条码"]
    Crop --> OCR["Vision OCR（行 + 词级包围盒）"]
    OCR -->|无文本 / 失败| SkipText["跳过文本通道"]
    OCR --> Lines["阅读顺序排序，生成带行号文本"]
    Lines --> Rules["规则引擎：内置结构化规则 + 自定义关键词/正则"]
    Rules --> Mask["高敏命中替换为占位符"]
    Mask --> Avail{"语义引擎可用？"}
    Avail -->|否| Fallback["仅快速通道，提示原因"]
    Avail -->|是| Sem["语义引擎：Prompt + 分块推理（@Generable）"]
    Sem -->|guardrailViolation| Bisect["二分拆块重试，仍失败则跳过该块"]
    Sem -->|exceededContextWindowSize| Rechunk["缩小分块重试"]
    Sem -->|其他错误 / 超时 / 取消| Fallback
    Sem --> Locate["定位反查：lineIndex + exactText → 词级包围盒"]
    Bisect --> Locate
    Rechunk --> Sem
    Locate -->|无法定位| Drop["丢弃并计入未定位数"]
    Vis --> Merge["合并去重 + 外扩留白"]
    Rules --> Merge
    Locate --> Merge
    Fallback --> Merge
    SkipText --> Merge
    Merge --> Out["RedactionEvent 流 → CaptureDocument 打码层"]
    Out -->|总命中为 0| None["提示未发现敏感内容"]
```

结果以事件流渐进输出：

```swift
public enum RedactionEvent: Sendable {
    case ocrCompleted(OCRResult)                       // 供 OCR 复制与辅助窗口文本校对
    case suggestions([RedactionSuggestion], stage: Stage)  // .fast 先到，.semantic 后到（可多次）
    case degraded(DegradeReason)                       // AI 不可用、护栏跳过块、超时等
    case finished(RedactionSummary)                    // 命中数、未定位数、耗时
}
```

## 3. OCR 层

### 3.1 识别

```swift
var request = RecognizeTextRequest()
request.recognitionLevel = .accurate
request.recognitionLanguages = settings.ocrLanguages   // 默认 zh-Hans、zh-Hant、en-US
request.usesLanguageCorrection = false                 // 避免把 Token、编号"纠正"成单词
let observations = try await request.perform(on: croppedImage)
```

- 仅对选区裁切图识别；高 DPI 下若选区像素过大（> 8K 长边）先按比例缩小再识别，坐标按比例还原。
- OCR 复制场景使用 `usesLanguageCorrection = true` 的独立请求以获得更自然的文本；打码场景固定关闭。

### 3.2 结果模型

```swift
public struct OCRResult: Sendable {
    public let imageSize: CGSize
    public let lines: [OCRLine]                // 已按阅读顺序排序，index 连续
}

public struct OCRLine: Sendable {
    public let index: Int
    public let text: String
    public let bounds: PixelRect
    let recognized: RecognizedText             // 保留以按字符范围求包围盒（不跨隔离域暴露）
    public func pixelRects(for range: Range<String.Index>) -> [PixelRect]
}
```

- 词级坐标：`RecognizedText.boundingBox(for: Range<String.Index>)` 返回四边形观测，取其外接矩形并经 `toImageCoordinates(_:origin: .upperLeft)` 转为 `PixelRect`；对中日韩字符同样按字符范围求框。
- 阅读顺序：按行中心 Y 聚类成视觉行（容差为行高 50%），行内按 X 升序；分栏布局下按列间距检测拆列后逐列排序。

## 4. 快速通道

### 4.1 视觉检测

| 检测项 | 实现 | 默认样式 |
|--------|------|----------|
| 人脸 | `DetectFaceRectanglesRequest` | 高斯模糊，外扩 15% |
| 二维码 / 条码 | `DetectBarcodesRequest` | 纯色块 |

### 4.2 结构化规则

| 规则 | 匹配 | 校验（降低误报） | 敏感级别 |
|------|------|------------------|----------|
| 手机号 | 中国大陆 11 位、带区号的国际格式 | 号段前缀 | 中 |
| 邮箱 | RFC 5322 简化模式 | 顶级域合法 | 中 |
| 身份证号 | 18 位 | GB 11643 校验位、出生日期合法 | 高 |
| 银行卡号 | 13–19 位数字（允许空格/短横分组） | Luhn | 高 |
| IP 地址 | IPv4 / IPv6 | 用 `IPv4Address` / `IPv6Address` 解析，排除版本号形态 | 低 |
| API Key / Token | 已知前缀（`sk-`、`ghp_`、`AKIA`、`xox[bp]-`、JWT 三段式等）+ 通用高熵串 | 长度 ≥ 20 且 Shannon 熵阈值 | 高 |
| 自定义关键词 | 用户列表，大小写/全半角不敏感 | — | 用户指定 |
| 自定义正则 | 用户正则（`Regex` 编译失败在设置页即时报错） | — | 用户指定 |

- 每项规则可在设置页独立开关；规则以 `RuleDescriptor`（id、模式、校验器、类别、级别、默认样式）数据化定义。
- 规则匹配在 OCR 行文本上执行，命中范围直接调用 `OCRLine.pixelRects(for:)` 得到区域，无需反查。
- 跨行断开的长 Token：对相邻行尾/行首拼接后再匹配一次，命中则分别回落到两行的对应范围。

## 5. 语义通道

### 5.1 引擎协议

```swift
public protocol SemanticRedactionEngine: Sendable {
    var id: EngineID { get }
    func availability() async -> EngineAvailability          // .available / .unavailable(reason)
    func prewarm() async
    func analyze(_ input: SemanticInput) -> AsyncThrowingStream<[SemanticFinding], Error>
}

public struct SemanticInput: Sendable {
    public let lines: [NumberedLine]           // 已占位替换的行文本
    public let prompt: ResolvedPrompt          // 系统指令 + 预设 + 临时指令
}

public struct SemanticFinding: Sendable, Hashable {
    public let lineIndex: Int
    public let exactText: String
    public let category: SensitiveCategory
    public let reason: String
}
```

实现：

| 引擎 | 模块 | 阶段 |
|------|------|------|
| `FoundationModelsEngine` | `BlinkRedaction` | Phase 2 |
| `MLXTextEngine` | `BlinkRedactionMLX` | Phase 4 |
| `VisualRedactionEngine`（VLM，直接输出区域） | `BlinkRedactionMLX` | 预留协议，输出区域需经裁剪、最小面积与 OCR 交叉校验后才可采纳 |

引擎选择顺序由设置决定，默认：Foundation Models → MLX（若已安装模型）→ 仅快速通道。

### 5.2 Foundation Models 结构化输出

```swift
@Generable
enum SensitiveCategory: String, CaseIterable {
    case personName, address, phone, email, idNumber, financial,
         credential, internalHost, organization, custom
}

@Generable
struct SemanticFindingDTO {
    @Guide(description: "输入中方括号内的行号")
    var lineIndex: Int
    @Guide(description: "该行中需要打码的原文片段，必须逐字复制，不得改写或补全")
    var exactText: String
    var category: SensitiveCategory
    @Guide(description: "不超过 20 字的判断理由")
    var reason: String
}

@Generable
struct RedactionAnalysis {
    @Guide(description: "需要打码的片段，没有则为空数组", .maximumCount(48))
    var findings: [SemanticFindingDTO]
}
```

调用约定：

```swift
let model = SystemLanguageModel(useCase: .general)   // 评估 .contentTagging 适配器的召回后择优
let session = LanguageModelSession(model: model, instructions: resolvedPrompt.instructions)
let stream = session.streamResponse(
    to: chunkPrompt,                                  // "[12] 张三：明天把合同发我\n[13] ..."
    generating: RedactionAnalysis.self,
    options: GenerationOptions(sampling: .greedy)
)
```

- 每个分块使用独立的无状态 `LanguageModelSession`，块之间串行执行（同一 session 禁止并发请求，端侧并行收益有限）。
- 流式快照中每出现一条完整 finding 即进入定位与合并，实现边推理边上屏。
- 工具栏出现时调用 `session.prewarm()` 预热；用户取消或文档关闭时取消任务。
- `Guardrails.permissiveContentTransformations` 仅适用于纯文本生成，不适用于 `@Generable` 引导式生成，因此不依赖它规避护栏。

### 5.3 Prompt 组装

```
Instructions（固定）
  ├─ 角色：截图隐私审查助手，只依据给定文本判断
  ├─ 输出约束：exactText 必须逐字出现在对应行；占位符 ⟦R1⟧ 等不要输出
  └─ 默认关注类别（来自预设）
Prompt（每块）
  ├─ 预设模板正文（例：开发者 —— 密钥、内部域名、内网 IP、本地路径中的用户名）
  ├─ 临时指令（可选）："额外要求：把所有客户公司名也打码"
  └─ 带行号的文本块
```

- **预设模板**：`PromptPreset { id, name, body, categories, isBuiltIn }`，内置"通用隐私""开发者""聊天记录""财务票据"，用户可复制修改或新建，持久化为 JSON。
- **临时指令**：工具栏右键菜单或辅助窗口输入框输入一句话，仅对当前文档生效；可"保存为预设"。
- 用户输入仅作为 Prompt 中的"额外要求"段落拼接，不覆盖固定 Instructions 中的输出约束。

### 5.4 分块与上下文

- 预算：`contextSize` 减去 Instructions、Schema 与预留输出（按 `maximumCount` 估算）的 token 数后，剩余额度的 70% 作为单块输入上限；token 数用 `SystemLanguageModel.tokenCount(for:)` 计算。
- 按行切块，块间重叠 1 行以防跨行语义丢失；重叠行产生的重复 finding 在合并阶段去重。
- 单行超长（如日志、压缩 JSON）时按字符窗口拆分，行号保持不变。

### 5.5 占位符预处理

```
原始行  [7] export OPENAI_API_KEY=sk-proj-AbC...xyz
规则命中 credential → 区域已确定
送入模型 [7] export OPENAI_API_KEY=⟦R1⟧
```

- 仅对高敏级别命中（凭证、证件、银行卡）做替换；中低级别保留原文，让模型结合上下文判断相邻信息。
- 模型若返回包含占位符的 `exactText`，在定位前剔除占位符部分，剩余为空则丢弃。

## 6. 坐标反查（Locator）

```mermaid
flowchart TD
    F["SemanticFinding(lineIndex, exactText)"] --> L{"lineIndex 有效？"}
    L -->|否| Drop["丢弃"]
    L -->|是| Exact{"行内精确匹配？"}
    Exact -->|命中 1 处或多处| Box["全部命中范围 → pixelRects(for:)"]
    Exact -->|否| Norm{"归一化匹配？（NFKC、全半角、去空白、大小写）"}
    Norm -->|是| Map["通过归一化索引映射表回到原始范围"] --> Box
    Norm -->|否| Near{"相邻 ±1 行匹配？"}
    Near -->|是| Box
    Near -->|否| Drop
    Box --> Out["RedactionSuggestion(source: .semantic)"]
```

- 多处命中全部打码（宁可多打），并在建议清单中合并为一条、显示命中次数。
- 归一化时同时构建"归一化字符 → 原始 `String.Index`"映射表，保证还原范围精确。
- 定位失败计入 `RedactionSummary.unlocatedCount`，辅助窗口显示"N 条模型结果无法定位"，可展开查看原文供用户手动处理。

## 7. 合并与输出

- **去重**：同一 OCR 行内字符范围重叠的建议合并，类别取敏感级别更高者，来源记录为多来源；视觉区域之间按 IoU ≥ 0.5 合并。
- **外扩**：文字区域按行高的 15% 外扩，避免字形边缘残留；人脸外扩 15%；最终裁剪到图像边界。
- **稳定标识**：`SuggestionID` 由 `(来源类别, 行文本哈希, 字符范围)` 或 `(视觉类别, 量化后区域)` 派生；重跑语义通道后，用户已手动取消/勾选的条目按 ID 保留其状态。
- **默认启用策略**：高敏规则命中、人脸、二维码默认启用；语义结果默认启用但在清单中以"AI"标记；低敏规则（IP）默认启用状态可在设置中调整。

## 8. 降级矩阵

| 情况 | 检测方式 | 行为 | 用户提示 |
|------|----------|------|----------|
| 设备不支持 | `availability == .unavailable(.deviceNotEligible)` | 尝试 MLX，否则仅快速通道 | 设置页显示"此设备不支持 Apple Intelligence" |
| 未开启 Apple Intelligence | `.unavailable(.appleIntelligenceNotEnabled)` | 同上 | 提示可在系统设置中开启，附跳转 |
| 模型未就绪 | `.unavailable(.modelNotReady)` | 本次仅快速通道 | "AI 模型准备中，稍后重试" |
| 语言不支持 | `GenerationError.unsupportedLanguageOrLocale` | 仅快速通道 | "当前文本语言暂不支持 AI 打码" |
| 护栏拦截 | `GenerationError.guardrailViolation` | 二分拆块重试至单行粒度，仍拦截的行跳过 | "N 行内容被系统安全策略跳过，请人工检查"，并在画布标出被跳过行 |
| 模型拒答 | `GenerationError.refusal` | 同护栏处理 | 同上 |
| 上下文超限 | `GenerationError.exceededContextWindowSize` | 块大小减半重试，单行仍超限则按字符窗口拆分 | 无 |
| 资源/频率限制 | `.assetsUnavailable` / `.rateLimited` / `.concurrentRequests` | 退避 1 次后放弃语义通道 | "AI 暂时不可用" |
| 超时 | 单块软超时 8 s，总时长 20 s | 取消剩余块，保留已得结果 | "AI 分析超时，已显示部分结果" |
| OCR 无文本 | `lines.isEmpty` | 仅视觉检测 | "未识别到文字" |
| 总命中为 0 | 汇总 | 不修改文档 | "未发现敏感内容" |

```mermaid
stateDiagram-v2
    [*] --> Fast: 一键打码
    Fast --> Semantic: 快速通道结果已上屏且引擎可用
    Fast --> Done: 引擎不可用（降级提示）
    Semantic --> Semantic: 处理下一块
    Semantic --> Bisecting: 护栏 / 拒答
    Bisecting --> Semantic: 拆块后继续
    Semantic --> Done: 全部块完成
    Semantic --> Done: 超时 / 取消 / 不可恢复错误（保留已得结果）
    Done --> Semantic: 修改 Prompt 重跑（复用 OCR 与快速通道缓存）
    Done --> [*]
```

## 9. 缓存与重跑

| 缓存 | 键 | 失效条件 |
|------|----|----------|
| OCR 结果 | 文档 ID + 选区 | 选区变化 |
| 快速通道结果 | OCR 键 + 规则配置版本 | 选区或规则变化 |
| 语义结果 | OCR 键 + `ResolvedPrompt` 哈希 + 引擎 ID | 任一变化 |

- 辅助窗口修改 Prompt 后只重跑语义通道：先移除旧的语义来源建议（保留用户手动状态映射），再按新结果合入。
- 重跑期间旧语义结果保持可见并标记为"待更新"，新结果到达后整体替换，避免画面闪烁。

## 10. MLX 扩展预留（Phase 4）

- `BlinkRedactionMLX` 依赖 MLX Swift 的 LLM 推理库，实现 `SemanticRedactionEngine`：同样的 Prompt 组装与 JSON Schema 约束输出（解析失败重试 1 次，仍失败视为该块无结果），复用同一 Locator 与合并逻辑。
- 模型管理：用户在设置页显式选择并下载量化模型（3–4B 级别，4bit），下载后校验 SHA-256，存放于 `Application Support/Blink/Models/`；未下载时引擎报告 `.unavailable(.modelNotInstalled)`。
- 资源控制：推理前检查可用内存，空闲 5 分钟卸载模型权重。
- VLM 视觉打码：`VisualRedactionEngine` 输入裁切图与 Prompt，输出候选区域；候选区域必须与 OCR 行或视觉检测结果相交才自动启用，否则仅作为未启用建议展示，防止视觉坐标幻觉直接生效。

## 11. 测试要点

- 规则校验器：合法/非法身份证校验位、Luhn 边界、IPv4 与版本号区分、高熵串阈值。
- Locator：精确、多处、归一化（全半角、空白、大小写）、相邻行回退、占位符剔除、定位失败。
- 合并：范围重叠合并、IoU 合并、稳定 ID 与重跑后手动状态保留。
- 端到端：真实截图夹具经真实 Vision OCR 与快速通道，断言期望敏感文本的像素区域被覆盖；语义通道用例仅在 Foundation Models 可用时运行，断言所有输出区域都来自 OCR 反查。
