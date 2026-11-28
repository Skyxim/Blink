# 打码语义层架构设计：纯文本关系图与内容/AI 双层消费

本文档定义 Blink 下一代结构化打码管线的核心架构：底层以**纯文本空间关系图（`ScreenTextGraph`）**只记录文本节点、视觉节点与上下左右四向紧密度边（**不做任何内容分析**），上层通过**最紧边优先深度递归**同时赋能两路消费：

1. **内容分析与规则通道**：在纯图之上叠加正则、NER、字段词表、地理分级与公共实体守卫，借助图的邻接与跨行续接关系完成三档证据仲裁；
2. **AI 推理通道**：直接利用纯图还原带空间关系的自然文本格式（`AIProjection`）喂给 AI，并在 AI 返回后继续依托图关系完成邻域容错回查、关系联动、同屏实体传播与多行像素反投影。

适用范围：`Modules/BlinkRedaction`、`Modules/BlinkRedactionMLX`、`Modules/BlinkUI` 的版面感知、快速通道、语义决策与结果收敛链路。

---

## 0. 核心决策速览

| 编号 | 架构决策 | 解决的核心问题 |
|---|---|---|
| D1 | **纯关系图与内容分析彻底解耦**：底层 `ScreenTextGraph` 只记录文本/视觉节点与四向带权空间关系，**零词表、零正则、零 NER、零敏感度判断** | 底层结构纯粹稳定、一次构建永久缓存；改规则、改预设或换引擎无需重建图，也不因业务误判污染基础结构 |
| D2 | **最紧边优先深度递归**：边权纯由间距、对齐、字高/字色、分隔符与视觉屏障算出；查询时按最紧边递归完成近邻查配、跨行续接缝合与同列延伸 | 用一套通用图遍历取代脆弱的硬归类规则，统一适配单行双 KV、4 框双列、上下堆叠表单、跨行地址与折行表格格 |
| D3 | **内容分析层三档证据仲裁（Tier A / B / C）**：在纯图之上独立执行正则、NER、锚定词表、地理三级与公共/开发实体守卫；AI 对 Tier B 既有新增权也有纠偏降级权 | 系统性根治国家/州、知名品牌、Commit SHA/UUID、巧合 Luhn 订单号、空值占位等同类误打 |
| D4 | **利用纯图还原自然关系文本（`AIProjection`）**：剪断弱边自然分区，沿最紧边把相邻关系与跨行续接还原成清晰 Markdown + `[#n]` 交给 AI | 消除自造 DSL 与词级上百编号；不向 AI 灌输错误业务猜测，让大小模型直接基于清晰关系做内容判断 |
| D5 | **英文分组 JSON 输出 + 端点能力协商**：输出 `{"person_name":[1,5],"spans":[...],"keep":[...]}`；按端点逐级协商 `json_schema` / `json_object` / 宽松模式并动态算 `max_tokens` | 摆脱 11 个单字母密码表与 `max_tokens=128` 思考截断，守住输出吞吐与成功率 |
| D6 | **关系感知收敛链路**：五层容错回查（含同邻域漂移修复）→ 同屏实体传播 → `sourceMap` 多行像素反投影 → 终局守卫（`LabelGuard` / 地理 / 公共实体） | 提升重复实体召回率，保证跨行遮罩完整精准，强制满足「标签零误伤、宏观地名零误打」 |
| D7 | **锚定标签词表 + 地理三级分类 + 公共/开发实体守卫**：告别子串 `contains` 与无差别 `NLTag.placeName` 强打 | `IP地址`、`邮件主题`、`手机型号`、`United States`、`Apple`、Git SHA 不再误触 |
| D8 | **简洁直白的 API 外发提示**：对 OpenAI 兼容与云端决策 API 均明示「会将内容发送至所配置的 API，请自行甄别安全性」，不堆砌传输字段细节 | 明确隐私边界且不干扰用户理解 |

---

## 1. 现状系统性问题诊断

### 1.1 现存失效链路全景

```mermaid
flowchart TD
    OCR["OCRLine 原始碎片 跨行折断/粘连/跨栏混序"] --> LA["ScreenLayoutAnalyzer 硬归类: 表格优先于 KV"]
    LA --> SG["ScreenSceneGraph 标签与值同构"]
    SG --> SER["StructuredPromptSerializer 自造 DSL + 11 字母码"]
    SER --> ENG["引擎 max_tokens=128, 无 response_format"]
    ENG --> PAR["CompactDecisionParser 仅认 ID 正则, 无兜底"]
    OCR --> NER["NLTagger 无差别强打: 地名/机构/人名"]
    OCR --> REG["RuleRedactionEngine 无语境高熵/Luhn 强打"]
    SG --> FM["StructuredFastMatcher 子串 contains 强打"]
    LA -. "硬归类翻车" .-> X1["4 框 KV / 堆叠表单标题变数据列被打码"]
    OCR -. "未缝合跨行" .-> X2["跨行地址/气泡被切断, 漏打或半截打码"]
    SER -. "协议不可读" .-> X3["AI 看不懂或思考耗尽预算返回空"]
    NER -. "无语境二元强打" .-> X4["国家/州、知名品牌、SHA、订单号、空值误打"]
```

### 1.2 痛点一：OCR 结构残缺与硬归类翻车

- **单行多 KV 粘连**：`parseInlineKeyValue`（[ScreenLayoutAnalyzer.swift](file:///Users/frost/codes/swift/Blink/Modules/BlinkRedaction/Sources/ScreenLayoutAnalyzer.swift#L989-L1027)）只按首个冒号切分，`姓名: 张三  手机号: 138...` 会把 `手机号:` 吞入第一个值节点中一起打码。
- **同行双内联框误配**：`["姓名: 张三", "手机号: 138..."]` 落入跨框 KV（[L951-L980](file:///Users/frost/codes/swift/Blink/Modules/BlinkRedaction/Sources/ScreenLayoutAnalyzer.swift#L951-L980)），左框整串被当键名导致 `张三` 漏打、`手机号:` 反被打码。
- **4 框双列 KV 与上下堆叠表单被表格吞并**：`tryDetectTable` 排在 KV 前且只排除 2 段行（[L565-L591](file:///Users/frost/codes/swift/Blink/Modules/BlinkRedaction/Sources/ScreenLayoutAnalyzer.swift#L565-L591)），导致首行标签成表头、其余各行标签沦为数据单元格被整列打码。
- **跨行折断破坏语义**：表单长地址折成两行、聊天气泡折成多行、表格单元格折行时，现有管线以单条 `OCRLine` 为原子单位，上行缺门牌、下行丢标签，规则与 AI 都只能看到残缺片段。

### 1.3 痛点二：快速通道「无语境的二元强打码」（远不止地区）

| 误打类型 | 现状根因 | 典型翻车样例 |
|---|---|---|
| 宏观地名 | `NaturalLanguageNERDetector` 把所有 `NLTag.placeName` 映射为 `.address` 并 `isEnabled = true`（[L79-L112](file:///Users/frost/codes/swift/Blink/Modules/BlinkRedaction/Sources/NaturalLanguageNERDetector.swift#L79-L112)） | `United States`、`California`、`中国`、`广东省`、`上海` |
| 公共品牌与软件 | `NLTagger(.organizationName)` 无公共实体豁免，直接 `isEnabled = true` | `Apple`、`GitHub`、`微信`、`支付宝`、`招商银行`、`OpenAI` |
| 开发高熵符号 | `credential.high-entropy` 对任意 ≥20 字符高熵串强打（[RuleRedactionEngine.swift L320-L361](file:///Users/frost/codes/swift/Blink/Modules/BlinkRedaction/Sources/RuleRedactionEngine.swift#L320-L361)） | 40 位 Git Commit SHA、UUID、TraceID、前端 bundle hash |
| 巧合 Luhn 数字 | `financial.bank-card` 无语境校验，仅过 Luhn 即强打（[L448-L463](file:///Users/frost/codes/swift/Blink/Modules/BlinkRedaction/Sources/RuleRedactionEngine.swift#L448-L463)） | 13–19 位快递单号、订单号、交易流水号 |
| 空值占位与子串词表 | `StructuredFastMatcher` 用 `normalized.contains` 且无空值过滤（[L171-L187](file:///Users/frost/codes/swift/Blink/Modules/BlinkRedaction/Sources/StructuredFastMatcher.swift#L171-L187)） | `IP地址: 10.0.0.1`（被判地址）、`邮件主题: 周报`、`手机型号: iPhone 16`、`姓名: 未填写`、`薪资: 面议` |
| 特殊 IP | `ip.v4` 未区分回环/通配/子网掩码/公共 DNS | `127.0.0.1`、`0.0.0.0`、`255.255.255.0`、`8.8.8.8` |

### 1.4 痛点三：AI 协议不可用与通道割裂

- **自造 DSL + 字母密码表**：要求模型理解 `{N3:项目}(H1)`、`[L F1]` 并记忆 11 个单字母代码（[StructuredPromptSerializer.swift L9-L162](file:///Users/frost/codes/swift/Blink/Modules/BlinkRedaction/Sources/StructuredPromptSerializer.swift#L9-L162)），且段落按词切出上百个 `N*` 编号。
- **推理预算与约束缺失**：OpenAI 兼容路径硬编码 `includeResponseFormat: false`、`maxTokensOverride: 128`（[OpenAICompatibleEngine.swift L276-L286](file:///Users/frost/codes/swift/Blink/Modules/BlinkRedaction/Sources/OpenAICompatibleEngine.swift#L276-L286)），思考模型耗尽预算后 `content` 为空；`CompactDecisionParser` 仅认正则 ID，任何轻微格式漂移全部静默丢弃。
- **快慢通道割裂**：快速通道误打后，AI 即使看懂整页语境也无权降级；同一实体在页面重复出现时缺乏同屏一致性补全。

---

## 2. 业内调研与架构原则

- **截图工具现状**：CleanShot X / Shottr / Black Out 偏向手动打码；macshot / BlurData / TopSecret / ScreenLex 以扁平实体规则或基础 NER 为主，均未在结构层面隔离「字段标签」与「字段值」，这是 Blink 的核心差异化空间。
- **PII 语境增强与地理口径**：
  - Microsoft Presidio 采用「识别器基础分 + 上下文词增分 + 放行/拒绝表」替代无语境强打；
  - HIPAA Safe Harbor（45 CFR §164.514(b)(2)）明确国家与州本身无需移除；结合截图分享习惯，单独出现的国家/州/省/城市默认不打码，含街道门牌的完整住址整段打码。
- **UI 到 LLM 表示**：Set-of-Mark 用简洁数字编号解耦理解与定位；FUNSD 将表单区分为 `question`（标签）/`answer`（值）/`header`/`other`；Table Meets LLM 表明 Markdown 最省 Token，但小模型面对多列竖线容易数错列位，逐行带表头键值记录对小模型更稳。
- **结构化输出与预算**：OpenAI `json_schema` strict 与 Gemini `responseSchema` 为强约束，DeepSeek `json_object` 仅保语法，Ollama 小模型深嵌套易失效，Apple Foundation Models 有 4096 Token 硬上限（Schema 计入预算）。因此协议必须足够扁平紧凑、支持逐级协商与五层容错回查。

---

## 3. 底层核心结构：纯文本空间关系图（`ScreenTextGraph`）

### 3.1 设计哲学：只记录文本与空间关系，零内容分析

`ScreenTextGraph` 是完全领域无关的底层数据结构，**不引入任何敏感词表、正则、NER 或业务规则**，只忠实记录一件事：「屏幕上各个文本块与视觉块在空间排版上谁和谁关系最紧密」。

好处：

1. **职责纯净、可独立验证**：图构建只看 OCR 坐标、标点分隔符与可选像素视觉样式，不依赖任何语言词典或模型，修改任何打码策略都无需重建图；
2. **缓存粒度最优**：同一张截图只需建图一次，切换预设、改自定义 Prompt、开关某项规则或重跑 AI 时全部直接复用；
3. **无偏见透传给上层**：规则层和 AI 层都能拿到未受业务误判污染的真实空间关系，各自按需遍历。

```mermaid
flowchart LR
    OCR["OCR 原始行与词框"] --> SEG["轻物理切段: 宽空白 + 显式冒号/等号分隔"]
    IMG["CGImage 轻量排版采样: 字色对比 / 分隔线 / 底色块"] --> GB
    VIS["VisualDetection: 人脸 / 头像 / 二维码"] --> GB
    SEG --> GB["ScreenTextGraph 纯文本空间关系图 (零内容分析)"]
    GB --> WALK["通用图遍历器: 最紧边优先递归 / 弱边分区 / 续行拼接"]
    WALK --> CONTENT["上层 A · 内容分析与规则层: 正则 / NER / 词表 / 地理 / 公共实体 / 三档仲裁"]
    WALK --> AIPROJ["上层 B · AI 还原投影: 纯图关系还原自然文本 + [#n]"]
    CONTENT -. "高敏遮罩与预选标记" .-> AIPROJ
    AIPROJ --> AI["MLX / FM / OpenAI 兼容 / Decisions API"]
    CONTENT --> CONV["收敛层: 容错回查 / 图邻域漂移修复 / 同屏传播 / sourceMap 反投影 / 终局守卫"]
    AI --> CONV
```

### 3.2 类型定义（纯关系层接口草案）

```swift
/// 纯文本空间关系图：只记录物理节点与四向紧密度边，不做任何内容分析。
public struct ScreenTextGraph: Sendable {
    public let imageSize: CGSize
    public let cropRect: PixelRect
    public let nodes: [GraphNodeID: TextGraphNode]
    /// 每个节点的四向邻接边（按空间紧密度 weight 降序排列）。
    public let outgoingEdges: [GraphNodeID: [SpatialEdge]]
    /// 按弱边剪枝得到的独立空间分区（已按阅读顺序排列，如顶栏、侧栏、主卡片）。
    public let clusters: [GraphCluster]
}

public struct GraphNodeID: Hashable, Sendable { public let value: Int }

public enum EdgeDirection: String, Sendable, Hashable {
    case inlineRight  // 同 OCR 行由显式分隔符（: / ：）切出的紧邻右侧
    case right
    case left
    case down
    case up
}

/// 纯空间/排版紧密度边（不包含业务敏感度标签）。
public struct SpatialEdge: Sendable, Hashable {
    public let from: GraphNodeID
    public let to: GraphNodeID
    public let direction: EdgeDirection
    /// 空间与排版紧密度权重 [0, 1]，越大表示关系越紧密。
    public let weight: Float
    /// 纯物理/视觉关系特征，供上层按需过滤或终止递归。
    public let features: SpatialEdgeFeatures
}

public struct SpatialEdgeFeatures: Sendable, Hashable {
    public let gapRatio: Float              // 间距 / 参考字高
    public let alignmentScore: Float        // 基线或左缘/居中对齐度 [0, 1]
    public let sameTypography: Bool         // 字高与字色是否一致（强续行/同列信号）
    public let mutedToPrimaryContrast: Bool // 前轻后重字色对比（无冒号标签→值排版信号）
    public let crossesBarrier: Bool         // 是否跨越分隔线、大空白栏沟或不同底色容器
    public let endsWithDelimiter: Bool      // 源节点是否以 : / ： 结尾
}

public struct TextGraphNode: Sendable {
    public let id: GraphNodeID
    public let kind: TextGraphNodeKind      // .text(lineIndex, range, text) / .visual(VisualKind)
    public let bounds: PixelRect
    public let lineHeight: CGFloat
    public let typography: NodeTypography   // 纯视觉排版属性：字色对比度、局部底色分组 ID
}

/// 沿紧密度边拼接出的连续逻辑文本视图（由图遍历按需生成，保留 O(1) 多行像素反投影）。
public struct StitchedTextSpan: Sendable {
    public let nodeIDs: [GraphNodeID]
    public let logicalText: String
    public let sourceMap: [(logicalRange: Range<String.Index>, nodeID: GraphNodeID)]
}
```

### 3.3 轻物理切段与轻量排版采样

1. **纯物理切段（`SegmentSplitter`）**
   - **宽空白切段**：同一 `OCRLine` 内，相邻字符框水平间距 ≥ `1.6 × 中位字宽` 时切分为独立 `TextGraphNode`。
   - **显式标点切段**：仅按纯标点规则切开段内的 `:` / `：`（排除时间 `14:32`、比例 `1:2`、URL `https://`、IPv6、`C:\`、`a::b`），切出的前后两段用 `inlineRight` 边相连（基础权 `0.95`）。此步骤**不查任何业务词表**。
2. **轻量排版采样（纯 CPU 像素采样，全图目标 ≤ 2 ms）**
   - **字色对比度**：采样每个文本节点的前景/局部背景对比度，记录 `typography.contrast`（上层既可用它判断「浅灰前段 → 深色后段」的排版主次，也能用于判断续行风格一致）。
   - **底色分组与分隔线**：检测局部背景色差异与高对比横/竖分隔线；跨底色容器或跨分隔线的边标记 `crossesBarrier = true` 并施加权重惩罚（×0.25），天然隔离侧栏、气泡、表头底色条与卡片。

### 3.4 纯空间四向边权公式

对每个节点 `u`，在四个方向各找无遮挡最近邻 `v`（整体 O(N log N)），边权仅依赖几何与排版信号：

- **距离项**：左右边看水平间距与字宽比（Y 中心重叠 ≥ 0.45），上下边看垂直间距与行高比（X 重叠 ≥ 0.30 或左缘差 ≤ `0.8 × 行高`）。
- **对齐与风格项**：
  - `inlineRight`（显式冒号切出）：高基础紧密度（`0.95`）；
  - `down` 方向小行距（`dy ≤ 0.55 × 行高`）+ 左对齐 + `sameTypography`：强续行紧密度（`0.85–0.92`）；
  - `right` 或 `down` 方向出现 `endsWithDelimiter` 或 `mutedToPrimaryContrast`（前浅后深）：排版主从加分（`+0.18`）；
  - 跨越分隔线、大栏沟或不同底色容器（`crossesBarrier`）：乘以 `0.25`。

### 3.5 最紧边优先深度递归（`GraphWalkEngine`）

底层图只提供通用、可插拔停止谓词（`shouldStop`）的最紧边优先深度递归能力，由上层消费方决定遍历目的：

```mermaid
flowchart TD
    S["给定起点或全图按 weight 降序的边队列"] --> POP["取当前最紧边 e = u 到 v"]
    POP --> STOP{"e.weight < θ 或 crossesBarrier 或触发上层 stop 条件?"}
    STOP -- 是 --> END["终止该分支递归"]
    STOP -- 否 --> VIS{"v 已被更紧的边占用?"}
    VIS -- 是 --> END
    VIS -- 否 --> REC["记录关系/归属并从 v 沿最紧可行边继续递归"]
```

同一套递归引擎自然支撑四种通用遍历：

1. **最紧主从配对（单行双 KV / 4 框双列 / 上下堆叠表单）**：从任意节点看四向出边，横向紧密（如 `[姓名]→[张三]` `w=0.88`）就走 `right`，纵向紧密（如 `First Name → John` `w=0.88`）就走 `down`；若两方向权重差值 `< 0.12` 且均 `< 0.72` 则不强行配对，留给上层或 AI 判断。
2. **跨行续接链（`stitchContinuation`）**：从节点沿最紧 `down` 边（`sameTypography` + 左对齐 + 小行距）递归串联成 `StitchedTextSpan`，供上层直接在完整 `logicalText` 上做分析，并借 `sourceMap` 反投影回原图多行像素框。
3. **同列延伸（`walkColumn`）**：从某节点向下沿同 X 轨道、稳定行距的 `down` 边递归收集整列节点，遇到分隔线、弱边或上层自定义停止条件即止。
4. **反向最紧回溯（`walkReverse`）**：从任意目标节点沿入边（`inlineRight` 反向、`left`、`up`）按最紧边走 1–2 跳，立刻拿到其紧邻前置/上方节点，供上层读取语境。

---

## 4. 上层 A：内容分析与规则投影（`ContentAnalysisLayer`）

所有与「内容含义、敏感类别、词表、正则、NER、地理分级」相关的逻辑全部收敛在本层，作为 `ScreenTextGraph` 的**外挂标注表（`NodeAnnotations`）**运行，不污染底层图：

- **节点内容标注**：对图上节点与 `stitchContinuation` 产出的完整 `logicalText` 执行锚定标签词表、正则、NER、地理分级与公共/开发实体检测，结果记入独立的 `NodeAnnotations[GraphNodeID]`；
- **借助图关系做语境裁决**：
  - 节点被标为受保护标签（冒号结尾 + 命中词表 / 浅灰标签色 + 右/下有非标签值）→ 写入 `protectedNodeIDs`，同时作为图遍历的「标签屏障」阻止相邻递归越界；
  - 任意正则/NER 命中（如 16 位 Luhn 数字、无前缀高熵串、人名、地名）调用图的 `walkReverse(1...2)` 获取左/上最紧邻节点文本，查其标签策略（如发现 `订单号` 则抑制银行卡误报；发现 `国家` 则放行；发现 `收货地址` 则整体升级为细粒度住址）；
  - 规则检测住址与长 Token 时，自动对图上 `stitchContinuation` 缝合后的完整文本运行，命中后通过 `sourceMap` 直接还原多行像素框。

### 4.1 三档敏感度分层（解决「地区只是问题之一」）

快速通道不再对所有命中一律输出 `isEnabled = true`，而是基于节点与缝合链上的多源证据划分为三档：

| 分档 | 覆盖范围 | 快速通道默认动作 | AI 通道权限 |
|---|---|---|---|
| **Tier A · 确定高敏** | 已知前缀密钥/JWT（`sk-`/`ghp_`/`AKIA`/`Bearer`）、强校验身份证号、标准邮箱、合法手机号、带 BIN 或银行卡语境的 Luhn 卡号、人脸/二维码（按开关） | 毫秒级直出 `isEnabled = true`；进入 AI 前脱敏为 `⟦已遮罩·类别⟧` | 不重复判断，仅在用户指令显式要求保留时响应 `keep` |
| **Tier B · 语境依赖** | 人名、详细住址、非公共组织/公司/群名、金额薪资、账号/用户名、无前缀高熵串、无 BIN 纯 Luhn 数字、内网主机名、普通 IP | 根据反向查到的治理标签、上下文词与地理/形态规则算分：**高分（≥0.70）预选 `[#n*]`，中分（0.40–0.69）仅作建议项，低分（<0.40）不盲打** | **可新增打码、改类别，也可基于整页语境通过 `keep` 降级/否决快速通道的 Tier B 误报** |
| **Tier C · 公共与结构豁免** | 受保护标签与表头、国家/州/省/城市（独立出现）、常见公共品牌与软件名、Git Commit SHA / UUID / 版本号 / 回环与公共 DNS IP、空值占位词（`无`/`未填写`/`N/A`/`-`/`面议`）、UI 控件 | 默认放行（不打码） | 仅在用户自定义指令显式点名要求时开放 |

### 4.2 地理三级分类（`GeoGranularityClassifier`）

在**跨行缝合后的 `logicalText`** 上执行地理分级，防止跨行地址被拆碎误判：

```mermaid
flowchart TD
    G["地名候选: NLTag.placeName 或 NSDataDetector address"] --> F{"命中细粒度住址语法或 NSDataDetector 含 street?"}
    F -- 是 --> FINE["fineAddress: 按完整住址区间或所属链整体打码"]
    F -- 否 --> M{"命中 GeoGazetteer: 国家 / 州省 / 城市 / 大洲?"}
    M -- 是 --> L{"反向查治理标签是否属于敏感住址字段?"}
    L -- 是 --> FINE
    L -- 否 --> MACRO["macroRegion (Tier C): 默认不打码, 仅保留 hints"]
    M -- 否 --> POI["poi (Tier B): 默认低分建议项, 交 AI 或用户确认"]
```

- **细粒度住址语法**：中文含 `(路|街|道|巷|弄|胡同|大道)+数字+(号|弄)` 或 `(小区|花园|大厦|广场|公寓|村)+(栋|幢|座|号楼|单元|层|室|房)` 或 6 位邮编伴随地名；英文含门牌号 + 街道后缀（`St/Ave/Rd/Blvd/Ln/Dr/Pkwy/Suite/Apt/Unit`）或州缩写 + 5 位 ZIP；或 `NSDataDetector(.address)` 的 `addressComponents` 包含 `.street`。
- **地名库 `GeoGazetteer`（静态资源约 60 KB）**：覆盖 ISO 3166 中英文国家/地区、美/加/中/日/澳一级行政区（含简称与全称，如 `广东` / `广东省` / `CA` / `California`）及主要城市。
- **完整住址连带规则**：当 `California`、`深圳市` 出现在一条完整细粒度住址内（如 `广东省深圳市南山区科苑路 15 号`）时，作为住址整体一起遮罩；单独出现在正文或「国家/州/城市」字段中时默认放行。

### 4.3 公共实体与开发符号守卫（`PublicEntityGuard`）

补齐除地名外的同类误报治理：

- **公共品牌/产品/系统机构词典（静态资源约 30 KB）**：常见科技公司、开源平台、操作系统、主流 App、大型公共银行与物流品牌名（如 `Apple`、`Google`、`GitHub`、`Microsoft`、`OpenAI`、`Anthropic`、`微信`、`飞书`、`支付宝`、`顺丰`、`招商银行` 等）。单独作为 `NLTagger(.organizationName)` 命中时默认归入 Tier C 放行；仅当位于「收款方/开户行/公司名称」且开启对应策略，或用户显式要求打码品牌时启用。
- **开发符号与占位词过滤**：
  - 40 位纯小写/大写十六进制且位于 `commit` / `git` / `sha` / `rev` 语境或无密钥前缀 → 降为开发摘要（Tier C），不再按 `credential.high-entropy` 强打；
  - 标准 UUID（`8-4-4-4-12`）与前端静态资源文件名 hash（如 `index.a1b2c3d4.js`）默认降为 Tier C，除非治理标签为密钥/令牌类；
  - 无 BIN 前缀校验的 13–19 位纯数字 Luhn 命中：反向查标签若为 `订单号` / `运单号` / `流水号` / `交易号` / `Order ID` 则直接抑制；若无任何金融语境，降为 Tier B 建议项，避免把快递单号当银行卡打黑；
  - 回环/通配/子网掩码/公共 DNS（`127.0.0.1`、`0.0.0.0`、`255.255.255.*`、`8.8.8.8`、`1.1.1.1`）默认归入 Tier C；
  - 空值占位词（`无`、`暂无`、`未填写`、`未设置`、`面议`、`保密`、`N/A`、`None`、`null`、`-`、`--`）永不触发字段直驱。

### 4.4 锚定字段标签词表（`FieldLabelLexicon`）

取代子串 `contains`，按优先级三步匹配归一化标签：

1. **排除表（精确匹配）**：`IP地址`、`MAC地址`、`服务器地址`（改道 `internalHost` 正则，不当住址）、`邮件主题`/`邮件标题`/`Email Subject`、`手机型号`/`Phone Model`、`用户名`（转 Tier B 交 AI）、`Token 数`/`Tokens used`、`账号状态`、`订单号`/`运单号`（抑制 Luhn 卡号误报）。
2. **非敏感表（精确匹配）**：`国家`/`国家/地区`/`省份`/`州`/`城市`/`国籍`/`时区`/`语言`/`性别`/`部门`/`职位`/`状态`/`创建时间` 及其英文对应词。
3. **敏感表（严格锚定）**：仅允许完全相等、「允许前缀 + 关键词」（如 `收货`+`地址`、`紧急`+`联系人`）或「关键词 + 允许后缀」（如 `手机`+`号码`、`身份证`+`号`）。

---

## 5. 上层 B：AI 投影——利用纯图还原关系文本（`AIProjection`）

### 5.1 为什么用纯图还原文本最适合 AI

直接把原始 `OCRLine` 塞给 AI 会遭遇跨栏混行、跨行折断、标签与值错位；而直接塞自造 DSL 会让模型把算力浪费在破译语法上。利用 `ScreenTextGraph` 的纯空间关系做**关系还原投影**，四步即可产出模型最擅长阅读的自然文本：

1. **弱边剪枝自然分区**：使用图上已切好的连通分区 `clusters`（先顶栏、再自左向右/自上而下），彻底隔离侧边栏、主卡片、聊天区与终端，不混行。
2. **沿最紧边还原空间关系**：
   - 紧密度高的「冒号/前浅后深」主从对（无论原图是内联、4 框双列还是上下堆叠）统一还原为 `- 前项：[#n] 完整后项`（其中跨行 `StitchedTextSpan` 已缝合成完整一句，只占 **1 个**编号）；
   - 同列整齐延伸的多行多列区块还原为带首行表头语境的表格（小模型 `rich` 档逐行写 `表头 [#n] 值`，大模型 `compact` 档用标准 Markdown 表格并带列句柄 `c1..ck`）；
   - 视觉节点与紧邻文本还原为 `- 头像 [#20] · [#21] 李雷：[#22] 完整跨行消息`；
   - 内容分析层已确认的受保护标签/表头不分配编号，仅作语境文本呈现。
3. **歧义区域保真输出**：未被强绑定的区域保留其原始行/列自然排布，只给候选节点加 `[#n]`，让 AI 结合上下文自主判断，绝不把错误猜测硬塞给模型。
4. **可选叠加本机预判状态**：
   - Tier A 已由本机遮罩的片段渲染为 `⟦已遮罩·类别⟧`（无编号）；
   - Tier B 高分预选的片段渲染为 `[#n*]`（模型无需重复输出，若判断为误报，可在 `keep` 中写出 `n` 将其降级/取消）。

### 5.2 AI 输入与输出示例

#### 系统指令（静态，支持 KV 前缀缓存，约 360 Token）

```text
你是截图隐私审查助手。输入是由截图空间关系还原出的结构化文本：
- [#12] 表示编号为 12 的可打码内容，编号后紧跟完整原文。
- 不带编号的文字（字段名、表头、标题、界面按钮）只用于理解关系，绝不能输出。
- [#12*] 表示本机已预选打码：如确实敏感无需重复输出；如结合语境属于误报，请将 12 写入 keep。
- ⟦已遮罩·类别⟧ 表示本机已遮罩的高敏内容，忽略即可。

按「打码要求」找出需要打码的编号，只输出一个 JSON 对象：
- 键为英文类别，值为编号数组，只写有命中的类别：
  person_name 人名 / phone 电话 / email 邮箱 / address 详细住址 / id_number 证件号 /
  account 银行卡或账号 / money 金额薪资 / credential 密码密钥令牌 /
  internal_host 内网主机或IP / organization 非公开组织或群名 / face_or_qr 头像人脸二维码 / other 其他
- 若某编号是一大段文字且仅其中局部敏感，写入 spans：[{"id":编号,"text":"原文片段","type":类别}]
- 国家、省、州、城市等宏观地名单独出现时不打码；知名公开品牌/软件名默认不打码；仅含街道门牌的完整住址算 address。
- 仅当需要取消 [#n*] 误报，或用户明确要求保留某项时，将编号写入 keep。

示例输入：
## 区块 1
- 姓名：[#1] 李雷
- 国家：[#2] 中国
- 平台：[#3*] GitHub
- 聊天 · 昵称 [#4] 韩梅梅：[#5] 周五去上海，快递寄到徐汇区漕溪北路 88 号 1203 室
示例输出：
{"person_name":[1,4],"spans":[{"id":5,"text":"徐汇区漕溪北路 88 号 1203 室","type":"address"}],"keep":[3]}
```

#### 用户消息示例（由图自动还原跨行地址、4 框双列 KV、堆叠表单与聊天关联）

```text
打码要求：默认隐私预设（人名、联系方式、详细住址、证件、金额、密钥、头像）
额外要求：无

截图内容：
## 区块 1（顶栏）
文件 · 编辑 · 视图 · 员工档案

## 区块 2
- 姓名：[#1] 张三
- 手机号：⟦已遮罩·手机号⟧
- 性别：[#2] 男
- 部门：[#3] 华东交付部
- First Name：[#4] John
- Last Name：[#5] Doe
- 国家/地区：[#6] United States
- 州：[#7] California
- 详细地址：[#8*] 广东省深圳市南山区科苑南路 3099 号 1802 室

## 区块 3（表格，列句柄 c1=姓名 c2=工号 c3=月薪）
- 第 1 行：姓名 [#9] 王五；工号 [#10] A1024；月薪 [#11] ¥32,000
- 第 2 行：姓名 [#12] 赵六；工号 [#13] A1025；月薪 [#14] ¥28,500

## 区块 4
- 群名：[#15] 华东交付群
- 头像 [#16] · 昵称 [#17] 李雷：[#18] 明天去广州出差，合同寄到天河区体育西路 191 号中石化大厦 B 座 2003
- 头像 [#19] · 本人：[#20] 收到，已用 ⟦已遮罩·邮箱⟧ 回复
```

#### 期望输出（约 65 Token）

```json
{"person_name":[1,4,5,9,12,17],"money":[11,14],"organization":[15],"face_or_qr":[16,19],"spans":[{"id":18,"text":"天河区体育西路 191 号中石化大厦 B 座 2003","type":"address"}]}
```

### 5.3 各引擎接入规范

| 引擎 | 协议与约束 | 预算与容错 |
|---|---|---|
| OpenAI 兼容（GPT / Claude 网关 / Gemini / DeepSeek / Ollama / vLLM / LM Studio） | 按「`baseURL` + `modelName`」逐级协商并缓存：`json_schema (strict)` → `json_object` → 不设 `response_format` | `temperature: 0`；`max_tokens = min(1024, 96 + 8 × 待判槽位数)`；按端点尝试关闭思考（`reasoning_effort: "minimal"` / `enable_thinking: false` / `think: false`）；遇 `finish_reason == "length"` 且 `content` 为空时关闭思考重试一次 |
| Apple Foundation Models | `@Generable` 扁平 DTO（类别 `[Int]?` + `spans` + `keep`） | `samplingMode: .greedy`；Schema 计入 4096 上限，超预算自动降为 `compact` 或按区块分片 |
| MLX（Qwen3 1.7B/4B） | 少样本示例 + 宽松解析（预留 `LogitProcessor` 约束解码扩展点） | `enable_thinking: false`；静态系统指令走 KV 前缀缓存 |
| 云端决策 API（OpenAI / Gemini Decisions） | 仅对未预选的 Tier B 槽位发起并行二元/多选决策，问题文本直接取自图还原的单行带标签语境 | 保留 `LocalPreRedactionGate` 本机高敏涂黑校验 |

---

## 6. 关系感知的后续收敛链路

AI 返回结果后，继续依托 `ScreenTextGraph` 完成四步高质量收敛：

```mermaid
flowchart LR
    RAW["模型原始输出"] --> VER["1. DecisionVerifier 五层容错回查"]
    VER --> REL["2. 图关系联动与同屏实体传播"]
    REL --> MAP["3. sourceMap 多行像素反投影"]
    MAP --> GRD["4. 终局守卫: Label / Geo / PublicEntity / 面积熔断"]
    GRD --> OUT["最终 RedactionSuggestion"]
```

### 6.1 五层容错回查（`DecisionVerifier`）

1. **L0 清洗**：剥离思考块（`<think>...</think>`）、代码围栏与前后解释文字，括号配平提取首个 JSON 对象。
2. **L1 严格解码**：按分组 JSON Schema 解码。
3. **L2 形态兼容**：兼容 `[{"id":3,"type":"phone"}]`、`{"3":"phone"}`、`{"人名":[3]}`、`["#3 phone"]` 等常见小模型漂移与中英文同义类别名。
4. **L3 编号校验**：仅接受图上合法的槽位编号或列句柄；标签/表头不具编号，天然被拒。
5. **L4 邻域原文漂移修复**：对 `spans.text` 做 NFKC 与空白归一化验证；若该文本不在指定编号内，**沿图上 1 跳邻接节点（同区块/相邻行）查找唯一匹配槽位**完成编号漂移修复（置信度降为建议档 0.60），找不到或多处歧义则安全丢弃。

### 6.2 图关系联动、纠偏与同屏实体传播

- **AI 纠偏生效**：若 AI 在 `keep` 中返回了某个 Tier B 预选槽位 `[#n*]`，自动将该建议降级为未勾选或移除（Tier A 仅在用户指令显式要求保留时响应 `keep`）。
- **同屏实体传播（Co-reference Propagation）**：凡是高置信确认的人名、非公开机构或账号（长度 ≥ 2、不在停用词与公共实体词典中），自动扫描图上其余非标签 `ValueSlot`，补全同屏重复出现但被小模型漏掉的位置（零额外 Token 成本）。
- **图关系视觉联动**：当用户指令针对特定聊天对象（如「只打码李雷相关内容」）时，可通过 `visualToText` 边由昵称节点直接关联到其头像节点。
- **`sourceMap` 精确多行反投影**：无论裁决命中整个 `StitchedTextSpan` 还是其中的局部 `spans` 子串，统一通过 `span.sourceMap` 映射回原图 1~N 个原始 `OCRLine` 的精确词框并执行行高 15% 外扩与裁剪。

### 6.3 终局守卫铁律

所有通道（正则、NER、字段直驱、AI、同屏传播）在进入 `RedactionMerger` 前统一经过四道确定性守卫：

1. **`LabelGuard`**：扣除所有受保护标签/表头/控件区间（仅当高敏正则凭证据完整落入标签位置时保留遮罩并记日志），保障**标签命中率 = 0**。
2. **`GeoGuard`**：类型为 `.address` 但仅含独立宏观地名且无用户显式指令时丢弃，保障**宏观地名误打率 = 0**。
3. **`PublicEntityGuard`**：拦截未被指令点名的公共品牌、开发摘要与空值占位词。
4. **形态与面积熔断**：校验明显矛盾类别（如 `email` 不含 `@`、`phone` 不含数字降为建议项）并沿用 60% 面积熔断。

---

## 7. 隐私边界与 API 外发提示

- **统一简洁口径**：无论使用 **OpenAI 兼容 API** 还是 **云端决策 API**，UI 均明确提示「会将截图内容发送至所配置的 API，请自行甄别目标服务的安全性」，不罗列具体传输字段细节。
- **区分本机与外部提示样式**：
  - OpenAI 兼容端点为本机回环地址（`localhost` / `127.0.0.1` / `::1`）时使用温和蓝色提示，同时提醒改为外部接口时需自行甄别安全性；
  - OpenAI 兼容外部端点与所有云端决策 API 使用琥珀色警示横幅，并在打码助手侧栏同步展示紧凑警示条。
- **日志最小化**：系统日志严禁记录 AI 投影原文与模型原始输出，仅记录节点数、边数、Token 估算与耗时。

---

## 8. 一步到位实施清单（直接替换旧语义层）

跳过零散修补，按「纯关系图 → 内容分析层 → AI 还原投影与收敛 → 引擎接入」四步直接构建新架构并清理旧版面与自造 DSL 代码：

| 阶段 | 文件 | 职责与核心变更 |
|---|---|---|
| **1. 纯文本空间关系图（零内容分析）** | `ScreenTextGraph.swift`、`SegmentSplitter.swift`、`VisualTypographySampler.swift`、`ScreenTextGraphBuilder.swift`、`GraphWalkEngine.swift` | 宽空白与纯标点切段、轻量字色对比/底色/分隔线采样、四向空间紧密度边计算、弱边分区、最紧边优先深度递归与 `StitchedTextSpan`（含 `sourceMap`） |
| **2. 内容分析层与守卫基座** | `FieldLabelLexicon.swift`、`GeoGranularityClassifier.swift`、`PublicEntityGuard.swift`、`LabelGuard.swift`、`RuleProjection.swift`、`RuleRedactionEngine.swift`、`NaturalLanguageNERDetector.swift` | 独立于底层图的 `NodeAnnotations`：锚定敏感/非敏感/排除三表、地理三级与 60KB 地名库、公共品牌/开发符号/空值过滤、利用图 `walkReverse` 与 `stitchContinuation` 完成 Tier A/B/C 三档仲裁 |
| **3. AI 关系还原投影与回查收敛** | `AIProjection.swift`、`DecisionEnvelopeParser.swift`、`DecisionVerifier.swift`、`EndpointCapabilityCache.swift`、`EntityPropagationPass.swift` | 基于纯图分区与最紧边还原自然文本（`rich` / `compact`）、英文分组 JSON、五层容错与图邻域漂移修复、AI `keep` 纠偏、同屏实体传播与 `sourceMap` 多行像素反投影 |
| **4. 引擎与主管线接入** | `DefaultRedactionPipeline.swift`、`OpenAICompatibleEngine.swift`、`FoundationModelsEngine.swift`、`MLXTextEngine.swift`、`OpenAIDecisionsEngine.swift`、`GeminiDecisionsEngine.swift` | 缓存并复用 `ScreenTextGraph`；接入格式逐级协商、动态 `max_tokens`、思考控制与新 `@Generable` DTO；清理旧 `StructuredPromptSerializer` / `CompactDecisionParser` / `ScreenLayoutAnalyzer` |

---

## 9. 回归评测集与验收门槛

### 9.1 20 个核心验收场景

| # | 场景 | 必须打码 | 绝不能打码 |
|---|---|---|---|
| 1 | 单行双内联 KV（`姓名: 张三  手机号: 138...`） | 张三、手机号 | 姓名、手机号（标签） |
| 2 | 同行双内联框 ×3 行（含国籍、部门） | 人名、号码、邮箱、证件号 | 所有标签、中国、部门 |
| 3 | 同行 4 框双列 KV ×4 行 | 姓名/手机/邮箱/详址/卡号的值 | 全部字段标签、性别、城市 |
| 4 | 同行 6 框三列 KV（英文） | John、Doe | 全部标签、United States |
| 5 | 上下堆叠双列表单（无冒号） | John、Doe、邮箱、电话 | First Name、Last Name、Email、Phone |
| 6 | 上下堆叠三列 + 地理 | 1 Infinite Loop、95014 | 全部标签、United States、California、San Francisco |
| 7 | 跨行折断表单住址（2 行） | 完整两行地址（经 `StitchedTextSpan` 精确映射到两行像素框） | 收货地址（标签） |
| 8 | 真实二维表格（含折行单元格） | 姓名列与月薪列完整单元格（含折行两行） | 表头、部门列 |
| 9 | 无表头流水表 | 金额列（按预设） | 日期列、公开商户名 |
| 10 | 两列无冒号设置页（浅灰标签） | 设备名中的人名 | 全部左列标签 |
| 11 | 群聊（跨行消息 + 头像联动） | 头像、昵称、群名、跨行详细住址片段 | 单独出现的「广州」、时间戳 |
| 12 | 终端与代码（含 Git SHA / UUID） | `sk-...` 密钥、真实内网 IP `10.0.3.7` | `export`/`ssh`/`git`、40 位 Git Commit SHA、UUID、`127.0.0.1` |
| 13 | 英文段落地理 | `1600 Amphitheatre Pkwy, Mountain View, CA 94043` 整段 | 单独出现的 `China`、`California` |
| 14 | 中文地理表单 | `南山区科苑路 15 号` | 中国、广东省、深圳市、所有标签 |
| 15 | 标签含敏感词但非敏感 | `10.0.0.1`（归类 `internalHost`） | `周报`、`iPhone 16`、`1,532`；不得将 IP 归为地址 |
| 16 | 公共品牌与机构反误打 | 私人客户/员工姓名与真实公司名（按语境） | `Apple`、`GitHub`、`微信`、`招商银行`、`OpenAI` |
| 17 | 巧合 Luhn 订单号与空值占位 | 真实银行卡号 | `订单号: 4111...`（Luhn 过检但标签为订单号）、`姓名: 未填写`、`薪资: 面议` |
| 18 | 同屏实体一致性传播 | 同一人名在标题、表单、聊天正文全部 4 处 | 字段标签、无关词 |
| 19 | AI 协议五层容错与 `keep` 纠偏 | 正确解析字典/围栏/思考块/邻域漂移；`keep` 成功取消 Tier B 误报 | 幻觉编号、标签原文 |
| 20 | 超密页面（450 行日志 + 侧栏）与推理模型预算 | 正则高敏项；推理模型非空返回 | 图构建 + 递归耗时 ≤ 15 ms |

### 9.2 验收硬门槛

| 指标 | 定义 | 门槛 |
|---|---|---|
| 标签命中率 | 落在受保护标签/表头区间的遮罩数 ÷ 标签总数 | **= 0** |
| 宏观地名独立误打率 | 单独出现的国家/州/省被误遮罩次数 ÷ 出现次数 | **= 0** |
| 公共实体与开发符号误打率 | 场景 12/16/17 中品牌、SHA、UUID、订单号、空值误打次数 | **= 0** |
| 跨行缝合与结构绑定准确率 | 场景 1–11 中标签配对与跨行拼接完全正确的比例 | ≥ 95% |
| AI 协议解析成功率 | 经 L0–L4 容错后得到合法决策的比例 | ≥ 99% |
| 图构建 + 规则投影耗时 | 常规页面（≤150 行）/ 超密页面（450 行） | ≤ 6 ms / ≤ 15 ms |
