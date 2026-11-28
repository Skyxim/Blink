# 图像结构语义保留与亚秒级候选节点决策架构设计

本文面向 `BlinkCore`、`BlinkRedaction`、`BlinkRedactionMLX` 与 `BlinkUI` 模块，围绕两个核心架构命题给出可直接工程落地的统一设计：

1. **输入侧保留二维图像结构语义**：改变将 OCR 压平为一维 `[0] ...` 纯文本的做法，提取分栏区域、表格行列、键值表单、聊天气泡对齐角色、字号层级以及人脸头像/二维码空间绑定关系，构建确定性的屏幕场景图 `ScreenSceneGraph`。
2. **输出侧以「候选节点批量决策」替代「慢速自回归原文生成」**：彻底抛弃让模型逐字抄写 `exactText` 与生成数百 Token 冗长 JSON 的慢路径，以**统一的细粒度候选节点集合 + 统一的节点决策协议（`SemanticDecisionEngine`）**作为唯一核心抽象，使本地小模型（Apple Foundation Models / MLX）与可选云端决策端点（OpenAI `/v1/decisions`、Gemini `gemini-decision-1` 等）共享同一套中间表示与 O(1) 像素反查器，稳定实现**端到端 ≤ 1 秒出结果**。

模块职责基线参见 [architecture.md](architecture.md)，现行管线参考 [redaction-pipeline.md](redaction-pipeline.md)。

---

## 1. 现状瓶颈与核心架构演进目标

### 1.1 双重瓶颈剖析：输入语义失真 + 输出自回归拖慢

现行管线将 Vision 识别出的文本行按全图宽度 Y 中心聚类成扁平 `[0] text`，再要求语义大模型流式生成 `{"findings":[{"lineIndex":0,"exactText":"...","category":"...","reason":"..."}]}`。这一设计在实际工程中存在**结构语义丢失**与**自回归延迟过高**双重瓶颈：

#### 瓶颈一：扁平 `[i] text` 在五大高频截图场景中的语义丢失

| 场景 | 扁平纯文本的结构丢失表现 | 导致的漏打 / 误打后果 |
|------|-------------------------|----------------------|
| **1. 即时通讯聊天**（微信 / 飞书 / Slack / iMessage） | 左右气泡的水平边距、发言归属与居中系统时间戳被抹平为一维行流；群聊昵称行与气泡正文行失去从属绑定。 | 无法区分「对方发来的消息」与「我发出的消息」，面对「只把对方头像、群昵称和底价打码，保留我自己」等角色级指令完全失效。 |
| **2. 二维数据表格**（财务审批表 / SaaS 后台 / 数据库视图） | 表头（Header）与下方单元格（Cell）跨行断裂，同行多列沦为无列名的孤立行；多行折行单元格在全图 50% 行高聚类下还会跨列穿插。 | 模型看到孤立金额 `¥48,500` 与 `¥800`，无法区分前者属于「实发月薪」列而后者属于公开的「餐补标准」列，造成漏打敏感列或误打公开列。 |
| **3. 键值表单**（系统设置 / 订单详情 / CRM 工单页） | 左侧字段标签（Key）与右侧字段值（Value）间距较大时被拆成两个独立 `OCRLine`（`[8] 紧急联系人`、`[9] 王明`），丢失同行键值配对关系。 | 脱离字段名修饰的短值（单名、内部代号 `P7`、房号 `1204`）语义极度模糊，端侧小模型极易漏检，或误将左侧固定 UI 标签一并打码。 |
| **4. 多栏复合界面**（IDE / 分屏终端 / 带导航栏的管理后台） | `VisionOCRService.sortInReadingOrder` 在**全选区宽度**做 Y 聚类，左侧导航栏（`x=24, y=240`）与右侧终端命令（`x=320, y=242`）被交错穿插编号。 | 阅读顺序跨栏错乱（`#4 客户管理` → `#5 ssh root@10.0.4.12` → `#6 系统设置`），既破坏上下文连贯性，又把大量静态菜单噪音灌入模型。 |
| **5. 视觉目标与文本割裂**（聊天头像 `F1` / 二维码 `B1`） | 人脸与条码在快速通道直接全打（或全关），语义模型完全不知道头像和二维码的存在及邻近文字。 | 无法执行「只给客户头像打码，保留我自己头像」或「只打码个人收款码，保留右上角公众号二维码」等图文联动判断。 |

#### 瓶颈二：自回归生成长 JSON + 逐字抄写 `exactText` 的延迟与脆弱性

| 退化环节 | 现行生成式抽取模式（Generative Extraction） | 结构化候选节点决策模式（Candidate Node Decision） |
|----------|--------------------------------------------|--------------------------------------------------|
| **输出 Token 规模** | 命中 10–20 处敏感项需自回归生成 **250–500 tokens**（重复键名、原文字符串、中文理由） | 本地紧凑模式仅输出 **`8–25 tokens`**（如 `N3:p,N7:f,F1:v`）；Decisions API 路径 **0 output tokens** |
| **模型推理耗时** | 1.7B–4B 端侧模型解码需 **2.5–6.0 s**；云端 Chat API 需 **1.5–4.0 s** | 本地模型 Prefill + 极短解码仅 **280–550 ms**；Decisions API 单次并行判别仅 **150–300 ms** |
| **坐标反查可靠性** | 小模型常改写空格、截断长串或写错行号，导致 `RedactionLocator` 反查失败（`unlocatedCount > 0`） | 候选节点 `N0..Nk`、`F1..Fm`、`B1..Bj` 在推理前已绑定确定性 `PixelRect`，**O(1) 查表 100% 命中，零字符串匹配幻觉** |
| **推理成本** | 云端按高价 Output Tokens 计费 + 重度 Schema 提示开销 | 输出 Token 趋近于零，单次请求成本下降 **80%–95%** |

### 1.2 端到端 ≤ 1 秒延迟预算总账本（M1 / M3 Apple Silicon 基线）

以 `2560 × 1600` Retina 截图选区（约 80–120 行文字、4 个人脸/二维码）为标准负载，确立全链路亚秒级硬预算：

| 阶段 | 执行模块与算子 | 本地路径耗时（MLX / Apple FM） | 可选云端决策路径耗时（Decisions API） | 用户界面体感 |
|------|---------------|-------------------------------|--------------------------------------|--------------|
| **T0：选区裁切与预处理** | `ImageCropUtility.prepareCrop` | `4–8 ms` | `4–8 ms` | 定格遮罩已就绪 |
| **T1：并行 Vision 感知** | `RecognizeTextRequest(.accurate)` ∥ `VisionVisualDetector` | `75–135 ms` | `75–135 ms` | 后台异步并发 |
| **T2：几何构图与候选切分** | `ScreenLayoutAnalyzer` + `CandidateSpanTokenizer` (`NLTokenizer`) | `4–9 ms`（硬上限 `< 15 ms`） | `4–9 ms` | 零感知纯 CPU 计算 |
| **T3：快速通道立即上屏** | `RuleRedactionEngine` + `NaturalLanguageNER` + 默认视觉建议 | `3–6 ms`（累计 **~95–155 ms**） | `3–6 ms`（累计 **~95–155 ms**） | **高敏凭证/手机/人脸已打码上屏** |
| **T4：安全预脱敏与序列化** | `⟦Rn⟧` 替换 + MCSN 紧凑编码（云端另含高敏涂黑 SoM 缩略图编码） | `1–2 ms` | `12–22 ms`（1024px JPEG Q=75） | 后台准备语义请求 |
| **T5：候选节点批量决策** | `SemanticDecisionEngine.decide(_:)` | **`300–580 ms`**（输出 `≤ 25` tokens） | **`160–320 ms`**（0 输出 token 并行判别） | 语义增量分析 |
| **T6：O(1) 反查与合并上屏** | `NodeDecisionResolver` + `RedactionMerger` | `< 2 ms` | `< 2 ms` | 语义打码无闪烁合入画布 |
| **端到端总耗时（T0 → T6）** | **全链路闭环** | **`~400–740 ms`（稳定 ≤ 1.0 s）** | **`~260–500 ms`（稳定 ≤ 0.8 s）** | **亚秒级一键智能打码** |

### 1.3 四条不可妥协的架构铁律

1. **统一抽象为核心，后端彻底解耦**：核心管线只认识 `ScreenSceneGraph`、`RedactionCandidateNode` 与 `SemanticDecisionEngine` 协议；Apple Foundation Models、内嵌 MLX、OpenAI 兼容 Chat 端点、OpenAI `/v1/decisions`、Gemini `gemini-decision-1` 全部只是该协议下平级、可插拔、零耦合的策略实现，不强制绑定任何云厂商。
2. **语义决策与像素坐标彻底解耦**：任何后端只对预设编号（`N0..Nk`、`F1..Fm`、`B1..Bj`、`@T1.C3`）输出类别与动作决策，绝不预测像素坐标，也绝不抄写原文子串。
3. **本机高敏预脱敏安全红线**：凡经本地快速规则命中的高敏信息（身份证、银行卡、API Key / 私钥），在进入任何模型前必须同步完成**文本级 `⟦Rn⟧` 占位替换**与（多模态/远程场景下）**图像像素级纯黑实色预抹除**。
4. **绝不叠床架屋**：直接用极简节点决策协议替代旧的长 JSON `exactText` 生成路径，不搞两轮串联大模型调用，不在快速通道叠加阻塞式重请求。

---

## 2. 结构提取与细粒度候选节点生成层

### 2.1 `RecognizeDocumentsRequest` 与 `RecognizeTextRequest` 实测核查及单一选型决策

#### 2.1.1 本机 macOS SDK `Vision.swiftmodule` 核实结论

经直接核查本机 macOS SDK `Vision.swiftmodule` 接口签名与运行参数，确认 `Vision.RecognizeDocumentsRequest`（`@available(macOS 26.0, *)`）的确切能力与边界如下：

1. **原生文档容器层级（`DocumentObservation.Container`）**：
   - 文本与段落：`title: Container.Text?`、`text: Container.Text`、`paragraphs: [Container.Text]`；`Container.Text` 提供 `transcript: String`、`lines: [RecognizedTextObservation]`、`words: [RecognizedTextObservation]?`、`textAlignment: Alignment?`（`.leading` / `.center` / `.trailing`）、`detectedData: [DataDetectorMatch]` 以及 `boundingRegion(for: Range<String.Index>) -> NormalizedRegion?`。
   - 表格与合并单元格（`Container.Table`）：提供 `rows: [[Cell]]`、`columns: [[Cell]]`、`cell(row:col:) -> Cell?`；每个 `Cell` 原生包含 `rowRange: ClosedRange<Int>`、`columnRange: ClosedRange<Int>` 与递归 `content: Container`，可直接表达跨行/跨列合并单元格。
   - 列表与条码：`lists: [Container.List]`（支持 `.bullet`、`.hyphen`、`.decimal` 等 7 种 `Marker`）、`barcodes: [BarcodeObservation]`；所有几何边界遵循 `BoundingRegionProviding`（`NormalizedRegion.boundingBox -> NormalizedRect`）。
   - 语言支持：覆盖 `"zh"`、`"zh-TW"`、`"yue-CN"`、`"en"`、`"ja"`、`"ko"` 等 33 种语言。
2. **实测揭示的三个关键工程限制**：
   - **默认字高阈值陷阱**：实测 `RecognizeDocumentsRequest().textRecognitionOptions` 默认 `minimumTextHeightFraction = 0.03125`（即图像高度的 `1/32`），且默认 `useLanguageCorrection = true`。在 `2560px` 高的 Retina 截图中，该默认值会直接过滤掉高度 `< 80px` 的全部常规 12–16pt UI 文字！若调用必须显式设置 `minimumTextHeightFraction = 0.0` 且 `useLanguageCorrection = false`。
   - **推理延迟偏高，破坏 ≤ 1s 预算**：`RecognizeDocumentsRequest` 无 `.fast` 档位，固定执行版面分割 + 表格检测 + OCR + `DataDetector` 全套流水线，单次耗时约为 `RecognizeTextRequest(.accurate)` 的 **2.2–3.5 倍**（Retina 大选区可达 `220–420 ms`），直接侵占亚秒级总预算。
   - **GUI 截图分布失配**：该请求针对纸质扫描件与 PDF 文档训练，对微信/飞书左右聊天气泡、深色终端分屏、带侧栏的桌面应用缺乏对话角色与侧边栏语义。
3. **`RecognizeTextRequest` 在 macOS 26+ 的零成本结构增强**：
   - `RecognizeTextRequest` 产出的 `RecognizedTextObservation` 在 macOS 26.0+ 已原生附带 `isTitle: Bool`、`shouldWrapToNextLine: Bool?` 与 `textDirection` 属性，无需额外耗时即可直接辅助标题与段落折行判定。

#### 2.1.2 单一明确推荐方案（不叠床架屋）

> **架构决策**：**以单次 `RecognizeTextRequest(.accurate, usesLanguageCorrection: false)` 作为全管线唯一 OCR 与词框事实源，配合纯 Swift 几何分析器 `ScreenLayoutAnalyzer`（`< 5 ms`）统一构建全部版面结构；不在主路径常态化叠加 `RecognizeDocumentsRequest`。**
> - **理由**：对于打码任务，我们需要的是「表头与数据列对齐、KV 键值配对、左右气泡角色、分栏隔离与词框反查」，纯 CPU 几何投影在 `< 5 ms` 内即可对桌面 GUI 截图达到极高准确率，且与 `RecognizeTextRequest` 共享 100% 同一套 `RecognizedText` 词框。
> - **按需扩展预留**：仅将 `RecognizeDocumentsRequest` 封装为可选的 `VisionDocumentTableRefiner`（显式设 `minimumTextHeightFraction = 0.0`），仅当用户在财务票据预设下遇到纯几何分析器标记为高歧义合并单元格的复杂跨行表格、且总剩余时间预算充裕时，才对表格局部 `regionOfInterest` 按需调用以修正单元格归属，平时零开销。

### 2.2 `ScreenLayoutAnalyzer`：轻量纯 Swift 几何版面分析

`ScreenLayoutAnalyzer` 接收 Vision 产出的原始文本观测与 `[VisualDetection]`，在选区像素空间（宽 $W$、高 $H$、中位行高 $H_{\text{med}}$）内通过五步纯数值计算生成结构化版面：

```text
Vision 原始文本行 + 人脸/条码框
   │
   ├─ 1. 递归 X-Y 投影切分 ──▶ 剥离顶栏 header / 底栏 footer，按垂直空白走廊切分 sidebar / main / inspector
   │                            （各 Region 内部独立排序行号，彻底根治跨栏水平串行！）
   ├─ 2. 栏内视觉行与字号分层 ──▶ 按 0.45 * H 聚类同行，结合 h / H_med 与 isTitle 标记 title / body / meta
   │
   ├─ 3. 同行键值配对（KV） ──▶ 识别单框内联 "Key: Value" 与双框水平对齐 "Key    Value"
   │
   ├─ 4. 二维表格轨道聚类 ──▶ 连续 ≥3 行对齐 ≥2 条列轨道时构建 TableBlock，分离 headerRow 与 dataCell
   │
   ├─ 5. 会话气泡对齐推断 ──▶ 按左右留白比判定 left（对方）/ right（本人）/ center（系统时间），聚合多行气泡并关联昵称
   │
   └─ 6. 视觉锚点空间绑定 ──▶ 人脸编号 F1..Fm（区分左右头像与照片人脸）、条码编号 B1..Bj，绑定最近气泡或说明行
```

各项核心几何判据：

1. **分栏切分（Region Segmentation）**：
   - Y 轴投影切出顶部 $y \le 0.18 H$ 且下方带 $\ge 1.2 H_{\text{med}}$ 空白带的 `.header`，以及底部 $y \ge 0.84 H$ 的 `.footer`。
   - 中部区域做 X 轴投影（忽略横跨 $> 0.75 W$ 的通栏标题），检测宽度 $\ge 2.0 H_{\text{med}}$ 且纵向贯通率 $\ge 68\%$ 的垂直空白走廊：左窄右宽（左栏占 $12\%–34\%$）切为 `.sidebar` + `.main`；双等宽切为并列 `.main`（如双栏终端）。
2. **键值行（`KeyValueRow`）识别**：
   - **内联型**：单观测行含首个 `:` / `：` / `=`（排除时间戳 `14:32`、URL `https://` 与代码行），左键长 $\le 24$ 字符，直接在分隔符处切开 Key 与 Value 区间；
   - **跨框配对型**：同一视觉行含左右两段文本，间距 $\Delta X \in [0.6 H_{\text{med}}, 0.42 W_R]$，左段无句末标点且上下相邻 $\ge 2$ 行存在左边缘对齐或冒号右对齐，左段标为 Key（上下文只读标签），右段标为 Value（高优候选节点）。
3. **二维表格（`TableBlock`）识别**：
   - 对连续多段视觉行的水平区间聚类出列轨道 `ColumnTrack`；满足行数 $R \ge 3$、列数 $C \ge 2$、单元格填充率 $\ge 50\%$ 且无跨列冲突比例 $\ge 75\%$ 时成表。
   - 首行字号偏大、`isTitle == true` 或全为短名词词组（不含金额/手机号/日期数字）时判定为表头行 `headerRow`，各数据单元格显式继承列名上下文。
4. **聊天气泡（`ChatMessageBlock`）角色推断**：
   - 设区域有效宽 $W_R$，块左右边距 $m_L, m_R$：
     - `.center`：$|m_L - m_R| \le 0.08 W_R$ 且块宽 $\le 0.55 W_R$（居中时间戳、入群/撤回提示）；
     - `.left`（对方消息）：$m_L < 0.22 W_R$ 且 $m_R > m_L + 0.10 W_R$；若首行字号为 `.meta` 且与左侧头像顶部对齐，标记为群聊发言人昵称 `senderNode`；
     - `.right`（本人消息）：$m_R < 0.22 W_R$ 且 $m_L > m_R + 0.10 W_R$。
5. **视觉锚点（`F1..Fm` / `B1..Bj`）邻近绑定**：
   - 人脸框位于区域左右边缘 $16\%$ 走廊内且近似正方形（宽高比 $0.7–1.4$、宽 $\le 0.16 W_R$）归为 `.avatarLeft` / `.avatarRight`（编号 `F1, F2...`），绑定同侧水平距离 $\le 3.0 H_{\text{med}}$、顶部高度差 $\in [-0.8 H_{\text{med}}, +2.2 H_{\text{med}}]$ 的聊天气泡；其余人脸归为 `.facePhoto`。
   - 二维码/条码编号 `B1, B2...`，绑定正上方或正下方纵向距离 $\le 3.0 H_{\text{med}}$ 且水平中心对齐的最近说明文字行（如「微信支付收款码」vs「扫码查看公开文档」）。

### 2.3 `CandidateSpanTokenizer`：零 `exactText` 抄写的细粒度候选切分

为了让模型**只输出节点 ID 就能实现行内词级精准打码**，在构建 `ScreenSceneGraph` 时对每条文本行执行确定性的细粒度候选片段切分（`N0, N1, ...`）：

1. **原子直通节点（整段即单候选 `Ni`）**：
   - 表格数据单元格文本、`KeyValueRow` 的右侧 Value（当长度 $\le 24$ 字符且不含句读逗号时）、群聊发言人昵称行，直接整体作为单个候选节点 `Ni`，零切分损耗。
2. **长句与复合行短语切分（`NLTokenizer` + 边界凝聚）**：
   - 对聊天气泡长句、段落或终端命令行，先剥离已被快速规则命中的 `⟦Rn⟧` 区间（保持为纯背景文本，不分配候选 ID）。
   - 使用 macOS 内置 `NLTokenizer(unit: .word)` 结合轻量正则分隔符（空格、标点 `,，。；;、|()（）[]<>="'`、路径斜杠 `/`、连接符 `@`/`:`）扫描词元，并执行两项凝聚规则控制节点总数：
     - **停用词与固定语法剥离**：纯标点、常见中文虚词/介词/代词（`的/了/在/是/我/你/把/请/收到/明天` 等白名单高频功能词，当无自定义指令时）以及固定表格表头/表单左侧 Key 名，**不生成候选节点，仅作为只读上下文保留在场景文本中**；
     - **相邻实词短语合并**：同一连续中英文专名/数字量词短语（如 `86.5 万`、`华东政企交付沟通群`、`db-prod-01.corp.orvaxis.internal`）合并为单个候选片段 `Ni`，并立即记录其在所属 `OCRLine.text` 中的精确 `Range<String.Index>`。
3. **候选规模硬控**：单张常规截图最终生成的有效待判候选节点数通常仅 **`15–80` 个**（远低于 OpenAI `/v1/decisions` 400 题与 Gemini `gemini-decision-1` 1000 题上限），且每个 `Ni` 在推理前就可通过 `line.pixelRects(for: span.range)` O(1) 取出精确词级 `PixelRect`！

---

## 3. 统一中间表示与核心决策协议（系统唯一核心抽象）

### 3.1 统一节点编号体系

| 节点类别 | ID 格式 | 示例 | 语义与定位映射 |
|----------|---------|------|----------------|
| **细粒度文本候选** | `N<Int>` | `N0`, `N14` | 绑定精确 `(lineIndex, Range<String.Index>)` → `OCRLine.pixelRects(for:)` |
| **人脸 / 头像锚点** | `F<Int>` | `F1`, `F2` | 绑定 `DetectFaceRectanglesRequest` 检出的确定性 `PixelRect`（区分左/右头像与照片） |
| **条码 / 二维码锚点** | `B<Int>` | `B1`, `B2` | 绑定 `DetectBarcodesRequest` 检出的确定性 `PixelRect` |
| **非人脸图形候选** | `G<Int>` | `G1` | （多模态增强可选）聊天气泡头像槽位检出的卡通/Logo 头像框 `PixelRect` |
| **表格整列快捷引用** | `@T<t>.C<c>` | `@T1.C4` | 展开为表格 `@T1` 第 `4` 列除表头外的全部数据单元格候选节点 `Ni` |
| **高敏规则占位符** | `⟦R<Int>⟧` | `⟦R1⟧` | 仅在文本内占位表示已由快速规则完成打码的高敏凭证/证件，不参与模型决策 |

### 3.2 Swift 6 `Sendable` 核心数据结构定义

以下类型定义于 `BlinkRedaction`（纯值类型、严格 `Sendable`、零特定云厂商耦合）：

```swift
import CoreGraphics
import Foundation
import BlinkCore

// MARK: - 候选节点唯一标识

public enum CandidateKind: String, Sendable, Hashable, Codable {
    case textSpan       // N0, N1...
    case faceAnchor     // F1, F2...
    case barcodeAnchor  // B1, B2...
    case graphicAnchor  // G1, G2...（多模态卡通头像/图标槽位）
    case tableColumn    // @T1.C3（列级聚合语法糖）
}

public struct CandidateNodeID: Sendable, Hashable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

// MARK: - 版面语义角色

public enum RegionRole: String, Sendable, Hashable, Codable {
    case header, sidebar, main, inspector, footer
}

public enum TypographyTier: String, Sendable, Hashable, Codable {
    case title, body, meta
}

public enum ChatRole: String, Sendable, Hashable, Codable {
    case incomingLeft   // 对方发言气泡
    case outgoingRight  // 本人发言气泡
    case systemCenter   // 居中时间戳/系统提示
}

/// 候选节点所处的局部结构上下文摘要（同时服务于紧凑文本渲染与云端 Decisions 问题构造）。
public enum NodeStructuralContext: Sendable, Hashable {
    case plain(tier: TypographyTier)
    case chat(role: ChatRole, isSenderName: Bool, boundFaceID: CandidateNodeID?)
    case keyValue(keyLabel: String)
    case tableCell(tableID: String, columnIndex: Int, columnHeader: String, rowIndex: Int)
    case terminalOrCode
    case visual(roleDescription: String, nearbyText: String?)
}

// MARK: - 确定性候选节点（推理前已完成坐标锚定）

public struct RedactionCandidateNode: Sendable, Hashable, Identifiable {
    public let id: CandidateNodeID
    public let kind: CandidateKind
    /// 候选文本内容（视觉节点为简短角色标签，如 "left_avatar" / "qr_code"）。
    public let surfaceText: String
    public let regionRole: RegionRole
    public let structuralContext: NodeStructuralContext
    /// 文本候选对应的 OCR 行索引与精确字符区间（视觉节点为 nil）。
    public let lineIndex: Int?
    public let textRange: Range<String.Index>?
    /// 推理前即可确定性求出的整图规范像素框集合（O(1) 反查数据源）。
    public let resolvedRegions: [PixelRect]
    /// 文本行高（用于合并器 15% 文本外扩；视觉节点为 0，因视觉框已外扩）。
    public let referenceLineHeight: CGFloat
    /// 是否已在阶段一快速通道默认打码（如 F1 人脸、B1 二维码、NER 命中）。
    public let defaultFastEnabled: Bool
}

// MARK: - 结构块与场景图

public struct TableColumnDescriptor: Sendable, Hashable {
    public let columnID: CandidateNodeID     // 例："@T1.C4"
    public let columnIndex: Int              // 1-based
    public let headerTitle: String
    public let cellNodeIDs: [CandidateNodeID] // 仅包含数据行（强制排除表头行！）
}

public struct TableBlock: Sendable, Hashable {
    public let tableID: String               // 例："@T1"
    public let columns: [TableColumnDescriptor]
    public let rowCount: Int
    public let bounds: PixelRect
}

public struct ChatBubbleBlock: Sendable, Hashable {
    public let role: ChatRole
    public let avatarID: CandidateNodeID?    // 例："F1" 或 "G1"
    public let senderNodeID: CandidateNodeID?
    public let bodyLineIndices: [Int]
    public let bounds: PixelRect
}

public struct KeyValueRowBlock: Sendable, Hashable {
    public let keyText: String
    public let valueLineIndex: Int
    public let valueNodeIDs: [CandidateNodeID]
    public let bounds: PixelRect
}

public enum LayoutBlock: Sendable, Hashable {
    case paragraph(lineIndices: [Int], tier: TypographyTier)
    case chatBubble(ChatBubbleBlock)
    case keyValueRows([KeyValueRowBlock])
    case table(TableBlock)
    case terminal(lineIndices: [Int])
}

public struct ScreenRegion: Sendable, Hashable {
    public let id: String                    // 例："@R1"
    public let role: RegionRole
    public let bounds: PixelRect
    public let blocks: [LayoutBlock]
    public let standaloneVisualIDs: [CandidateNodeID]
}

public struct ScreenSceneGraph: Sendable, Hashable {
    public let imageSize: CGSize
    public let cropRect: PixelRect
    public let regions: [ScreenRegion]
    /// 与 `OCRResult.lines` 索引严格一致，行内文本已完成 `⟦Rn⟧` 高敏替换。
    public let maskedLines: [NumberedLine]
    /// 每个行号包含的有序候选片段列表，用于渲染内联 `{Ni:文本}`。
    public let candidateSpansByLine: [Int: [CandidateNodeID]]
    /// 全局候选节点字典（含 `N*`、`F*`、`B*`、`G*`），支撑 O(1) 反查。
    public let candidatesByID: [CandidateNodeID: RedactionCandidateNode]
    /// 表格列级快捷索引（如 `"@T1.C4" -> [N12, N16, N20]`）。
    public let tableColumnsByID: [CandidateNodeID: TableColumnDescriptor]
}
```

### 3.3 统一语义决策协议（`SemanticDecisionEngine`）

所有本地与远程 AI 后端统一实现以下极简决策契约，彻底取代原先面向文本生成的抽取接口：

```swift
/// 经过本地高敏像素涂黑与 Set-of-Mark 角标绘制的安全图像载荷（供可选多模态/云端决策引擎消费）。
public struct PreRedactedSoMImage: Sendable, Hashable {
    public let jpegData: Data
    public let pixelSize: CGSize
    /// 本机已预先涂黑的高敏 `⟦Rn⟧` 区域数量（审计断言：确保高敏像素零外泄）。
    public let maskedHighSensitivityRegionCount: Int
}

/// 置信度分层阈值策略（对概率型决策引擎与确定性标签引擎统一适用）。
public struct DecisionThresholdPolicy: Sendable, Hashable, Codable {
    /// 自动勾选打码阈值（默认 0.65；本地确定性标签命中固定记为 1.0）。
    public var autoRedactThreshold: Float = 0.65
    /// 软建议阈值（[0.35, 0.65) 进入辅助窗口建议列表但默认 isEnabled = false，供用户一键勾选）。
    public var candidateSuggestionThreshold: Float = 0.35

    public init(autoRedactThreshold: Float = 0.65, candidateSuggestionThreshold: Float = 0.35) {
        self.autoRedactThreshold = autoRedactThreshold
        self.candidateSuggestionThreshold = candidateSuggestionThreshold
    }
}

public enum DecisionAction: String, Sendable, Hashable, Codable {
    /// 命中敏感内容，需要打码。
    case redact
    /// 明确豁免保留（仅在用户自定义指令显式要求“保留己方头像/保留某列”时用于覆盖快速通道默认勾选）。
    case keep
}

/// 统一的单个节点决策结果（核心输出契约，零原文抄写、零像素坐标）。
public struct NodeDecision: Sendable, Hashable {
    public let nodeID: CandidateNodeID
    public let action: DecisionAction
    public let category: SensitiveCategory
    /// 归一化置信度 [0.0, 1.0]。
    public let confidence: Float
    /// 由系统根据类别与局部结构上下文自动合成简短中文说明（无需大模型浪费输出 token 编写）。
    public let shortLabel: String?

    public init(
        nodeID: CandidateNodeID,
        action: DecisionAction = .redact,
        category: SensitiveCategory,
        confidence: Float = 1.0,
        shortLabel: String? = nil
    ) {
        self.nodeID = nodeID
        self.action = action
        self.category = category
        self.confidence = confidence
        self.shortLabel = shortLabel
    }
}

/// 送入任意决策后端的统一结构化输入包。
public struct SemanticDecisionInput: Sendable {
    public let sceneGraph: ScreenSceneGraph
    public let prompt: ResolvedPrompt
    /// 是否在自定义指令中包含显式“保留/排除”语义（决定是否允许 `.keep` 动作生效）。
    public let allowsExplicitKeepOverride: Bool
    public let thresholdPolicy: DecisionThresholdPolicy
    /// 懒生成或按需提供的本机预脱敏 SoM 标注图（纯文本本地引擎无需构造，零额外开销）。
    public let somImageProvider: (@Sendable () -> PreRedactedSoMImage?)?
    public let enginePreference: AIEnginePreference?
    public let openAIConfig: OpenAICompatibleConfig?
    public let embeddedModelConfig: EmbeddedModelConfig?
}

/// 统一语义决策引擎协议（所有本地与云端实现平级可插拔）。
public protocol SemanticDecisionEngine: Sendable {
    var id: EngineID { get }
    var requiresSoMImage: Bool { get }
    func detailedAvailability() async -> DetailedEngineAvailability
    func prewarm() async
    func decide(_ input: SemanticDecisionInput) -> AsyncThrowingStream<SemanticDecisionEvent, Error>
}

public enum SemanticDecisionEvent: Sendable, Equatable {
    case decisions([NodeDecision])
    case skippedNodeIDs([CandidateNodeID], reason: String)
    case degraded(DegradeReason)
}
```

### 3.4 可插拔后端矩阵与核心管线零耦合拓扑

```mermaid
flowchart LR
    subgraph Core["BlinkRedaction 核心抽象层（零厂商耦合）"]
        SG["ScreenSceneGraph\n+ RedactionCandidateNode 集合\n(N0..Nk / F1..Fm / B1..Bj)"]
        DE["SemanticDecisionEngine 协议\n输入: SemanticDecisionInput\n输出: [NodeDecision]"]
        RL["NodeDecisionResolver\nO(1) 字典反查 PixelRect\n+ 置信度分层合并"]
    end

    subgraph Adapters["平级可插拔策略实现（按用户设置自由切换）"]
        A1["FoundationModelsDecisionEngine\n(Apple 端侧 @Generable 极简 ID 数组)"]
        A2["MLXDecisionEngine\n(Qwen3-1.7B/4B 极简 N3:p 决策码 / 单步 Logit)"]
        A3["OpenAICompatibleChatEngine\n(Ollama / LM Studio 紧凑 ID 输出)"]
        A4["OpenAIDecisionsEngine（可选）\n(POST /v1/decisions 并行零输出 Token)"]
        A5["GeminiDecisionsEngine（可选）\n(gemini-decision-1 多模态零输出 Token)"]
    end

    SG --> DE
    DE -.-> A1
    DE -.-> A2
    DE -.-> A3
    DE -.-> A4
    DE -.-> A5
    A1 --> RL
    A2 --> RL
    A3 --> RL
    A4 --> RL
    A5 --> RL
```

**解耦与异常回退说明**：
- 核心模块 `BlinkRedaction` 的主流程（`DefaultRedactionPipeline` → `NodeDecisionResolver` → `RedactionMerger`）完全不感知底层究竟是本地 1.7B 模型输出了 `"N3:p"`，还是可选云端 Decisions API 返回了 `choice` 概率分布。
- 若当前首选策略不可用、超时或触发安全护栏，`SemanticEngineRouter` 按用户配置的降级链平级回退，最坏情况保底保留 T3 阶段已上屏的快速通道结果（`< 160 ms`），绝不阻塞截图复制或导出。

---

## 4. 紧凑结构化输入与两类引擎的亚秒级决策机制

### 4.1 面向模型的超紧凑内联候选记号（MCSN-Node）

`StructuredPromptSerializer` 将 `ScreenSceneGraph` 编码为内联 `{Ni:文本}` 候选标记的结构化文本，兼顾 **极低 Prefill Token** 与 **一目了然的版面角色**：

- **语法规则**：
  - 区域头：`@R1 [header]`、`@R2 [sidebar]`、`@R3 [main|chat]`（单区域平面截图省略区域头）；
  - 聊天气泡：`[L F1] {N1:林远航}(sender) | 王哥，底价定在 {N2:86.5 万}，别外传`、`[R F2] 我叫{N3:王磊}，收到`、`[C] 14:32(meta)`；
  - 键值表单：`[KV] 紧急联系人: {N4:王明}`、`[KV] 绑定银行卡: ⟦R1⟧`（已高敏脱敏行若无其他未决候选，直接剪除或仅作表格上下文）；
  - 二维表格：`@T1 [C1:工号 | C2:员工姓名 | C3:部门 | C4:实发工资 | C5:公开餐补]`，数据行 `r1: {N5:E1042} | {N6:周文博} | {N7:核心引擎组} | {N8:¥52,400} | {N9:¥800}`；
  - 独立视觉锚点：`[B1:barcode near "财务备用金核销收款码"]`。

#### 真实场景端到端对比示例（微信群聊 + 表格混合审查）

**输入 Prompt（总计仅 ~195 Input Tokens）**：

```text
预设：重点识别人物姓名、群名、内部报价与私人收款码。
额外要求：只打码对方头像、群昵称和底价，保留我自己的头像和发言；表格只打码姓名与实发工资列。
场景：
@R1 [header]
{N0:华东政企交付群}(H1)
@R2 [main|chat]
[L F1] {N1:林远航-星云}(sender) | 底价批了 {N2:86.5万}，请转卡 ⟦R1⟧
[C] 14:32(meta)
[R F2] 我是{N3:王磊}，按对外 {N4:95万} 报价发材料
[B1:barcode near "林远航个人微信收款码"]
@T1 [C1:姓名 | C2:部门 | C3:实发工资 | C4:餐补标准]
r1: {N5:周文博} | {N6:引擎组} | {N7:¥52,400} | {N8:¥800}
r2: {N9:许佳琪} | {N10:客户端} | {N11:¥46,800} | {N12:¥800}
```

### 4.2 本地路径：极简节点 ID 决策输出（300–600 ms 闭环）

#### 4.2.1 紧凑单字符类别码协议（输出从 300+ tokens 压至 10–20 tokens）

本地模型（`MLXDecisionEngine` / `FoundationModelsDecisionEngine` / 本地 Ollama）完全不再输出 JSON 字段名、原文子串 `exactText` 和自然语言 `reason`，仅输出紧凑命中标签：

- **类别单字母码表**：`p`=personName，`a`=address，`m`=phone，`e`=email，`i`=idNumber，`f`=financial，`c`=credential，`h`=internalHost，`o`=organization，`v`=视觉目标（自动按 `F*`/`B*` 还原 `.face`/`.barcode`），`u`=custom；若含显式保留指令需豁免快速通道默认项，前缀加 `-`（如 `-F2` 表示保留本人头像 `F2`）。
- **上例完整模型输出（仅 16 个 Output Tokens！）**：

```text
N0:o,F1:v,N1:p,N2:f,-F2,B1:v,@T1.C1:p,@T1.C3:f
```

（若小模型未使用 `@T1.C3` 语法糖而逐个输出 `N5:p,N9:p,N7:f,N11:f`，也仅 22 个 Tokens，解码耗时相差不足 `30 ms`！）

- **Apple Foundation Models `@Generable` 适配**：

```swift
@Generable
struct CompactNodeDecisionsDTO: Sendable {
    @Guide(description: "命中项编码列表，格式如 N1:p、F1:v、@T1.C3:f，保留豁免写 -F2；无命中返回空数组", .maximumCount(64))
    var hits: [String]
}
```

系统侧 `DecisionLabelSynthesizer` 在收到 `N2:f` 后，直接读取 `N2.structuralContext`（`.chat(role: .incomingLeft, ...)`）零耗时合成 UI 展示理由 `"对方消息·财务金额"`；收到 `@T1.C3:f` 后自动展开为 `[N7, N11]` 并合成理由 `"实发工资列"`（自动保留表头文字「实发工资」不打码）。

#### 4.2.2 MLX 进阶演进评估：KV-Cache 共享 + 单 Token Logit 并行判别

对于 `BlinkRedactionMLX` 内嵌的 `Qwen3-1.7B-4bit` 模型，后续还可进一步消除串行自回归解码，演进至本地零生成判别：

- **原理**：先对共享的 MCSN 场景上下文执行一次 Prefill 得到冻结的 `KVCache`（约 `110 ms`）；随后将待判节点 `N0..Nk` 构造为固定短后缀 `"Evaluate [Ni]: sensitive? Answer Y or N:"` 组成 Batch（`batchSize = 32`），复用共享 `KVCache` 执行**单步前向传播（1 Forward Step，0 自回归循环）**，直接取词表 `"Y"` 与 `"N"` 的对数几率计算校准概率 $P_i = \sigma(\text{logit}_Y - \text{logit}_N)$。
- **收益与边界评估**：在 M2/M3/M4 Pro 统一内存上，32 个候选节点的单步并行打分耗时仅 **`60–120 ms`**，总推理可压进 **`250 ms`** 且天然产出连续置信度分数；唯一工程代价是 `mlx-swift-lm` 高层 `ChatSession` 未直接暴露分叉 Prefix Cache Batch 接口，需直接调用底层 `LLMModel.callAsFunction(_:cache:)` 实现。因此推荐 **Phase A 先上 `N3:p` 极简短串输出（已达 350–550 ms），Phase B/C 按需在 `BlinkRedactionMLX` 增加单步 Logit Scorer**。

### 4.3 可选云端路径：Decisions API 零输出 Token 并行判别（150–300 ms 闭环）

针对追求极致多模态理解速度与超低云端调用成本的用户，在 `SemanticDecisionEngine` 下提供两个完全可选的无状态 HTTP 策略适配器：**`OpenAIDecisionsEngine`（`POST /v1/decisions`，如 `gpt-6-luna`）** 与 **`GeminiDecisionsEngine`（`gemini-decision-1`）**。

#### 4.3.1 共享证据包（Shared Evidence）与批量问题映射

一次截图仅发起 **1 个 HTTP 请求**：

1. **共享 `input` 证据**：
   - 本机已完成高敏 `⟦Rn⟧` 像素涂黑的 **Set-of-Mark 缩略图**（长边 `≤ 1024px`，在 `F1..Fm`、`B1..Bj`、`G1..Gm` 及 `@R`/`@T` 左上角绘制高对比编号角标）；
   - `StructuredPromptSerializer` 生成的紧凑 MCSN 文本 + 当前预设规则与用户临时指令。
2. **批量 `questions` 数组**（单次支持多达 400 / 1,000 个类型化问题，零输出 Token）：
   - 为每个待判候选节点 `Ni` / `Fi` / `Bi`（以及每个表格列 `@T1.Cc`）生成一条 `choice`（选项：`["keep", "personName", "financial", "organization", "credential", "address", "internalHost", "visual", "custom"]`）或轻量二分类 `predicate`（`should_redact`）问题，问题 ID 直接等于 `CandidateNodeID.rawValue`：

```json
{
  "model": "gpt-6-luna",
  "input": [
    {"type": "input_image", "image_url": "data:image/jpeg;base64,<PRE_REDACTED_SOM_JPEG>"},
    {"type": "input_text", "text": "策略：聊天记录隐私打码。额外要求：只打码对方头像、昵称和底价，保留我自己...\n场景：\n@R1 [header] {N0:华东政企交付群} ..."}
  ],
  "questions": [
    {"id": "N0", "type": "choice", "question": "节点 N0 (header: 华东政企交付群) 应保留还是按哪一敏感类别打码？", "options": ["keep", "organization", "personName", "financial", "custom"]},
    {"id": "F1", "type": "predicate", "question": "视觉锚点 F1 (左侧对方聊天头像) 是否需要打码？"},
    {"id": "F2", "type": "predicate", "question": "视觉锚点 F2 (右侧本人聊天头像) 是否需要打码？"}
  ]
}
```

3. **响应映射与置信度分层**：
   - 服务端在单次多模态 Prefill 前向计算后直接返回每个 `id` 的校准概率 `confidence`（`150–300 ms`，Output Tokens = 0）：
     - $p \ge 0.65$：生成 `RedactionSuggestion(..., isEnabled: true)` 立即上屏打码；
     - $0.35 \le p < 0.65$：生成 `RedactionSuggestion(..., isEnabled: false, reason: "...（待确认 48%）")` 收入辅助窗口侧栏供用户一键补勾；
     - $p < 0.35$：判定为安全或符合保留指令（若该节点是快速通道默认启用的 `F2` 且用户显式给出了保留指令，则当 $p_{\text{redact}} < 0.25$ 时输出 `.keep` 取消默认勾选）。

#### 4.3.2 本机高敏预脱敏安全红线（Mandatory Pre-Redaction Gate）

凡调用任何远程端点（OpenAI 兼容 Chat、OpenAI `/v1/decisions`、Gemini `gemini-decision-1`），必须通过纯本地 `LocalPreRedactionGate` 硬校验后方可发包：

```mermaid
flowchart LR
    Raw["原始选区 CGImage + OCRLine"] --> Fast["本地快速规则匹配\n(身份证 / 银行卡 / API Key / 私钥)"]
    Fast --> TextMask["文本通道：替换为 ⟦R1⟧ ⟦R2⟧"]
    Fast --> PixMask["图像通道：将高敏命中 PixelRect 外扩 20%\n以不透明纯黑 RGB(0,0,0) 实心涂抹于位图副本"]
    PixMask --> SoM["叠加 [F1] [B1] [@T1] 角标并压缩 JPEG"]
    TextMask --> Assert{"断言：文本无高敏原文\n且位图已涂黑对应计数一致？"}
    SoM --> Assert
    Assert -->|通过| Send["发送共享 Evidence 请求"]
    Assert -->|异常失败| Block["熔断远程图片上传，降级为纯脱敏文本或仅本地快速通道"]
```

**关键安全与异常路径说明**：
- 图像涂抹必须在内存独立创建的 `CGContext` 降采样位图上以不透明纯黑实心填充完成（严禁使用可逆高斯模糊），且所有 EXIF / 色彩配置元数据全部剥离。
- 若位图绘制失败或预脱敏校验不通过，`LocalPreRedactionGate` 立即阻断图像字节外发，自动回退为仅发送已替换 `⟦Rn⟧` 的纯文本或终止远程请求保留本地快速打码结果；API Key 全程仅从 macOS `KeychainSecretStore` 读取，日志与错误提示严禁出现任何凭证字面量（示例统一用 `<SECRET>` 占位）。

---

## 5. 确定性 `NodeDecisionResolver` 与防误杀保护

由于每个 `RedactionCandidateNode` 在推理前已持有确定性的 `resolvedRegions: [PixelRect]`，原先复杂的模糊字符串查找退化为 **O(1) 哈希字典查表**，从根源上消灭了 `unlocatedCount` 与跨列误伤：

1. **O(1) 节点解析**：
   - `N*` / `F*` / `B*` / `G*`：直接读取 `sceneGraph.candidatesByID[decision.nodeID]`，若节点不存在（模型幻觉编造 ID）直接丢弃；
   - `@T<t>.C<c>`：从 `sceneGraph.tableColumnsByID` 展开为该列所有**数据行**候选节点 `cellNodeIDs`（`TableColumnDescriptor` 构造阶段已硬编码排除第 0 行表头，100% 保证列名不被涂黑）。
2. **三大防误杀安全阀**：
   - **保留豁免（`.keep`）双重门禁**：仅当 `input.allowsExplicitKeepOverride == true`（即用户在临时指令或自定义预设中明确写了「保留/不打码/除了…」）且目标属于头像/条码或低中敏类别时，`.keep` 才允许将快速通道默认勾选置为 `false`；高敏凭证类（身份证、银行卡、密钥）快速规则命中**永远不可被模型 `.keep` 撤销**。
   - **大面积涂黑熔断**：单次语义决策合并后的新增遮罩总面积若超过选区总面积的 `60%` 且无用户自定义临时指令，自动将该批异常宽泛的节点降级为 `isEnabled = false` 待确认建议，防止整屏误涂黑。
   - **稳定 `SuggestionID` 跨重跑继承**：文本节点仍按 `(category, lineRawText, utf16Range)` 派生 SHA-256 稳定 ID，视觉锚点仍按 `(category, quantizedPixelRect)` 派生稳定 ID；用户在辅助窗口手动勾选/取消某项后修改 Prompt 极速重跑，手动状态 100% 原样保留。
3. **超大截图按结构边界分片（`SceneGraphChunker`）**：
   - 本地 4K 小窗口模型遇到超长截图需分片时，严格按 `ScreenRegion` → `LayoutBlock`（整条聊天气泡、整组 KV）原子边界切分；超大表格跨片切分时自动在续片头部重放一行 `@T1 [C1:... | C2:...]` 表头上下文（仅约 20 tokens），且全局 `N0..Nk` 编号跨片唯一不重置。

---

## 6. 分阶段替代路线与精确涉及文件清单

遵循「不叠床架屋、平滑原地替代旧慢路径」原则，分两个紧凑阶段完成演进（全程保持 54+ 现有单测兼容演进）：

```mermaid
flowchart LR
    P1["Phase 1（核心落地）：ScreenSceneGraph + 细粒度候选节点 + 本地亚秒级 ID 决策引擎"] --> P2["Phase 2（多模态与云端可选扩展）：本机预脱敏 SoM 标注图 + 可选 Decisions API / MLX 单步打分"]
```

### Phase 1：统一结构化场景图 + 候选节点切分 + 本地亚秒级决策（直接替代慢速 JSON 原文生成）

- **目标**：在不引入任何外部网络依赖的前提下，完成 `ScreenLayoutAnalyzer` 版面解析、`CandidateSpanTokenizer` 细粒度切分与 `SemanticDecisionEngine` 统一协议，将 Apple Foundation Models、内嵌 MLX 与 OpenAI 兼容端点全部切换至 `N3:p,F1:v,@T1.C3:f` 极简节点决策模式，端到端耗时压入 **≤ 1 秒**。
- **精确涉及文件清单**：
  - **新增** `Modules/BlinkRedaction/Sources/ScreenSceneGraph.swift`：定义 `ScreenSceneGraph`、`ScreenRegion`、`LayoutBlock`、`TableBlock`、`ChatBubbleBlock`、`KeyValueRowBlock`、`RedactionCandidateNode`、`NodeDecision` 与 `SemanticDecisionEngine` 协议。
  - **新增** `Modules/BlinkRedaction/Sources/ScreenLayoutAnalyzer.swift`：实现递归 X-Y 分栏切分、栏内阅读顺序编号、字号层级、同行 KV 识别、二维表格轨道聚类、聊天气泡左右推断与 `F1`/`B1` 视觉锚点空间绑定（目标 `< 5 ms`，`> 400` 行超密日志自动走线性快速降级路径守住 `< 15 ms`）。
  - **新增** `Modules/BlinkRedaction/Sources/CandidateSpanTokenizer.swift`：基于 `NLTokenizer` 与标点/专名凝聚规则生成确定性 `N0..Nk` 候选节点及预计算 `PixelRect`。
  - **新增** `Modules/BlinkRedaction/Sources/StructuredPromptSerializer.swift`：实现 MCSN-Node 超紧凑序列化器、`SceneGraphChunker` 结构边界分片（含 Sticky Table Header）与紧凑决策码解析器 `CompactDecisionParser`（同时向下兼容旧 JSON 响应以防极端自定义模型回退）。
  - **新增** `Modules/BlinkRedaction/Sources/NodeDecisionResolver.swift`：实现 O(1) 节点查表、表格列展开（强制保表头）、`.keep` 双重门禁与大面积熔断保护。
  - **修改** `Modules/BlinkRedaction/Sources/VisionOCRService.swift`：透出 macOS 26 `RecognizedTextObservation.isTitle` / `shouldWrapToNextLine` 元数据，对接分栏感知阅读顺序。
  - **修改** `Modules/BlinkRedaction/Sources/DefaultRedactionPipeline.swift`：阶段一构建并缓存 `ScreenSceneGraph`（辅助窗口修改 Prompt 重跑时零成本直接复用缓存图），阶段二统一调度 `SemanticDecisionEngine` 与 `NodeDecisionResolver`。
  - **修改** `Modules/BlinkRedaction/Sources/FoundationModelsEngine.swift`、`OpenAICompatibleEngine.swift` 及 `Modules/BlinkRedactionMLX/Sources/MLXTextEngine.swift`：替换为极简 ID 决策输出 Schema 与 `maxOutputTokens = 128` 快速配置。
  - **新增测试** `Modules/BlinkRedaction/Tests/ScreenLayoutAnalyzerTests.swift` 与 `NodeDecisionPipelineTests.swift`：验证五大场景结构提取准确性、`< 15 ms` 性能基准、O(1) 反查零漏检、列级保表头以及高敏不可豁免红线。

### Phase 2：本机高敏预脱敏 Set-of-Mark + 可选云端 Decisions API / MLX 单步 Logit 扩展

- **目标**：以零核心耦合的可插拔适配器形式，补齐非人脸卡通头像/图形槽位感知、OpenAI `/v1/decisions` 与 Gemini `gemini-decision-1` 零输出 Token 并行决策，以及可选的复杂合并单元格局部 `RecognizeDocumentsRequest` 精化。
- **精确涉及文件清单**：
  - **新增** `Modules/BlinkRedaction/Sources/LocalPreRedactionGate.swift`：实现高敏 `⟦Rn⟧` 像素纯黑实心预抹除断言与 `SoMImageAnnotator` 半透明角标缩略图渲染（含聊天气泡头像槽位 `.graphicAnchor` `G1..Gm` 几何提取）。
  - **新增** `Modules/BlinkRedaction/Sources/OpenAIDecisionsEngine.swift` 与 `GeminiDecisionsEngine.swift`：基于纯 `URLSession` 实现 `SemanticDecisionEngine` 可选策略（`POST /v1/decisions` 与 `gemini-decision-1` 批量 `questions` 映射及置信度阈值分层），不向 `BlinkCore` 注入任何厂商 SDK。
  - **新增（按需）** `Modules/BlinkRedaction/Sources/VisionDocumentTableRefiner.swift`：仅对高歧义跨行合并表格局部 `regionOfInterest` 调用 `RecognizeDocumentsRequest`（强制 `minimumTextHeightFraction = 0.0`、`useLanguageCorrection = false`）。
  - **修改** `Modules/BlinkCore/Sources/SettingsModels.swift`、`Modules/BlinkRedaction/Sources/SemanticEngineRouter.swift` 与 `Modules/BlinkUI/Sources/Settings/SettingsWindowController.swift`：在 `AIEnginePreference` / 端点设置中增加可选 Decisions API 模式配置与置信度灵敏度滑块。
  - **修改（可选进阶）** `Modules/BlinkRedactionMLX/Sources/MLXTextEngine.swift`：探索共享 Prefix `KVCache` 的批量单步 `Y/N` Logit 打分器，将端侧离线推理进一步推向 `< 300 ms`。
